package com.streaminfra.sdk

import java.io.ByteArrayOutputStream

/**
 * Minimal WebM/EBML muxer — produces an init segment + Cluster chunks
 * matching the StreamInfra /ingest protocol (seq-0 = init, seq-N = cluster).
 *
 * Video track: V_MPEG4/ISO/AVC (H.264, AVCC length-prefixed NAL units)
 * Audio track: A_AAC (raw frames, CodecPrivate = AudioSpecificConfig)
 */
object Ebml {

    fun vint(value: Long, minLen: Int = 0): ByteArray {
        var len = minLen.coerceAtLeast(1)
        while (len < 8 && value >= (1L shl (7 * len)) - 1) len++
        val coded = (1L shl (7 * len)) or value   // marker bit + value, big-endian
        val out = ByteArray(len)
        for (i in 0 until len) out[i] = (coded shr (8 * (len - 1 - i)) and 0xffL).toByte()
        return out
    }

    private fun elem(id: Int, payload: ByteArray): ByteArray {
        val os = ByteArrayOutputStream()
        when {
            id <= 0xff -> os.write(id)
            id <= 0xffff -> { os.write(id shr 8); os.write(id and 0xff) }
            id <= 0xffffff -> { os.write(id shr 16); os.write((id shr 8) and 0xff); os.write(id and 0xff) }
            else -> { os.write(id shr 24); os.write((id shr 16) and 0xff); os.write((id shr 8) and 0xff); os.write(id and 0xff) }
        }
        os.write(vint(payload.size.toLong()))
        os.write(payload)
        return os.toByteArray()
    }

    private fun uintEl(id: Int, v: Long): ByteArray {
        val bytes = ByteArrayOutputStream().apply {
            var started = false
            for (i in 7 downTo 0) {
                val b = ((v shr (8 * i)) and 0xffL).toByte()
                if (b != 0.toByte() || started) { write(b.toInt()); started = true }
            }
            if (!started) write(0)
        }.toByteArray()
        return elem(id, bytes)
    }

    private fun strEl(id: Int, s: String) = elem(id, s.toByteArray(Charsets.US_ASCII))
    private fun binEl(id: Int, b: ByteArray) = elem(id, b)

    /** seq-0 payload — everything before the first Cluster. */
    fun initSegment(
        width: Int, height: Int,
        avcC: ByteArray,          // AVCDecoderConfigurationRecord (csd-0/csd-1 → avcC)
        aacConfig: ByteArray,     // AudioSpecificConfig (csd-0)
        sampleRate: Int, channels: Int,
    ): ByteArray {
        val ebmlHead = elem(0x1A45DFA3, ByteArrayOutputStream().apply {
            write(uintEl(0x4286, 1))   // EBMLVersion
            write(uintEl(0x42F7, 1))   // EBMLReadVersion
            write(uintEl(0x42F2, 4))   // EBMLMaxIDLength
            write(uintEl(0x42F3, 8))   // EBMLMaxSizeLength
            write(strEl(0x4282, "webm")) // DocType
            write(uintEl(0x4287, 4))   // DocTypeVersion
            write(uintEl(0x4285, 2))   // DocTypeReadVersion
        }.toByteArray())

        val info = elem(0x1549A966, ByteArrayOutputStream().apply {
            write(uintEl(0x2AD7B1, 1_000_000)) // TimestampScale = 1ms
            write(strEl(0x4D80, "streaminfra-native"))
            write(strEl(0x5741, "streaminfra-native"))
        }.toByteArray())

        val video = elem(0xAE, ByteArrayOutputStream().apply {
            write(uintEl(0xD7, 1))      // TrackNumber
            write(uintEl(0x73C5, 1))    // TrackUID
            write(uintEl(0x83, 1))      // TrackType = video
            write(uintEl(0xB9, 0))      // FlagLacing off
            write(strEl(0x86, "V_MPEG4/ISO/AVC"))
            write(binEl(0x63A2, avcC))  // CodecPrivate = avcC
            write(elem(0xE0, ByteArrayOutputStream().apply {
                write(uintEl(0xB0, width.toLong()))   // PixelWidth
                write(uintEl(0xBA, height.toLong()))  // PixelHeight
            }.toByteArray()))
        }.toByteArray())

        val audio = elem(0xAE, ByteArrayOutputStream().apply {
            write(uintEl(0xD7, 2))      // TrackNumber
            write(uintEl(0x73C5, 2))    // TrackUID
            write(uintEl(0x83, 2))      // TrackType = audio
            write(uintEl(0xB9, 0))
            write(strEl(0x86, "A_AAC"))
            write(binEl(0x63A2, aacConfig))
            write(elem(0xE1, ByteArrayOutputStream().apply {
                // SamplingFrequency — float element; 44100 fits a 4-byte float
                write(elem(0xB5, ByteArrayOutputStream().apply {
                    val bits = java.lang.Float.floatToIntBits(sampleRate.toFloat())
                    write(bits shr 24); write(bits shr 16); write(bits shr 8); write(bits)
                }.toByteArray()))
                write(uintEl(0x9F, channels.toLong())) // Channels
            }.toByteArray()))
        }.toByteArray())

        val tracks = elem(0x1654AE6B, video + audio)

        // Segment — unknown size (0x1FFFFFFFFFFFFF) so the stream never "ends"
        val segHead = byteArrayOf(0x18, 0x53, 0x80.toByte(), 0x67,
            0x01, 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(),
            0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte())

        return ebmlHead + segHead + info + tracks
    }

    /** One SimpleBlock: track vint + int16 rel-ts + flags + payload. */
    private fun simpleBlock(track: Int, relTsMs: Int, keyframe: Boolean, payload: ByteArray): ByteArray {
        val os = ByteArrayOutputStream()
        os.write(0xA3)
        val inner = ByteArrayOutputStream()
        inner.write(track or 0x80)  // track numbers <128 → 1-byte vint
        inner.write((relTsMs shr 8) and 0xff); inner.write(relTsMs and 0xff)
        inner.write(if (keyframe) 0x80 else 0x00)
        inner.write(payload)
        val innerBytes = inner.toByteArray()
        os.write(vint(innerBytes.size.toLong()))
        os.write(innerBytes)
        return os.toByteArray()
    }

    data class Block(val track: Int, val tsUs: Long, val keyframe: Boolean, val payload: ByteArray)

    /** Wrap blocks into a Cluster; clusterPtsMs is the cluster's base time. */
    fun cluster(clusterPtsMs: Long, blocks: List<Block>): ByteArray {
        val os = ByteArrayOutputStream()
        os.write(uintEl(0xE7, clusterPtsMs))
        for (b in blocks) {
            val rel = (b.tsUs / 1000 - clusterPtsMs).toInt()
                .coerceIn(-32768, 32767)
            os.write(simpleBlock(b.track, rel, b.keyframe, b.payload))
        }
        return elem(0x1F43B675, os.toByteArray())
    }

    /** AVCDecoderConfigurationRecord from MediaCodec SPS/PPS. */
    fun avcC(sps: ByteArray, pps: ByteArray): ByteArray {
        val os = ByteArrayOutputStream()
        os.write(1)                       // configurationVersion
        os.write(sps.getOrElse(1) { 0x42 }.toInt())   // AVCProfileIndication
        os.write(sps.getOrElse(2) { 0 }.toInt())      // profile_compat
        os.write(sps.getOrElse(3) { 0x28 }.toInt())   // AVCLevelIndication
        os.write(0xFF)                    // lengthSizeMinusOne = 3 (4-byte)
        os.write(0xE1)                    // numOfSPS = 1
        os.write(sps.size shr 8); os.write(sps.size and 0xff); os.write(sps)
        os.write(1)                       // numOfPPS
        os.write(pps.size shr 8); os.write(pps.size and 0xff); os.write(pps)
        return os.toByteArray()
    }

    /** Annex-B → AVCC: strip start codes, prepend 4-byte lengths. Also returns
     *  sps/pps when present (for building avcC on the first keyframe). */
    fun annexBToAvcc(src: ByteArray, sps: Array<ByteArray?>, pps: Array<ByteArray?>): ByteArray {
        val nals = mutableListOf<Pair<Int, Int>>() // offsets (start,len) of NAL units
        var i = 0
        var nalStart = -1
        while (i + 3 < src.size) {
            val sc4 = src[i] == 0.toByte() && src[i + 1] == 0.toByte() &&
                      src[i + 2] == 0.toByte() && src[i + 3] == 1.toByte()
            val sc3 = !sc4 && src[i] == 0.toByte() && src[i + 1] == 0.toByte() && src[i + 2] == 1.toByte()
            if (sc4 || sc3) {
                if (nalStart >= 0) nals.add(nalStart to (i - nalStart))
                nalStart = i + (if (sc4) 4 else 3)
                i = nalStart
            } else i++
        }
        if (nalStart >= 0) nals.add(nalStart to (src.size - nalStart))
        if (nals.isEmpty()) {
            // No start codes — try length-prefixed (AVCC) NALs: 4-byte BE
            // length + NAL, repeated. Some encoders (e.g. c2.qti) emit this
            // form; SPS/PPS live in-band and must still be extracted.
            var j = 0
            var ok = src.size >= 8
            var s: ByteArray? = null
            var p: ByteArray? = null
            while (ok && j + 4 <= src.size) {
                val l = ((src[j].toInt() and 0xff) shl 24) or
                        ((src[j + 1].toInt() and 0xff) shl 16) or
                        ((src[j + 2].toInt() and 0xff) shl 8) or
                        (src[j + 3].toInt() and 0xff)
                if (l <= 0 || j + 4 + l > src.size) { ok = false; break }
                val t = src[j + 4].toInt() and 0x1f
                if (t == 7 && s == null) s = src.copyOfRange(j + 4, j + 4 + l)
                if (t == 8 && p == null) p = src.copyOfRange(j + 4, j + 4 + l)
                j += 4 + l
            }
            if (ok && j == src.size) { // clean length-prefixed parse only
                if (sps[0] == null) sps[0] = s
                if (pps[0] == null) pps[0] = p
            }
            return src // already AVCC or unknown — pass through
        }

        val os = ByteArrayOutputStream()
        for ((off, len) in nals) {
            if (len <= 0) continue
            val nalType = src[off].toInt() and 0x1f
            val nal = src.copyOfRange(off, off + len)
            if (nalType == 7 && sps[0] == null) sps[0] = nal
            if (nalType == 8 && pps[0] == null) pps[0] = nal
            // skip SPS/PPS in-band (they live in CodecPrivate)
            if (nalType == 7 || nalType == 8) continue
            os.write(len shr 24); os.write(len shr 16); os.write(len shr 8); os.write(len)
            os.write(nal)
        }
        return os.toByteArray()
    }
}
