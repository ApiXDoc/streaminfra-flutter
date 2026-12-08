import AVFoundation
import Flutter
import VideoToolbox

/**
 * Camera + mic → VideoToolbox H.264 + AudioConverter AAC → EBML muxer →
 * POST /ingest/{tenant}/{channel}?seq=N — the iOS half of the native
 * broadcaster — the phone emits WebM chunks directly (no relay, no RTC SDK).
 *
 * NOTE: VideoToolbox emits AVCC (length-prefixed) H.264 — exactly what the
 * EBML muxer stores. SPS/PPS are read from the CMFormatDescription on the
 * first keyframe and become avcC → CodecPrivate.
 */
final class StreamInfraBroadcaster: NSObject {

    static let timesliceMs: Int64 = 3000
    private let sampleRate = 44100

    // ── public ──────────────────────────────────────────────────────────
    private(set) var running = false
    var front = true
    var audioEnabled = true
    var videoEnabled = true
    let previewView = StreamInfraPreviewView()

    private var ingestUrl = ""
    private var session: AVCaptureSession?
    private var compression: VTCompressionSession?
    private var converter: AudioConverterRef?
    private var aacConfig: [UInt8]?
    private var sps: [UInt8]?
    private var pps: [UInt8]?

    private let blockQ = DispatchQueue(label: "si.blocks")
    private let muxQ = DispatchQueue(label: "si.mux", qos: .userInitiated)
    private var blocks = [Ebml.Block]()
    private var seq: Int64 = 0
    private var startMs: Int64 = 0
    private var clusterStartUs: Int64 = -1
    private var muxTimer: DispatchSourceTimer?
    private var pendingClusters = [[Ebml.Block]]()

    // MARK: - control

    func start(url: String, front: Bool, width: Int, height: Int,
               fps: Int, videoBps: Int, audioBps: Int) throws {
        guard !running else { return }
        ingestUrl = url
        self.front = front
        seq = 0; sps = nil; pps = nil; aacConfig = nil
        blocks.removeAll(); pendingClusters.removeAll()
        startMs = Int64(Date().timeIntervalSince1970 * 1000)
        running = true

        try setupCapture(width: width, height: height, fps: fps)
        try setupVideoEncoder(width: width, height: height, fps: fps, bps: videoBps)
        try setupAudioEncoder(bps: audioBps)
        startMuxTimer()
    }

    func stop(delete: Bool = true) {
        running = false
        muxTimer?.cancel(); muxTimer = nil
        session?.stopRunning()
        if let c = compression { VTCompressionSessionInvalidate(c) }
        compression = nil
        if let c = converter { AudioConverterDispose(c) }
        converter = nil
        flushCluster()
        if delete {
            var req = URLRequest(url: URL(string: ingestUrl)!)
            req.httpMethod = "DELETE"; req.timeoutInterval = 5
            URLSession.shared.dataTask(with: req).resume()
        }
    }

    func switchCamera() {
        front = !front
        guard let s = session else { return }
        s.beginConfiguration()
        s.inputs.forEach { s.removeInput($0) }
        try? addVideoInput(to: s); try? addAudioInput(to: s)
        s.commitConfiguration()
    }

    // MARK: - capture

    private func setupCapture(width: Int, height: Int, fps: Int) throws {
        let s = AVCaptureSession()
        s.sessionPreset = .hd1280x720
        try addVideoInput(to: s); try addAudioInput(to: s)

        let vOut = AVCaptureVideoDataOutput()
        vOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                              kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        vOut.setSampleBufferDelegate(self, queue: blockQ)
        s.addOutput(vOut)

        let aOut = AVCaptureAudioDataOutput()
        aOut.setSampleBufferDelegate(self, queue: blockQ)
        s.addOutput(aOut)

        previewView.attach(session: s)
        s.startRunning()
        session = s
    }

    private func addVideoInput(to s: AVCaptureSession) throws {
        let pos: AVCaptureDevice.Position = front ? .front : .back
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera,
                                                for: .video, position: pos) else { return }
        let input = try AVCaptureDeviceInput(device: dev)
        if s.canAddInput(input) { s.addInput(input) }
    }

    private func addAudioInput(to s: AVCaptureSession) throws {
        guard let dev = AVCaptureDevice.default(for: .audio) else { return }
        let input = try AVCaptureDeviceInput(device: dev)
        if s.canAddInput(input) { s.addInput(input) }
    }

    // MARK: - video encoder (VideoToolbox → AVCC blocks)

    private func setupVideoEncoder(width: Int, height: Int, fps: Int, bps: Int) throws {
        var sessionOut: VTCompressionSession?
        let cb: VTCompressionOutputCallback = { refcon, _, status, _, sample in
            guard status == noErr, let sample,
                  let me = Unmanaged<StreamInfraBroadcaster>.fromOpaque(refcon!).takeUnretainedValue() as StreamInfraBroadcaster? else { return }
            me.onEncodedVideo(sample)
        }
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: cb, refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &sessionOut)
        guard status == noErr, let cs = sessionOut else {
            throw NSError(domain: "si", code: Int(status))
        }
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: fps * Int(StreamInfraBroadcaster.timesliceMs / 1000)))
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bps))
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: NSNumber(value: fps))
        VTCompressionSessionPrepareToEncodeFrames(cs)
        compression = cs
    }

    private func onEncodedVideo(_ sample: CMSampleBuffer) {
        guard let data = CMSampleBufferGetDataBuffer(sample) else { return }
        // AVCC payload = [len32|nal]* — straight into the SimpleBlock
        var length = 0; var ptr: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(data, atOffset: 0, lengthAtOffsetOut: nil,
                                    totalLengthOut: &length, dataPointerOut: &ptr)
        guard let p = ptr else { return }
        let payload = Array(UnsafeBufferPointer(start: UnsafePointer<UInt8>(OpaquePointer(p)), count: length))

        // keyframe?
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        var keyframe = true
        if let arr = attachments as? [[CFString: Any]], let first = arr.first {
            if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool { keyframe = !notSync }
        }

        // SPS/PPS from the format description (once — they go into avcC)
        if sps == nil, let fmt = CMSampleBufferGetFormatDescription(sample) {
            var spsLen = 0, ppsLen = 0, count = 0
            var spsP: UnsafePointer<UInt8>?, ppsP: UnsafePointer<UInt8>?
            var nalLen: Int32 = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: &spsP,
                parameterSetSizeOut: &spsLen, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalLen)
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 1, parameterSetPointerOut: &ppsP,
                parameterSetSizeOut: &ppsLen, parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil)
            if let sp = spsP { sps = Array(UnsafeBufferPointer(start: sp, count: spsLen)) }
            if let pp = ppsP { pps = Array(UnsafeBufferPointer(start: pp, count: ppsLen)) }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let ptsUs = Int64(CMTimeGetSeconds(pts) * 1_000_000)
        push(Ebml.Block(track: 1, tsUs: ptsUs, keyframe: keyframe, payload: payload))
    }

    // MARK: - audio encoder (AudioConverter PCM→AAC)

    private func setupAudioEncoder(bps: Int) throws {
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
            mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        var conv: AudioConverterRef?
        guard AudioConverterNew(&inDesc, &outDesc, &conv) == noErr, let c = conv else {
            throw NSError(domain: "si", code: -1)
        }
        var rate = UInt32(bps)
        AudioConverterSetProperty(c, kAudioConverterEncodeBitRate,
                                  UInt32(MemoryLayout.size(ofValue: rate)), &rate)
        var cookieSize: UInt32 = 0
        AudioConverterGetPropertyInfo(c, kAudioConverterCompressionMagicCookie,
                                      &cookieSize, nil)
        if cookieSize > 0 {
            var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
            AudioConverterGetProperty(c, kAudioConverterCompressionMagicCookie,
                                      &cookieSize, &cookie)
            aacConfig = cookie
        }
        converter = c
    }

    private func onAudioBuffer(_ sample: CMSampleBuffer) {
        guard audioEnabled, let conv = converter,
              let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var len = 0; var ptr: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                    totalLengthOut: &len, dataPointerOut: &ptr)
        guard let src = ptr, len > 0 else { return }

        var out = [UInt8](repeating: 0, count: 4096)
        var outPacket = AudioBuffer(mNumberChannels: 1,
                                  mDataByteSize: UInt32(out.count),
                                  mData: &out)
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: outPacket)
        var ioPackets: UInt32 = 1
        var consumed = 0
        let srcLen = len
        let ctx = UnsafeMutablePointer<(UnsafeMutablePointer<CChar>, Int)>.allocate(capacity: 1)
        ctx.initialize(to: (src, srcLen))
        defer { ctx.deallocate() }
        let status = AudioConverterFillComplexBuffer(
            conv, { _, ioNumPackets, ioData, outDescPtr, ctxPtr -> OSStatus in
                let c = ctxPtr!.assumingMemoryBound(to: (UnsafeMutablePointer<CChar>, Int).self).pointee
                if c.1 <= 0 || ioNumPackets.pointee == 0 { ioNumPackets.pointee = 0; return -1 }
                let n = min(Int(ioNumPackets.pointee) * 2, c.1)
                var buf = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n), mData: c.0)
                ioData.pointee = AudioBufferList(mNumberBuffers: 1, mBuffers: buf)
                outDescPtr?.pointee = AudioStreamPacketDescription(
                    mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(n))
                ioNumPackets.pointee = 0
                return noErr
            }, ctx, &ioPackets, &list, nil)
        guard status == noErr || status == -1, list.mBuffers.mDataByteSize > 0 else { return }
        let frame = Array(out.prefix(Int(list.mBuffers.mDataByteSize)))
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        push(Ebml.Block(track: 2, tsUs: Int64(CMTimeGetSeconds(pts) * 1_000_000),
                        keyframe: false, payload: frame))
    }

    // MARK: - mux + upload

    private func push(_ b: Ebml.Block) {
        blockQ.async {
            if self.clusterStartUs < 0 { self.clusterStartUs = b.tsUs }
            self.blocks.append(b)
        }
    }

    private func startMuxTimer() {
        let t = DispatchSource.makeTimerSource(queue: muxQ)
        t.schedule(deadline: .now() + .milliseconds(Int(StreamInfraBroadcaster.timesliceMs)),
                   repeating: .milliseconds(Int(StreamInfraBroadcaster.timesliceMs)))
        t.setEventHandler { [weak self] in self?.flushCluster() }
        t.resume()
        muxTimer = t
    }

    private func flushCluster() {
        blockQ.sync {
            guard !blocks.isEmpty else { return }
            pendingClusters.append(blocks)
            blocks.removeAll()
        }
        while let next = pendingClusters.first {
            pendingClusters.removeFirst()
            if seq == 0 {
                guard let s = sps, let p = pps, let a = aacConfig else {
                    pendingClusters.insert(next, at: 0); return
                }
                post(Ebml.initSegment(width: 1280, height: 720,
                                      avcC: Ebml.avcC(sps: s, pps: p),
                                      aacConfig: a, sampleRate: sampleRate, channels: 1))
            }
            post(Ebml.cluster(next.first!.tsUs / 1000, next))
        }
    }

    private func post(_ bytes: [UInt8]) {
        let sep = ingestUrl.contains("?") ? "&" : "?"
        var req = URLRequest(url: URL(string: "\(ingestUrl)\(sep)seq=\(seq)")!)
        seq += 1
        req.httpMethod = "POST"; req.httpBody = Data(bytes)
        req.timeoutInterval = 10
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        URLSession.shared.dataTask(with: req).resume()
    }
}

// MARK: - capture callbacks

extension StreamInfraBroadcaster: AVCaptureVideoDataOutputSampleBufferDelegate,
                                   AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard running else { return }
        if output is AVCaptureVideoDataOutput {
            guard videoEnabled, let cs = compression,
                  let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            VTCompressionSessionEncodeFrame(cs, imageBuffer: pb,
                presentationTimeStamp: pts, duration: .invalid,
                frameProperties: nil, infoFlagsOut: nil, outputHandler: nil)
        } else {
            onAudioBuffer(sampleBuffer)
        }
    }
}

// MARK: - Flutter preview view

final class StreamInfraPreviewView: UIView {
    private let previewLayer = AVCaptureVideoPreviewLayer()
    override init(frame: CGRect) {
        super.init(frame: frame)
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
    }
    func attach(session: AVCaptureSession) {
        DispatchQueue.main.async { self.previewLayer.session = session }
    }
}

// MARK: - Flutter registration

final class StreamInfraPlatformView: NSObject, FlutterPlatformView {
    private let container: UIView
    init(broadcaster: StreamInfraBroadcaster) {
        container = broadcaster.previewView
        super.init()
    }
    func view() -> UIView { container }
}

final class StreamInfraPlatformViewFactory: NSObject, FlutterPlatformViewFactory {
    private let broadcaster: StreamInfraBroadcaster
    init(broadcaster: StreamInfraBroadcaster) { self.broadcaster = broadcaster }
    func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
                arguments args: Any?) -> FlutterPlatformView {
        StreamInfraPlatformView(broadcaster: broadcaster)
    }
}

@objc final class StreamInfraChannel: NSObject {
    let broadcaster = StreamInfraBroadcaster()

    func register(messenger: FlutterBinaryMessenger, registrar: FlutterPluginRegistrar) {
        FlutterMethodChannel(name: "streaminfra/broadcaster",
                             binaryMessenger: messenger)
            .setMethodCallHandler { [weak self] call, result in
                guard let self else { return }
                switch call.method {
                case "start":
                    let a = (call.arguments as? [String: Any]) ?? [:]
                    guard let url = a["url"] as? String else {
                        result(FlutterError(code: "args", message: "url required", details: nil)); return
                    }
                    do {
                        try self.broadcaster.start(
                            url: url, front: a["front"] as? Bool ?? true,
                            width: a["width"] as? Int ?? 1280,
                            height: a["height"] as? Int ?? 720,
                            fps: a["fps"] as? Int ?? 30,
                            videoBps: a["videoBps"] as? Int ?? 2_500_000,
                            audioBps: a["audioBps"] as? Int ?? 96_000)
                        result(true)
                    } catch {
                        result(FlutterError(code: "start_failed",
                                            message: error.localizedDescription, details: nil))
                    }
                case "stop": self.broadcaster.stop(); result(true)
                case "switchCamera": self.broadcaster.switchCamera(); result(true)
                case "setAudioEnabled":
                    self.broadcaster.audioEnabled = call.arguments as? Bool ?? true; result(true)
                case "setVideoEnabled":
                    self.broadcaster.videoEnabled = call.arguments as? Bool ?? true; result(true)
                case "stats":
                    result(["seq": self.broadcaster.seqForStats,
                            "running": self.broadcaster.running])
                default: result(FlutterMethodNotImplemented)
                }
            }
        registrar.register(StreamInfraPlatformViewFactory(broadcaster: broadcaster),
                           withId: "streaminfra_preview")
    }
}

extension StreamInfraBroadcaster {
    var seqForStats: Int64 { seq }
}
