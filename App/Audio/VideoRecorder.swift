import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import ScreenCaptureKit

struct CameraInfo: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
}

enum VideoCaptureResult {
    case success
    case noVideoFrames
    case failed(String)
}

/// Composites video sources and writes the result with the amp's recorded audio.
final class VideoRecorder: NSObject, RecordedAudioSink, SCStreamOutput, @unchecked Sendable {
    let preview: VideoPreviewFeed
    let cameraDiscovery = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
        mediaType: .video,
        position: .unspecified
    )

    private let sessionQueue = DispatchQueue(label: "com.herojay.Amplifier.camera.session")
    private let writerQueue = DispatchQueue(label: "com.herojay.Amplifier.camera.writer")
    private var cameraCaptures: [String: VideoCameraCapture] = [:]

    // Frame, preview, and writer state are confined to writerQueue.
    private struct Frame {
        let buffer: CVPixelBuffer
        let capturedAt: UInt64
    }

    private let renderContext = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var frames: [VideoSourceID: Frame] = [:]
    private var cameraTokens: [String: UUID] = [:]
    private var screenStreamID: ObjectIdentifier?
    private var layers: [VideoLayer] = []
    private var frameTimer: DispatchSourceTimer?
    private var lastPreviewTime: UInt64 = 0

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioFormat: CMAudioFormatDescription?
    private var isWriting = false
    private var sessionStarted = false
    private var audioFrames: Int64 = 0
    private var videoFrameCount = 0
    private var startedAt: UInt64 = 0
    private var sampleRate: Double = 48000

    @MainActor override init() {
        preview = VideoPreviewFeed()
        super.init()
    }

    func cameras() -> [CameraInfo] {
        cameraDiscovery.devices.map { CameraInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    func configureCameras(_ ids: [String]) async -> [String] {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                continuation.resume(returning: self.setCameras(ids))
            }
        }
    }

    func stopCameras() {
        sessionQueue.async { _ = self.setCameras([]) }
    }

    private func setCameras(_ ids: [String]) -> [String] {
        let devices = cameraDiscovery.devices
        let disconnected = cameraCaptures.keys.filter { id in
            !ids.contains(id) || !devices.contains(where: { $0.uniqueID == id })
                || cameraCaptures[id]?.session.isRunning != true
        }
        for id in disconnected {
            cameraCaptures.removeValue(forKey: id)?.session.stopRunning()
            writerQueue.async {
                self.cameraTokens.removeValue(forKey: id)
                self.frames.removeValue(forKey: .camera(id))
            }
        }

        var failures: [String] = []
        for id in ids where cameraCaptures[id] == nil {
            guard let device = devices.first(where: { $0.uniqueID == id }) else { continue }
            do {
                let capture = try VideoCameraCapture(device: device, queue: writerQueue) { [weak self] token, buffer in
                    guard let self, self.cameraTokens[id] == token else { return }
                    self.receiveFrame(buffer, from: .camera(id))
                }
                let token = capture.token
                writerQueue.async { self.cameraTokens[id] = token }
                capture.session.startRunning()
                guard capture.session.isRunning else {
                    writerQueue.async {
                        self.cameraTokens.removeValue(forKey: id)
                        self.frames.removeValue(forKey: .camera(id))
                    }
                    failures.append(device.localizedName)
                    continue
                }
                cameraCaptures[id] = capture
            } catch {
                failures.append(device.localizedName)
            }
        }
        return failures
    }

    func setLayout(_ layers: [VideoLayer]) {
        writerQueue.async {
            self.layers = layers
            self.updateFrameTimer()
        }
    }

    func attachScreen(_ stream: SCStream) throws {
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: writerQueue)
        let id = ObjectIdentifier(stream)
        writerQueue.async {
            self.screenStreamID = id
            self.frames.removeValue(forKey: .screen)
        }
    }

    func detachScreen() {
        writerQueue.async {
            self.screenStreamID = nil
            self.frames.removeValue(forKey: .screen)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, screenStreamID == ObjectIdentifier(stream),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        receiveFrame(buffer, from: .screen)
    }

    private func receiveFrame(_ buffer: CVPixelBuffer, from source: VideoSourceID) {
        frames[source] = Frame(buffer: buffer, capturedAt: DispatchTime.now().uptimeNanoseconds)
    }

    func startWriting(to url: URL, sampleRate: Double) throws {
        try writerQueue.sync {
            try self.makeWriter(url: url, sampleRate: sampleRate)
            self.isWriting = true
            self.sessionStarted = false
            self.audioFrames = 0
            self.videoFrameCount = 0
            self.startedAt = DispatchTime.now().uptimeNanoseconds
            self.updateFrameTimer()
        }
    }

    func finishWriting() async -> VideoCaptureResult {
        await withCheckedContinuation { cont in
            writerQueue.async {
                self.isWriting = false
                self.updateFrameTimer()
                let frames = self.videoFrameCount
                let started = self.sessionStarted
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                guard let writer = self.writer else {
                    self.clearWriter()
                    cont.resume(returning: .failed("Video recording did not start."))
                    return
                }
                self.clearWriter()
                if writer.status == .failed {
                    cont.resume(returning: .failed(writer.error?.localizedDescription ?? "Couldn't finish the video take."))
                    return
                }
                if !started || frames == 0 {
                    writer.cancelWriting()
                    cont.resume(returning: .noVideoFrames)
                    return
                }
                writer.finishWriting {
                    if writer.status != .completed {
                        let message = writer.error?.localizedDescription ?? "Couldn't finish the video take."
                        cont.resume(returning: .failed(message))
                    } else {
                        cont.resume(returning: .success)
                    }
                }
            }
        }
    }

    func abortWriting() {
        writerQueue.sync {
            self.isWriting = false
            self.updateFrameTimer()
            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()
            self.writer?.cancelWriting()
            self.clearWriter()
        }
    }

    func appendRecordedAudio(_ samples: [Float], count: Int) {
        guard count > 0 else { return }
        let copy = Array(samples.prefix(count))
        writerQueue.async { [weak self] in
            self?.writeAudio(copy)
        }
    }

    private func updateFrameTimer() {
        guard !layers.isEmpty || isWriting else {
            frameTimer?.cancel()
            frameTimer = nil
            publishPreview(nil, liveSources: [])
            return
        }
        guard frameTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.renderFrame() }
        frameTimer = timer
        timer.resume()
    }

    private func renderFrame() {
        let now = DispatchTime.now().uptimeNanoseconds
        let shouldPreview = now - lastPreviewTime >= 66_000_000
        let shouldWrite = isWriting && videoInput?.isReadyForMoreMediaData == true
        guard shouldPreview || shouldWrite else { return }

        var buffers: [VideoSourceID: CVPixelBuffer] = [:]
        for layer in layers {
            guard let frame = frames[layer.id] else { continue }
            if layer.id == .screen || now - frame.capturedAt < 1_500_000_000 {
                buffers[layer.id] = frame.buffer
            }
        }

        // Once a take has started, keep its timeline running through source changes.
        let scene = buffers.isEmpty && videoFrameCount == 0 ? nil : VideoComposition.image(layers: layers, frames: buffers)
        if shouldPreview {
            lastPreviewTime = now
            let image = buffers.isEmpty ? nil : scene.flatMap { scene in
                let preview = scene.transformed(by: CGAffineTransform(scaleX: 1.0 / 3, y: 1.0 / 3))
                return renderContext.createCGImage(preview, from: preview.extent)
            }
            publishPreview(image, liveSources: Set(buffers.keys))
        }
        if shouldWrite, let scene {
            writeVideo(scene, at: now)
        }
    }

    private func publishPreview(_ image: CGImage?, liveSources: Set<VideoSourceID>) {
        DispatchQueue.main.async { [preview] in
            preview.image = image
            if preview.liveSources != liveSources { preview.liveSources = liveSources }
        }
    }

    private func makeWriter(url: URL, sampleRate: Double) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let width = Int(VideoComposition.size.width)
        let height = Int(VideoComposition.size.height)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(2_500_000, width * height * 4),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 30
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            throw Self.error(33, "Couldn't create the video take.")
        }
        writer.add(videoInput)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        let formatStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &format
        )
        guard formatStatus == noErr, let format else {
            throw Self.error(33, "Couldn't create the video audio track.")
        }

        let audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: Self.audioOutputSettings(sampleRate: sampleRate),
            sourceFormatHint: format
        )
        audioInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(audioInput) else {
            throw Self.error(33, "Couldn't create the video audio track.")
        }
        writer.add(audioInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )

        guard writer.startWriting() else {
            throw writer.error ?? Self.error(33, "Couldn't start the video take.")
        }

        self.writer = writer
        self.videoInput = videoInput
        self.audioInput = audioInput
        self.adaptor = adaptor
        self.audioFormat = format
        self.sampleRate = sampleRate > 1 ? sampleRate : 48000
    }

    private func ensureSessionStarted() {
        guard !sessionStarted, let writer, writer.status == .writing else { return }
        writer.startSession(atSourceTime: .zero)
        sessionStarted = true
    }

    private func writeVideo(_ image: CIImage, at now: UInt64) {
        guard let writer, writer.status == .writing, let adaptor else { return }
        ensureSessionStarted()
        guard let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return }
        renderContext.render(image, to: buffer, bounds: VideoComposition.bounds, colorSpace: colorSpace)
        let timestamp = CMTime(value: Int64(now - startedAt), timescale: 1_000_000_000)
        if adaptor.append(buffer, withPresentationTime: timestamp) {
            videoFrameCount += 1
        }
    }

    private func writeAudio(_ samples: [Float]) {
        guard isWriting,
              let writer, writer.status == .writing,
              let audioInput, let audioFormat else { return }
        let count = samples.count
        guard count > 0 else { return }
        let rate = Int32(max(1, sampleRate.rounded()))
        let pts = CMTime(value: audioFrames, timescale: rate)
        audioFrames += Int64(count)
        guard audioInput.isReadyForMoreMediaData else { return }

        var sampleBuffer: CMSampleBuffer?
        let status = samples.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            var block: CMBlockBuffer?
            var err = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: raw.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: raw.count,
                flags: 0,
                blockBufferOut: &block
            )
            guard err == noErr, let block else { return err }
            err = CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: raw.count
            )
            guard err == noErr else { return err }
            return CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                formatDescription: audioFormat,
                sampleCount: count,
                presentationTimeStamp: pts,
                packetDescriptions: nil,
                sampleBufferOut: &sampleBuffer
            )
        }
        guard status == noErr, let sampleBuffer else { return }
        ensureSessionStarted()
        _ = audioInput.append(sampleBuffer)
    }

    private func clearWriter() {
        writer = nil
        videoInput = nil
        audioInput = nil
        adaptor = nil
        audioFormat = nil
        sessionStarted = false
    }

    private static func audioOutputSettings(sampleRate: Double) -> [String: Any] {
        if sampleRate == 44100 || sampleRate == 48000 {
            return [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 256_000
            ]
        }
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "xzyqrn amp", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private final class VideoCameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let token = UUID()
    let session = AVCaptureSession()
    private let receive: (UUID, CVPixelBuffer) -> Void

    init(device: AVCaptureDevice, queue: DispatchQueue, receive: @escaping (UUID, CVPixelBuffer) -> Void) throws {
        self.receive = receive
        super.init()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw NSError(domain: "xzyqrn amp", code: 32)
        }
        session.addInput(input)
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(output)
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        if let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) { receive(token, buffer) }
    }
}
