package com.streaminfra.sdk

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.MediaRecorder
import android.util.Log
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import io.flutter.plugin.common.StandardMessageCodec
import java.io.DataOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

private const val TAG = "StreamInfraCast"
private const val TIMESLICE_MS = 3000L
private const val SAMPLE_RATE = 44100

/**
 * Camera + mic → MediaCodec (H.264/AAC) → EBML muxer → POST /ingest?seq=N.
 * The phone emits WebM chunks directly to StreamInfra — no RTC SDK, no relay.
 *
 * MethodChannel 'streaminfra/broadcaster':
 *   start({url, front, width, height, fps, videoBps, audioBps}) → starts
 *   stop()  → flush tail, DELETE the stream, release everything
 *   switchCamera()
 *   stats() → {seq, queuedMs}
 *
 * PlatformView 'streaminfra_preview' → camera preview (CameraX PreviewView).
 */
class StreamInfraBroadcaster(private val context: Context) {

    // ── public state ────────────────────────────────────────────────────────
    @Volatile var running = false; private set
    @Volatile var front = true; private set
    var previewView: PreviewView? = null   // attached by the PlatformView
        set(v) { field = v; if (running) bindCamera() }  // rebind to attach surface
    private var previewUseCase: androidx.camera.core.Preview? = null

    /// PlatformView attached after the camera bound — feed it the surface.
    fun attachPreviewSurface(v: PreviewView) {
        previewView = v
        previewUseCase?.setSurfaceProvider(v.surfaceProvider)
    }
    private var ingestUrl = ""
    private var width = 1280; private var height = 720
    private var fps = 30; private var vbps = 2_500_000; private var abps = 96_000

    // ── internals ────────────────────────────────────────────────────────────
    private val lifecycle = BroadcasterLifecycle()
    private var cameraProvider: ProcessCameraProvider? = null
    private var videoCodec: MediaCodec? = null
    private var audioCodec: MediaCodec? = null
    private var audioRecord: AudioRecord? = null
    private val io = Executors.newSingleThreadExecutor()
    private val captureExec = Executors.newSingleThreadExecutor()

    // mux queue: (track, ptsUs, keyframe, avccPayload)
    private val blocks = ArrayBlockingQueue<Ebml.Block>(4096)
    private var sps: ByteArray? = null
    private var pps: ByteArray? = null
    private var aacConfig: ByteArray? = null
    private var seq = 0L
    private var startMs = 0L
    private var muxThread: Thread? = null
    private var audioThread: Thread? = null

    private class BroadcasterLifecycle : LifecycleOwner {
        private val registry = LifecycleRegistry(this)
        override val lifecycle: Lifecycle get() = registry
        fun start() { registry.currentState = Lifecycle.State.RESUMED }
        fun stop() { registry.currentState = Lifecycle.State.DESTROYED }
    }

    // ═══ control ═══════════════════════════════════════════════════════════

    fun start(args: Map<String, Any?>, cb: (ok: Boolean, err: String?) -> Unit) {
        if (running) { cb(true, null); return }
        ingestUrl = (args["url"] as? String) ?: run { cb(false, "url required"); return }
        width = (args["width"] as? Number)?.toInt() ?: 1280
        height = (args["height"] as? Number)?.toInt() ?: 720
        fps = (args["fps"] as? Number)?.toInt() ?: 30
        vbps = (args["videoBps"] as? Number)?.toInt() ?: 2_500_000
        abps = (args["audioBps"] as? Number)?.toInt() ?: 96_000
        front = (args["front"] as? Boolean) ?: true
        seq = 0; sps = null; pps = null; aacConfig = null; initRepost = 0
        videoDead = false; downscale = 1; videoBaseNs = -1
        blocks.clear()
        lifecycle.start()
        running = true
        startMs = System.nanoTime() / 1_000_000

        try {
            initAudio()
            bindCamera()
            startMuxer()
            Log.i(TAG, "started → $ingestUrl")
            cb(true, null)
        } catch (e: Exception) {
            Log.e(TAG, "start failed", e)
            stopInternal(delete = false)
            cb(false, e.message)
        }
    }

    fun stop(delete: Boolean = true) = stopInternal(delete)

    fun switchCamera() {
        front = !front
        bindCamera()
    }

    @Volatile var audioEnabled = true; private set
    fun setAudioEnabled(on: Boolean) { audioEnabled = on } // samples discarded in the read loop

    @Volatile var videoEnabled = true; private set
    fun setVideoEnabled(on: Boolean) {
        videoEnabled = on
        // bind/unbind just the analyzer — preview keeps running for fast resume
        bindCamera()
    }

    fun stats() = mapOf("seq" to seq, "queued" to blocks.size, "running" to running)

    // ═══ camera ════════════════════════════════════════════════════════════

    @SuppressLint("UnsafeOptInUsageError")
    private fun bindCamera() {
        val providerFuture = ProcessCameraProvider.getInstance(context)
        cameraProvider = providerFuture.get()
        val provider = cameraProvider ?: return
        provider.unbindAll()

        val selector = CameraSelector.Builder()
            .requireLensFacing(if (front) CameraSelector.LENS_FACING_FRONT else CameraSelector.LENS_FACING_BACK)
            .build()

        val preview = Preview.Builder().build().also { p ->
            previewView?.let { p.setSurfaceProvider(it.surfaceProvider) }
        }
        previewUseCase = preview

        val analysis = ImageAnalysis.Builder()
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            // Prefer the closest size at/below the target — setTargetResolution's
            // default rule prefers higher and can pick e.g. 2448x2448, which
            // overflows the encoder caps (see initVideo's decimation guard).
            .setResolutionSelector(ResolutionSelector.Builder()
                .setResolutionStrategy(ResolutionStrategy(
                    android.util.Size(width, height),
                    ResolutionStrategy.FALLBACK_RULE_CLOSEST_LOWER_THEN_HIGHER))
                .build())
            .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_YUV_420_888)
            .build()
        analysis.setAnalyzer(captureExec) { image ->
            feedVideo(image)
            image.close()
        }

        if (videoEnabled) {
            provider.bindToLifecycle(lifecycle, selector, preview, analysis)
        } else {
            provider.bindToLifecycle(lifecycle, selector, preview)
        }
    }

    @Volatile private var videoBaseNs = -1L
    @Volatile private var videoDead = false
    private var downscale = 1

    private fun feedVideo(image: androidx.camera.core.ImageProxy) {
        if (videoDead) return
        // CameraX picks the closest supported size — configure the codec to
        // the frame's actual resolution, lazily on first frame.
        if (videoCodec == null) {
            synchronized(this) {
                if (videoCodec == null) {
                    try {
                        initVideo(image.width, image.height,
                                  image.imageInfo.rotationDegrees)
                    } catch (e: Exception) {
                        // No usable encoder config — kill video, keep audio +
                        // the broadcast alive. Never crash the analyzer thread.
                        Log.e(TAG, "video encoder init failed", e)
                        videoDead = true
                        return
                    }
                }
            }
        }
        val codec = videoCodec ?: return
        try {
            if (videoBaseNs < 0) videoBaseNs = image.imageInfo.timestamp
            val idx = codec.dequeueInputBuffer(0)
            if (idx < 0) return
            val buf = codec.getInputBuffer(idx) ?: return
            buf.clear()
            writeFrame(image, buf)
            val ptsUs = (image.imageInfo.timestamp - videoBaseNs) / 1000
            // buf.position() == bytes actually written — remaining() is the
            // leftover capacity, which queued ~0-byte inputs (encoder ate
            // them silently and never produced output).
            codec.queueInputBuffer(idx, 0, buf.position(), ptsUs, 0)
            drainVideo(codec)
        } catch (e: Exception) {
            Log.e(TAG, "feedVideo", e)
        }
    }

    /** Source rotation (deg CW for upright), captured at codec init. */
    private var rotationDeg = 0
    /** Codec input layout — NV12 when the encoder offers it, else I420. */
    private var semiPlanar = false

    /** YUV_420_888 → codec buffer: decimate, rotate, and lay out chroma. */
    private fun writeFrame(image: androidx.camera.core.ImageProxy, out: java.nio.ByteBuffer) {
        val w = width; val h = height   // codec dims (post-rotation, post-decimate)
        val yArr = ByteArray(w * h); val uArr = ByteArray(w * h / 4); val vArr = ByteArray(w * h / 4)
        // read source planes at source dims, possibly decimating
        val sw = if (rotationDeg == 90 || rotationDeg == 270) h else w
        val sh = if (rotationDeg == 90 || rotationDeg == 270) w else h
        planeToI420(image.planes[0], yArr, sw, sh, downscale)
        planeToI420(image.planes[1], uArr, sw / 2, sh / 2, downscale)
        planeToI420(image.planes[2], vArr, sw / 2, sh / 2, downscale)
        if (rotationDeg != 0) {
            rotatePlane(yArr, sw, sh, rotationDeg)
            rotatePlane(uArr, sw / 2, sh / 2, rotationDeg)
            rotatePlane(vArr, sw / 2, sh / 2, rotationDeg)
        }
        out.put(yArr)
        if (semiPlanar) {
            for (i in uArr.indices) { out.put(uArr[i]); out.put(vArr[i]) } // NV12 = CbCr = U,V interleaved
        } else {
            out.put(uArr); out.put(vArr)
        }
    }

    /** Plane → flat I420-style array (step >1 decimates by skipping pixels). */
    private fun planeToI420(plane: androidx.camera.core.ImageProxy.PlaneProxy,
                            dst: ByteArray, w: Int, h: Int, step: Int) {
        val src = plane.buffer.duplicate()
        val rowStride = plane.rowStride; val pixStride = plane.pixelStride
        for (r in 0 until h) {
            var pos = r * step * rowStride
            var d = r * w
            repeat(w) { dst[d++] = src.get(pos); pos += pixStride * step }
        }
    }

    /** Rotate an w×h plane in-place by deg degrees CW (90/180/270). */
    private fun rotatePlane(a: ByteArray, w: Int, h: Int, deg: Int) {
        val t = a.copyOf()
        when (deg) {
            90  -> for (r in 0 until h) for (c in 0 until w) a[c * h + (h - 1 - r)] = t[r * w + c]
            270 -> for (r in 0 until h) for (c in 0 until w) a[(w - 1 - c) * h + r] = t[r * w + c]
            180 -> for (r in 0 until h) for (c in 0 until w) a[(h - 1 - r) * w + (w - 1 - c)] = t[r * w + c]
        }
    }

    private val videoInfo = MediaCodec.BufferInfo()
    private var dbgOut = 0
    private var dbgFeed = 0
    private var dbgDrain = 0

    /** Codec-private payload — annex-b SPS/PPS blob or an avcC record. */
    private fun parseCodecConfig(raw: ByteArray) {
        Log.i(TAG, "codec config ${raw.size}B head=${raw.take(12).joinToString(" ") { "%02x".format(it) }}")
        val s = arrayOfNulls<ByteArray>(1); val p = arrayOfNulls<ByteArray>(1)
        Ebml.annexBToAvcc(raw, s, p)
        if (s[0] != null || p[0] != null) {
            s[0]?.let { sps = it }; p[0]?.let { pps = it }
            return
        }
        // avcC record: 01 prof compat lvl | FF|numSPS | [len16 + sps]* | numPPS | [len16 + pps]*
        if (raw.size >= 8 && raw[0].toInt() == 1) {
            var i = 5
            val numSps = raw[4].toInt() and 0x1f
            repeat(numSps) {
                if (i + 2 <= raw.size) {
                    val l = ((raw[i].toInt() and 0xff) shl 8) or (raw[i + 1].toInt() and 0xff)
                    if (i + 2 + l <= raw.size && sps == null) sps = raw.copyOfRange(i + 2, i + 2 + l)
                    i += 2 + l
                }
            }
            if (i < raw.size) {
                val numPps = raw[i].toInt() and 0xff; i++
                repeat(numPps) {
                    if (i + 2 <= raw.size) {
                        val l = ((raw[i].toInt() and 0xff) shl 8) or (raw[i + 1].toInt() and 0xff)
                        if (i + 2 + l <= raw.size && pps == null) pps = raw.copyOfRange(i + 2, i + 2 + l)
                        i += 2 + l
                    }
                }
            }
        }
    }

    private fun drainVideo(codec: MediaCodec) {
        while (true) {
            val outIdx = codec.dequeueOutputBuffer(videoInfo, 0)
            if (dbgDrain++ < 30) Log.i(TAG, "drain: outIdx=$outIdx size=${videoInfo.size} flags=${videoInfo.flags}")
            when {
                outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val of = codec.outputFormat
                    Log.i(TAG, "video format changed: $of")
                    of.getByteBuffer("csd-0")?.let {
                        sps = ByteArray(it.remaining()).also(it::get)
                    }
                    of.getByteBuffer("csd-1")?.let {
                        pps = ByteArray(it.remaining()).also(it::get)
                    }
                }
                outIdx >= 0 -> {
                    val buf = codec.getOutputBuffer(outIdx)
                    if (buf != null && videoInfo.size > 0) {
                        val raw = ByteArray(videoInfo.size).also { buf.get(it) }
                        if (videoInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                            // Codec-private blob (avcC record or annex-b
                            // SPS/PPS) — c2 codecs deliver headers this way
                            // instead of csd-0/csd-1 on FORMAT_CHANGED.
                            parseCodecConfig(raw)
                        } else {
                            val spsArr = arrayOfNulls<ByteArray>(1); val ppsArr = arrayOfNulls<ByteArray>(1)
                            val avcc = Ebml.annexBToAvcc(raw, spsArr, ppsArr)
                            spsArr[0]?.let { sps = it }; ppsArr[0]?.let { pps = it }
                            if (avcc.isNotEmpty()) {
                                blocks.offer(Ebml.Block(1, videoInfo.presentationTimeUs,
                                    (videoInfo.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0, avcc))
                            }
                            if (dbgOut++ < 5)
                                Log.i(TAG, "out frame ${raw.size}B flags=${videoInfo.flags} sps=${sps != null} head=${raw.take(6).joinToString(" ") { "%02x".format(it) }}")
                        }
                    }
                    codec.releaseOutputBuffer(outIdx, false)
                }
                else -> return
            }
        }
    }

    private fun copyPlane(plane: androidx.camera.core.ImageProxy.PlaneProxy,
                          out: ByteBuffer, w: Int, h: Int, step: Int = 1) {
        val src = plane.buffer.duplicate()
        val rowStride = plane.rowStride; val pixStride = plane.pixelStride
        if (pixStride == 1 && step == 1) {
            val row = ByteArray(rowStride.coerceAtMost(8192))
            for (r in 0 until h) {
                src.position(r * rowStride)
                src.get(row, 0, rowStride.coerceAtMost(src.remaining()))
                out.put(row, 0, w)
            }
        } else {
            // semi-planar UV (pixStride>1) or decimated (step>1) — strided read
            for (r in 0 until h) {
                var pos = r * step * rowStride
                repeat(w) { out.put(src.get(pos)); pos += pixStride * step }
            }
        }
    }

    // ═══ encoders ══════════════════════════════════════════════════════════

    /// Encoder's supported-size table — null if the device won't report it.
    private fun videoCaps(): MediaCodecInfo.VideoCapabilities? = try {
        MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
            .firstOrNull {
                it.isEncoder &&
                    it.supportedTypes.any { t -> t.equals(MediaFormat.MIMETYPE_VIDEO_AVC, true) }
            }
            ?.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)
            ?.videoCapabilities
    } catch (_: Exception) { null }

    /// Color formats the AVC encoder accepts — guides the input layout.
    private fun videoColorFormats(): List<Int>? = try {
        MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
            .firstOrNull {
                it.isEncoder &&
                    it.supportedTypes.any { t -> t.equals(MediaFormat.MIMETYPE_VIDEO_AVC, true) }
            }
            ?.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)
            ?.colorFormats?.toList()
    } catch (_: Exception) { null }

    private fun initVideo(fw: Int, fh: Int, rot: Int) {
        rotationDeg = rot
        // 90/270 swap dims — viewers always get upright video, encoded
        // pre-rotated so no player-side rotation metadata is needed.
        var w = if (rot == 90 || rot == 270) fh else fw
        var h = if (rot == 90 || rot == 270) fw else fh
        // The delivered frame may exceed what the AVC encoder accepts
        // (e.g. a 2448x2448 front-camera frame vs a 1080p-class encoder) —
        // clamp to a supported size by integer-decimating the input planes.
        // Aspect ratio is preserved; viewers just get fewer pixels.
        val caps = videoCaps()
        var s = 1
        while (s < 8 && caps != null &&
               !caps.isSizeSupported((w / s) and -2, (h / s) and -2)) {
            s++
        }
        if (caps == null) {  // no caps info — assume a 1080p-class encoder
            while (s < 8 && (w / s > 1920 || h / s > 1920)) s++
        }
        downscale = s
        width = (w / s) and -2   // H.264 4:2:0 needs even dims
        height = (h / s) and -2
        if (s > 1) Log.w(TAG, "frame ${w}x${h} exceeds encoder caps — decimating to ${width}x${height}")

        // Prefer explicit NV12 — several encoders (Qualcomm c2.*) interpret
        // 'flexible' as semi-planar or YV12, which swaps chroma (wrong colors).
        val colorFmts = videoColorFormats()
        semiPlanar = colorFmts?.contains(
            MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar) == true
        val fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT,
                if (semiPlanar)
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar
                else
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            setInteger(MediaFormat.KEY_BIT_RATE, vbps)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, (TIMESLICE_MS / 1000).toInt())
            // Ask the codec to embed SPS/PPS in-band on each IDR — several
            // encoders (e.g. c2.qti) never surface csd-0/csd-1 via
            // FORMAT_CHANGED, leaving no other way to build the init segment.
            runCatching { setInteger(MediaFormat.KEY_PREPEND_HEADER_TO_SYNC_FRAMES, 1) }
        }
        // Synchronous mode — feedVideo queues YUV input and drains output
        // itself (async callback + dequeueInputBuffer is illegal).
        videoCodec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC).apply {
            configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            start()
        }
        Log.i(TAG, "video codec ready: ${width}x${height}@${fps} ${videoCodec?.name}")
    }

    private fun initAudio() {
        val fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, 1).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, abps)
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_CHANNEL_COUNT, 1)
        }
        // Synchronous mode — the audio thread queues PCM input and drains
        // encoded output itself (async callback + dequeueInputBuffer is illegal).
        audioCodec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC).apply {
            configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            start()
        }

        // AudioRecord → PCM → codec input
        val minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        @SuppressLint("MissingPermission")
        audioRecord = AudioRecord(MediaRecorder.AudioSource.MIC, SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, minBuf * 2)
        audioRecord?.startRecording()
        audioThread = Thread {
            val pcm = ByteArray(2048)
            var framesRead = 0L
            val info = MediaCodec.BufferInfo()
            while (running) {
                val n = audioRecord?.read(pcm, 0, pcm.size) ?: break
                val codec = audioCodec ?: break
                if (n > 0) {
                    if (audioEnabled) {
                        val idx = codec.dequeueInputBuffer(10_000)
                        if (idx >= 0) {
                            codec.getInputBuffer(idx)?.apply { clear(); put(pcm, 0, n) }
                            // pts from sample position — audio clock is the sync master
                            val ptsUs = framesRead * 1_000_000L / SAMPLE_RATE
                            codec.queueInputBuffer(idx, 0, n, ptsUs, 0)
                        }
                    }
                    framesRead += n / 2 // 16-bit mono — clock advances even when muted
                }
                // drain encoder output
                while (true) {
                    val outIdx = codec.dequeueOutputBuffer(info, 0)
                    when {
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            codec.outputFormat.getByteBuffer("csd-0")?.let {
                                aacConfig = ByteArray(it.remaining()).also(it::get)
                            }
                        }
                        outIdx >= 0 -> {
                            val buf = codec.getOutputBuffer(outIdx)
                            if (buf != null && info.size > 0) {
                                val frame = ByteArray(info.size).also { buf.get(it) }
                                blocks.offer(Ebml.Block(2, info.presentationTimeUs, false, frame))
                            }
                            codec.releaseOutputBuffer(outIdx, false)
                        }
                        else -> break
                    }
                }
                if (n <= 0) Thread.sleep(2)
            }
        }.also { it.start() }
    }

    // ═══ mux + upload ══════════════════════════════════════════════════════

    private fun startMuxer() {
        muxThread = Thread {
            val cluster = mutableListOf<Ebml.Block>()
            var clusterStartUs = -1L
            var lastFlush = System.currentTimeMillis()
            while (running || blocks.isNotEmpty()) {
                val b = blocks.poll(100, TimeUnit.MILLISECONDS)
                if (b != null) {
                    if (clusterStartUs < 0) clusterStartUs = b.tsUs
                    cluster.add(b)
                }
                val elapsed = System.currentTimeMillis() - lastFlush
                val spanUs = if (cluster.isNotEmpty()) cluster.last().tsUs - clusterStartUs else 0
                // flush on 3s span, or when audio overruns a quiet video feed
                if (cluster.isNotEmpty() && (spanUs >= TIMESLICE_MS * 1000 || elapsed >= TIMESLICE_MS * 2)) {
                    emitCluster(clusterStartUs, cluster.toList())
                    cluster.clear()
                    clusterStartUs = -1
                    lastFlush = System.currentTimeMillis()
                    // Force the next frame to be an IDR — every posted cluster
                    // then starts with a keyframe, so the DO's resume scan
                    // always finds a valid join point (no black-screen stalls).
                    try {
                        videoCodec?.setParameters(android.os.Bundle().apply {
                            putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
                        })
                    } catch (_: Exception) {}
                }
            }
            if (cluster.isNotEmpty()) emitCluster(clusterStartUs, cluster.toList())
        }.also { it.start() }
    }

    private val pendingClusters = mutableListOf<List<Ebml.Block>>()

    private fun emitCluster(startUs: Long, cluster: List<Ebml.Block>) {
        synchronized(pendingClusters) {
            // Cap the backlog — a stalled init (missing codec headers) must
            // not grow memory unboundedly.
            while (pendingClusters.size >= 120) pendingClusters.removeAt(0)
            pendingClusters.add(cluster)
        }
        io.execute {
            try {
                while (true) {
                    val next = synchronized(pendingClusters) {
                        if (pendingClusters.isEmpty()) null else pendingClusters.removeAt(0)
                    } ?: return@execute
                    if (seq == 0L) {
                        // need codec privates before init goes out
                        val s = sps; val p = pps; val a = aacConfig
                        if (s == null || p == null || a == null) {
                            Log.w(TAG, "emit deferred — sps=${s != null} pps=${p != null} aac=${a != null} queued=${pendingClusters.size}")
                            synchronized(pendingClusters) { pendingClusters.add(0, next) }
                            return@execute
                        }
                        post(Ebml.initSegment(width, height, Ebml.avcC(s, p), a, SAMPLE_RATE, 1))
                    }
                    post(Ebml.cluster(next.first().tsUs / 1000, next))
                    Log.i(TAG, "posted seq=${seq - 1} (${pendingClusters.size} pending)")
                    // Re-send the init segment every ~5 clusters (~15s) as
                    // seq=0 — the DO stores a skipped EBML chunk when its
                    // init was lost (eviction, endStream, etc), so this
                    // self-heals a degraded stream without disturbing seq.
                    if (++initRepost >= 5) {
                        initRepost = 0
                        val s2 = sps; val p2 = pps; val a2 = aacConfig
                        if (s2 != null && p2 != null && a2 != null) {
                            try {
                                post(Ebml.initSegment(width, height, Ebml.avcC(s2, p2), a2, SAMPLE_RATE, 1), 0L)
                            } catch (_: Exception) {}
                        }
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "emit failed", e)
            }
        }
    }

    private var initRepost = 0

    private fun post(bytes: ByteArray, seqOverride: Long? = null) {
        val sep = if (ingestUrl.contains('?')) '&' else '?'
        val conn = (URL("$ingestUrl${sep}seq=${seqOverride ?: seq++}").openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            doOutput = true
            connectTimeout = 10_000
            readTimeout = 10_000
            setRequestProperty("Content-Type", "application/octet-stream")
        }
        DataOutputStream(conn.outputStream).use { it.write(bytes) }
        val code = conn.responseCode
        conn.disconnect()
        if (code !in 200..299) throw IllegalStateException("ingest $code")
    }

    private fun stopInternal(delete: Boolean) {
        running = false
        try { cameraProvider?.unbindAll() } catch (_: Exception) {}
        try { videoCodec?.stop(); videoCodec?.release() } catch (_: Exception) {}
        try { audioRecord?.stop(); audioRecord?.release() } catch (_: Exception) {}
        try { audioCodec?.stop(); audioCodec?.release() } catch (_: Exception) {}
        videoCodec = null; audioCodec = null; audioRecord = null
        audioThread?.join(500); muxThread?.join(2000)
        io.execute {
            try {
                if (delete) {
                    (URL(ingestUrl).openConnection() as HttpURLConnection).apply {
                        requestMethod = "DELETE"; connectTimeout = 5000; readTimeout = 5000
                        responseCode; disconnect()
                    }
                }
            } catch (_: Exception) {}
        }
        lifecycle.stop()
    }
}

/** MethodChannel handler + PlatformView factory — registered by StreaminfraPlugin. */
class StreamInfraChannel(context: Context, messenger: io.flutter.plugin.common.BinaryMessenger) {
    val broadcaster = StreamInfraBroadcaster(context)
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

    init {
        MethodChannel(messenger, "streaminfra/broadcaster")
            .setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
                when (call.method) {
                    "start" -> {
                        val args = call.arguments as? Map<String, Any?> ?: mapOf()
                        mainHandler.post {
                            broadcaster.start(args) { ok, err ->
                                if (ok) result.success(true)
                                else result.error("start_failed", err, null)
                            }
                        }
                    }
                    "stop" -> { broadcaster.stop(); result.success(true) }
                    "switchCamera" -> { broadcaster.switchCamera(); result.success(true) }
                    "setAudioEnabled" -> {
                        broadcaster.setAudioEnabled(call.arguments as? Boolean ?: true)
                        result.success(true)
                    }
                    "setVideoEnabled" -> {
                        broadcaster.setVideoEnabled(call.arguments as? Boolean ?: true)
                        result.success(true)
                    }
                    "stats" -> result.success(broadcaster.stats())
                    else -> result.notImplemented()
                }
            }
    }

    fun previewFactory() = object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
        override fun create(ctx: Context, id: Int, args: Any?): PlatformView {
            return object : PlatformView {
                private val view = PreviewView(ctx).apply {
                    // TextureView mode — SurfaceView renders on a separate
                    // window layer ABOVE Flutter's UI, hiding all overlays.
                    implementationMode = PreviewView.ImplementationMode.COMPATIBLE
                    // attach late — camera may already be bound
                    broadcaster.attachPreviewSurface(this)
                }
                override fun getView() = view
                override fun dispose() { broadcaster.previewView = null }
            }
        }
    }
}
