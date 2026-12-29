import AVFoundation
import CoreImage

/// Writes the zoomed, mirrored picture that is on screen to a movie, with sound from the default microphone.
/// Writer state is confined to `queue`; `framing` and `pending` are guarded by `lock`.
final class VideoRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    struct Framing: Sendable {
        var viewAspect: CGFloat
        var zoom: CGFloat
        var center: CGPoint
        var mirrored: Bool
    }

    /// Set once, before recording. Called when the movie can't be written any more.
    var onFailure: (@Sendable () -> Void)?

    private let queue = DispatchQueue(label: "Camera.record", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!

    private let lock = NSLock()
    private var framing = Framing(viewAspect: 1, zoom: 1, center: CGPoint(x: 0.5, y: 0.5), mirrored: true)
    private var pending = 0
    private var active = false

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var audioSession: AVCaptureSession?
    private var videoClock: CMClock?
    private var aspect: CGFloat = 1
    private var size = CGSize.zero
    private var lastVideoTime = CMTime.invalid

    func setFraming(_ new: Framing) { lock.withLock { framing = new } }

    /// Returns whether sound is being recorded.
    func start(imageSize: CGSize, videoClock: CMClock?, audio: Bool) async throws -> Bool {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Bool, Error>) in
            queue.async {
                done.resume(with: Result { try self.open(imageSize: imageSize, videoClock: videoClock, audio: audio) })
            }
        }
    }

    private func open(imageSize: CGSize, videoClock: CMClock?, audio: Bool) throws -> Bool {
        let framing = lock.withLock { self.framing }
        // The movie keeps one size; zooming in scales the crop up to it.
        aspect = framing.viewAspect
        let crop = CameraController.cropRect(imageSize: imageSize, viewAspect: aspect, zoom: 1, center: framing.center)
        size = CGSize(width: (crop.width / 2).rounded(.down) * 2, height: (crop.height / 2).rounded(.down) * 2)
        self.videoClock = videoClock
        lastVideoTime = .invalid

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Camera-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: Int(size.width * size.height * 5)],
        ])
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(video)
        videoInput = video

        audioInput = nil
        if audio, let session = makeAudioSession() {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000,
            ])
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            audioInput = input
            audioSession = session
            session.startRunning()
        }

        guard writer.startWriting() else {
            stopAudio()
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        self.writer = writer
        lock.withLock { active = true; pending = 0 }
        return audioInput != nil
    }

    /// The finished movie in the temporary folder, or nil if nothing was recorded.
    func stop() async throws -> URL? {
        lock.withLock { active = false }
        return try await withCheckedThrowingContinuation { (done: CheckedContinuation<URL?, Error>) in
            // Frames already queued are written first.
            queue.async {
                self.stopAudio()
                guard let writer = self.writer else { return done.resume(returning: nil) }
                self.writer = nil
                guard self.lastVideoTime.isValid, writer.status == .writing else {
                    let error = writer.error
                    writer.cancelWriting()
                    return done.resume(with: error.map { .failure($0) } ?? .success(nil))
                }
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                writer.finishWriting {
                    done.resume(with: writer.status == .completed
                        ? .success(writer.outputURL) : .failure(writer.error ?? CocoaError(.fileWriteUnknown)))
                }
            }
        }
    }

    // MARK: Video

    /// Called on the camera's frame queue.
    func append(_ sample: CMSampleBuffer, isMirrored: Bool) {
        let framing: Framing? = lock.withLock {
            // Dropping a frame beats holding on to the camera's few buffers.
            guard active, pending < 3 else { return nil }
            pending += 1
            return self.framing
        }
        guard let framing else { return }
        queue.async {
            autoreleasepool { self.write(sample, isMirrored: isMirrored, framing: framing) }
            self.lock.withLock { self.pending -= 1 }
        }
    }

    private func write(_ sample: CMSampleBuffer, isMirrored: Bool, framing: Framing) {
        guard let writer else { return }
        if writer.status == .failed {
            let wasActive = lock.withLock { () -> Bool in
                defer { active = false }
                return active
            }
            if wasActive { onFailure?() }
            return
        }
        guard writer.status == .writing, let videoInput, let adaptor,
              let source = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = hostTime(CMSampleBufferGetPresentationTimeStamp(sample), from: videoClock)
        guard !lastVideoTime.isValid || time > lastVideoTime else { return }
        if !lastVideoTime.isValid { writer.startSession(atSourceTime: time) }
        lastVideoTime = time
        guard videoInput.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }

        var image = CIImage(cvPixelBuffer: source)
        if isMirrored != framing.mirrored { image = image.oriented(.upMirrored) }
        let extent = image.extent
        let crop = CameraController.cropRect(imageSize: extent.size, viewAspect: aspect,
                                             zoom: framing.zoom, center: framing.center)
        guard !crop.isEmpty else { return }
        // Core Image has a bottom-left origin.
        image = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX - crop.minX, y: crop.maxY - extent.maxY))
            .transformed(by: CGAffineTransform(scaleX: size.width / crop.width, y: size.height / crop.height))

        var target: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target)
        guard let target else { return }
        context.render(image, to: target, bounds: CGRect(origin: .zero, size: size), colorSpace: colorSpace)
        adaptor.append(target, withPresentationTime: time)
    }

    // MARK: Sound

    private func makeAudioSession() -> AVCaptureSession? {
        guard let microphone = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: microphone) else { return nil }
        // Separate from the camera's session, so starting it never interrupts the picture.
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { return nil }
        session.addInput(input)
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)
        return session
    }

    private func stopAudio() {
        audioSession?.stopRunning()
        audioSession = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let writer, writer.status == .writing, lastVideoTime.isValid,
              let audioInput, audioInput.isReadyForMoreMediaData,
              let timing = try? sample.sampleTimingInfos().first else { return }
        // Both tracks use the host clock, which keeps them in sync.
        let time = hostTime(timing.presentationTimeStamp, from: audioSession?.synchronizationClock)
        let moved = CMSampleTimingInfo(duration: timing.duration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        if let copy = try? CMSampleBuffer(copying: sample, withNewTiming: [moved]) { audioInput.append(copy) }
    }

    private func hostTime(_ time: CMTime, from clock: CMClock?) -> CMTime {
        guard let clock else { return time }
        return CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock())
    }
}
