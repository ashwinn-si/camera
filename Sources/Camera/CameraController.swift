import AppKit
@preconcurrency import AVFoundation
import Combine
import CoreImage
import ImageIO
import SwiftUI

// MARK: - Controller

@MainActor
final class CameraController: NSObject, ObservableObject {
    enum Status: Equatable {
        case idle, requestingAccess, denied, noCamera, running, failed(String)
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var devices: [AVCaptureDevice] = []
    @Published private(set) var selectedDeviceID: String?
    @Published private(set) var aspectRatio: CGFloat = 16.0 / 9.0
    @Published private(set) var zoom: CGFloat = 1 { didSet { updateFraming() } }
    @Published private(set) var zoomCenter = CGPoint(x: 0.5, y: 0.5) { didSet { updateFraming() } }

    /// Width/height of the on-screen preview. The video fills it, so the overflow is cropped from photos too.
    @Published private(set) var viewAspect: CGFloat = 16.0 / 9.0 { didSet { updateFraming() } }

    static let maxZoom: CGFloat = 8
    private static let savedDeviceKey = "cameraID"

    /// Created once, before the session is configured, so the main thread never contends with it.
    fileprivate let previewLayer: AVCaptureVideoPreviewLayer

    private let engine = CaptureEngine()
    private var observers = Set<AnyCancellable>()
    private var wantsRunning = false
    private var mirrored = true { didSet { updateFraming() } }
    private let recorder = VideoRecorder()
    /// Called when a movie can no longer be written, for example because the disk is full.
    var onRecordingFailure: (() -> Void)?
    /// Device the engine is running or being configured with; nil forces a reconfigure.
    private var activeDeviceID: String?
    /// Identifies the newest configure/stop request so that late completions are ignored.
    private var generation = 0
    private var retryCount = 0
    private var lastRuntimeError = Date.distantPast

    override init() {
        previewLayer = AVCaptureVideoPreviewLayer(session: engine.session)
        previewLayer.videoGravity = .resize
        super.init()

        engine.frames.onFrame = { [recorder] in recorder.append($0, isMirrored: $1) }
        recorder.onFailure = { [weak self] in
            DispatchQueue.main.async { self?.onRecordingFailure?() }
        }
        engine.frames.onSizeChange = { [weak self] size in
            DispatchQueue.main.async {
                guard let self, size.width > 0, size.height > 0 else { return }
                let ratio = size.width / size.height
                if abs(ratio - self.aspectRatio) > 0.0001 { self.aspectRatio = ratio }
            }
        }
        observe(AVCaptureDevice.wasConnectedNotification) { $0.retryCount = 0; $0.refreshDevices() }
        observe(AVCaptureDevice.wasDisconnectedNotification) { controller, note in
            if let device = note.object as? AVCaptureDevice,
               device.uniqueID == controller.activeDeviceID {
                controller.engine.frames.clear()
                controller.activeDeviceID = nil
            }
            controller.refreshDevices()
        }
        observe(AVCaptureSession.runtimeErrorNotification, object: engine.session) { controller, note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            controller.handleRuntimeError(error?.localizedDescription ?? "The camera stopped unexpectedly.")
        }
        observe(AVCaptureSession.wasInterruptedNotification, object: engine.session) { controller, _ in
            guard controller.wantsRunning else { return }
            controller.engine.frames.clear()
            controller.status = .failed("The camera was interrupted.")
        }
        observe(AVCaptureSession.interruptionEndedNotification, object: engine.session) { controller, _ in
            controller.activeDeviceID = nil
            controller.refreshDevices()
        }
    }

    // MARK: Lifecycle

    func start() {
        wantsRunning = true
        retryCount = 0
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            refreshDevices()
        case .notDetermined:
            guard status != .requestingAccess else { return }
            status = .requestingAccess
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.status = granted ? .idle : .denied
                    if granted { self.refreshDevices() }
                }
            }
        default:
            status = .denied
        }
    }

    func stop() {
        wantsRunning = false
        shutDownSession()
        if status != .requestingAccess, status != .denied { status = .idle }
    }

    func select(deviceID: String) {
        guard let device = devices.first(where: { $0.uniqueID == deviceID }) else { return }
        UserDefaults.standard.set(deviceID, forKey: Self.savedDeviceKey)
        retryCount = 0
        if wantsRunning {
            if deviceID != activeDeviceID { configure(device) }
        } else {
            selectedDeviceID = deviceID
        }
    }

    func setMirrored(_ on: Bool) {
        guard on != mirrored else { return }
        mirrored = on
        // The centre is in displayed coordinates: reflect it to stay on the same subject.
        zoomCenter.x = 1 - zoomCenter.x
        engine.setMirrored(on)
    }

    private func refreshDevices() {
        guard wantsRunning else { return }
        engine.discover { [weak self] found in
            DispatchQueue.main.async { self?.apply(devices: found) }
        }
    }

    private func apply(devices found: [AVCaptureDevice]) {
        devices = found
        guard wantsRunning else { return }
        guard !found.isEmpty else {
            shutDownSession()
            selectedDeviceID = nil
            status = .noCamera
            return
        }
        if let activeDeviceID, found.contains(where: { $0.uniqueID == activeDeviceID }) { return }

        let savedID = UserDefaults.standard.string(forKey: Self.savedDeviceKey)
        let device = found.first { $0.uniqueID == savedID }
            ?? found.first { $0.deviceType == .builtInWideAngleCamera }
            ?? found.first { $0.deviceType != .deskViewCamera }
            ?? found[0]
        configure(device)
    }

    private func configure(_ device: AVCaptureDevice) {
        generation += 1
        let request = generation
        if selectedDeviceID != nil, selectedDeviceID != device.uniqueID { resetZoom() }
        activeDeviceID = device.uniqueID
        selectedDeviceID = device.uniqueID
        if status != .running { status = .idle }

        engine.configure(device: device, mirrored: mirrored) { [weak self] errorMessage in
            DispatchQueue.main.async {
                guard let self, request == self.generation, self.wantsRunning else { return }
                if let errorMessage {
                    self.activeDeviceID = nil
                    self.status = .failed(errorMessage)
                } else {
                    self.status = .running
                }
            }
        }
    }

    private func shutDownSession() {
        generation += 1
        activeDeviceID = nil
        engine.stop()
    }

    private func handleRuntimeError(_ message: String) {
        guard wantsRunning else { return }
        shutDownSession()
        status = .failed(message)

        if Date().timeIntervalSince(lastRuntimeError) > 30 { retryCount = 0 }
        lastRuntimeError = Date()
        guard retryCount < 3 else { return }
        retryCount += 1
        let request = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == request else { return }
            self.refreshDevices()
        }
    }

    private func observe(_ name: Notification.Name, object: AnyObject? = nil,
                         _ handler: @escaping @MainActor (CameraController, Notification) -> Void) {
        NotificationCenter.default.publisher(for: name, object: object)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self, note)
                }
            }
            .store(in: &observers)
    }

    private func observe(_ name: Notification.Name,
                         _ handler: @escaping @MainActor (CameraController) -> Void) {
        observe(name, object: nil) { controller, _ in handler(controller) }
    }

    // MARK: Zoom

    /// Fraction of the full video frame that is visible, per axis.
    var visibleSize: CGSize { Self.visibleSize(videoAspect: aspectRatio, viewAspect: viewAspect, zoom: zoom) }

    func setViewAspect(_ aspect: CGFloat) {
        guard aspect.isFinite, aspect > 0, abs(aspect - viewAspect) > 0.0001 else { return }
        viewAspect = aspect
        zoomCenter = Self.clampedCenter(zoomCenter, visible: visibleSize)
    }

    func setZoom(_ z: CGFloat) {
        guard z.isFinite else { return }
        zoom = min(max(z, 1), Self.maxZoom)
        zoomCenter = Self.clampedCenter(zoomCenter, visible: visibleSize)
    }

    func pan(byNormalized d: CGSize) {
        guard d.width.isFinite, d.height.isFinite else { return }
        let moved = CGPoint(x: zoomCenter.x + d.width, y: zoomCenter.y + d.height)
        zoomCenter = Self.clampedCenter(moved, visible: visibleSize)
    }

    func resetZoom() {
        zoom = 1
        zoomCenter = CGPoint(x: 0.5, y: 0.5)
    }

    nonisolated static func visibleSize(videoAspect: CGFloat, viewAspect: CGFloat, zoom: CGFloat) -> CGSize {
        let z = max(zoom, 1)
        return viewAspect > videoAspect
            ? CGSize(width: 1 / z, height: videoAspect / viewAspect / z)
            : CGSize(width: viewAspect / videoAspect / z, height: 1 / z)
    }

    nonisolated static func clampedCenter(_ c: CGPoint, visible: CGSize) -> CGPoint {
        let w = visible.width / 2, h = visible.height / 2
        return CGPoint(x: min(max(c.x, w), 1 - w), y: min(max(c.y, h), 1 - h))
    }

    /// Visible pixels: top-left origin, integral, always inside the image.
    nonisolated static func cropRect(imageSize: CGSize, viewAspect: CGFloat, zoom: CGFloat, center: CGPoint) -> CGRect {
        let fullWidth = imageSize.width.rounded(.down)
        let fullHeight = imageSize.height.rounded(.down)
        guard fullWidth >= 1, fullHeight >= 1 else { return .zero }
        let visible = visibleSize(videoAspect: fullWidth / fullHeight, viewAspect: viewAspect, zoom: zoom)
        let width = min(max((fullWidth * visible.width).rounded(), 1), fullWidth)
        let height = min(max((fullHeight * visible.height).rounded(), 1), fullHeight)
        let x = min(max((center.x * fullWidth - width / 2).rounded(), 0), fullWidth - width)
        let y = min(max((center.y * fullHeight - height / 2).rounded(), 0), fullHeight - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    // MARK: Capture

    private func updateFraming() {
        recorder.setFraming(.init(viewAspect: viewAspect, zoom: zoom, center: zoomCenter, mirrored: mirrored))
    }

    /// Records what the preview shows until `stopRecording`. Without a usable microphone the movie is silent.
    /// Returns whether sound is being recorded.
    func startRecording(audio: Bool) async throws -> Bool {
        let hasAudio = audio ? await AVCaptureDevice.requestAccess(for: .audio) : false
        guard let frame = engine.frames.latest() else { throw CaptureEngine.error("The camera isn’t ready.") }
        updateFraming()
        let size = CGSize(width: CVPixelBufferGetWidth(frame.buffer), height: CVPixelBufferGetHeight(frame.buffer))
        return try await recorder.start(imageSize: size, videoClock: engine.session.synchronizationClock, audio: hasAudio)
    }

    /// A finished movie in the temporary folder.
    func stopRecording() async throws -> URL? { try await recorder.stop() }

    /// Grabs the frame and crop now and encodes them in the background. Nil if the camera has no current frame.
    func captureJPEG() -> Task<Data?, Never>? {
        guard let frame = engine.frames.latest() else { return nil }
        let zoom = zoom, center = zoomCenter, viewAspect = viewAspect
        let flip = frame.isMirrored != mirrored
        return Task {
            await withCheckedContinuation { continuation in
                JPEGEncoder.queue.async {
                    let data = autoreleasepool {
                        JPEGEncoder.encode(frame.buffer, flip: flip, viewAspect: viewAspect, zoom: zoom, center: center)
                    }
                    continuation.resume(returning: data)
                }
            }
        }
    }
}

// MARK: - Encoding

private enum JPEGEncoder {
    static let queue = DispatchQueue(label: "Camera.encode", qos: .userInitiated, attributes: .concurrent)
    // CIContext is thread-safe, so overlapping captures share it.
    static let context = CIContext(options: [.cacheIntermediates: false])
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    static func encode(_ buffer: CVPixelBuffer, flip: Bool, viewAspect: CGFloat, zoom: CGFloat, center: CGPoint) -> Data? {
        var image = CIImage(cvPixelBuffer: buffer)
        // Normally the connection has already mirrored the frame; this covers unsupported connections.
        if flip { image = image.oriented(.upMirrored) }
        let extent = image.extent
        let crop = CameraController.cropRect(imageSize: extent.size, viewAspect: viewAspect, zoom: zoom, center: center)
        guard !crop.isEmpty else { return nil }
        // Core Image has a bottom-left origin.
        let rect = CGRect(x: extent.minX + crop.minX, y: extent.maxY - crop.maxY,
                          width: crop.width, height: crop.height)
        let output = image.cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return context.jpegRepresentation(of: output, colorSpace: colorSpace, options: [quality: 0.92])
    }
}

// MARK: - Newest frame

private struct CapturedFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let isMirrored: Bool
    let arrival: CFTimeInterval
}

/// Holds exactly one frame. All mutable state is guarded by `lock`.
private final class FrameStore: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// Set once, before the session starts.
    var onSizeChange: (@Sendable (CGSize) -> Void)?
    var onFrame: (@Sendable (CMSampleBuffer, Bool) -> Void)?

    private let lock = NSLock()
    private var frame: CapturedFrame?
    private var accepted: AVCaptureConnection?
    private var lastSize = CGSize.zero

    /// Only frames from this connection are kept, which drops late ones from a previous device.
    func accept(_ connection: AVCaptureConnection?) {
        lock.withLock {
            accepted = connection
            frame = nil
            lastSize = .zero
        }
    }

    func clear() {
        lock.withLock { frame = nil }
    }

    /// Nil if there is no frame, or if the camera has stalled and the frame is stale.
    func latest() -> CapturedFrame? {
        lock.withLock {
            guard let frame, CACurrentMediaTime() - frame.arrival < 1 else { return nil }
            return frame
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let new = CapturedFrame(buffer: buffer, isMirrored: connection.isVideoMirrored,
                                arrival: CACurrentMediaTime())
        let (isCurrent, sizeChanged): (Bool, Bool) = lock.withLock {
            guard connection === accepted else { return (false, false) }
            frame = new
            defer { lastSize = size }
            return (true, size != lastSize)
        }
        if isCurrent { onFrame?(sampleBuffer, new.isMirrored) }
        if sizeChanged { onSizeChange?(size) }
    }
}

// MARK: - Session

/// Owns the capture session. Every session mutation happens on `queue`.
private final class CaptureEngine: @unchecked Sendable {
    let session = AVCaptureSession()
    let frames = FrameStore()

    private let queue = DispatchQueue(label: "Camera.session", qos: .userInitiated)
    private let frameQueue = DispatchQueue(label: "Camera.frames", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private lazy var discovery = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
        mediaType: .video, position: .unspecified)

    func discover(_ completion: @escaping @Sendable ([AVCaptureDevice]) -> Void) {
        queue.async { completion(self.discovery.devices) }
    }

    func stop() {
        frames.accept(nil)
        queue.async {
            self.frames.accept(nil)
            if self.session.isRunning { self.session.stopRunning() }
            // Release the device so that other apps, and a reconnect, get a clean start.
            self.session.beginConfiguration()
            self.session.inputs.forEach(self.session.removeInput)
            self.session.commitConfiguration()
        }
    }

    func setMirrored(_ on: Bool) {
        queue.async { self.applyMirroring(on) }
    }

    /// Completes with an error message, or nil on success.
    func configure(device: AVCaptureDevice, mirrored: Bool,
                   completion: @escaping @Sendable (String?) -> Void) {
        frames.accept(nil)
        queue.async {
            do {
                try self.run(device: device, mirrored: mirrored)
                completion(nil)
            } catch {
                self.frames.accept(nil)
                completion(error.localizedDescription)
            }
        }
    }

    private func run(device: AVCaptureDevice, mirrored: Bool) throws {
        frames.accept(nil)
        if session.isRunning { session.stopRunning() }

        do {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            session.inputs.forEach(session.removeInput)

            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { throw Self.error("This camera can't be used.") }
            session.addInput(input)
            if session.canSetSessionPreset(.high) { session.sessionPreset = .high }

            if !session.outputs.contains(output) {
                guard session.canAddOutput(output) else { throw Self.error("Video output is unavailable.") }
                session.addOutput(output)
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(frames, queue: frameQueue)
            }
            let preferred = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                             kCVPixelFormatType_32BGRA]
            if let format = preferred.first(where: output.availableVideoPixelFormatTypes.contains) {
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
            }
            applyMirroring(mirrored)
        }
        // Connections may be rebuilt on commit.
        applyMirroring(mirrored)
        frames.accept(output.connection(with: .video))

        // On macOS the session overrides activeFormat unless the device stays locked through startRunning.
        let locked = (try? device.lockForConfiguration()) != nil
        if locked, let best = Self.bestFormat(for: device) { device.activeFormat = best }
        session.startRunning()
        if locked { device.unlockForConfiguration() }

        guard session.isRunning else { throw Self.error("The camera could not be started.") }
    }

    /// Covers both the preview layer's and the data output's connections.
    private func applyMirroring(_ on: Bool) {
        for connection in session.connections where connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = on
        }
    }

    private static func bestFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func maxRate(_ format: AVCaptureDevice.Format) -> Double {
            format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        }
        func pixels(_ format: AVCaptureDevice.Format) -> Int {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return Int(size.width) * Int(size.height)
        }
        func isLandscape(_ format: AVCaptureDevice.Format) -> Bool {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return Double(size.width) >= 1.2 * Double(size.height)
        }
        // 23.9 admits 23.976 fps formats.
        let usable = device.formats.filter { maxRate($0) >= 23.9 }
        // Center Stage cameras also offer square and portrait formats, which waste a Mac window.
        let landscape = usable.filter(isLandscape)
        return (landscape.isEmpty ? usable : landscape)
            .max { (pixels($0), maxRate($0)) < (pixels($1), maxRate($1)) }
    }

    static func error(_ message: String) -> NSError {
        NSError(domain: "Camera", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

// MARK: - Preview

/// Fills its bounds with the video. The host must report its shape through `camera.setViewAspect`.
struct CameraPreview: NSViewRepresentable {
    @ObservedObject var camera: CameraController

    func makeNSView(context: Context) -> CameraPreviewView {
        CameraPreviewView(previewLayer: camera.previewLayer)
    }

    func updateNSView(_ view: CameraPreviewView, context: Context) {
        view.show(videoAspect: camera.aspectRatio, zoom: camera.zoom, center: camera.zoomCenter)
    }
}

final class CameraPreviewView: NSView {
    private let previewLayer: AVCaptureVideoPreviewLayer
    private var videoAspect: CGFloat = 16.0 / 9.0
    private var zoom: CGFloat = 1
    private var center = CGPoint(x: 0.5, y: 0.5)

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(previewLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(videoAspect: CGFloat, zoom: CGFloat, center: CGPoint) {
        self.videoAspect = videoAspect
        self.zoom = zoom
        self.center = center
        positionPreview()
    }

    override func layout() {
        super.layout()
        positionPreview()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    private func positionPreview() {
        guard let layer, bounds.width > 0, bounds.height > 0 else { return }
        // Worked out from the real bounds, so live resizing never distorts the picture.
        let visible = CameraController.visibleSize(videoAspect: videoAspect,
                                                   viewAspect: bounds.width / bounds.height, zoom: zoom)
        let center = CameraController.clampedCenter(center, visible: visible)
        let full = CGSize(width: bounds.width / visible.width, height: bounds.height / visible.height)
        // Top-left of the visible part, in points of the enlarged video.
        let left = center.x * full.width - bounds.width / 2
        let top = center.y * full.height - bounds.height / 2
        // Layer y normally points up here, so measure from the bottom edge instead.
        let y = layer.contentsAreFlipped() ? -top : top + bounds.height - full.height

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = CGRect(x: -left, y: y, width: full.width, height: full.height)
        CATransaction.commit()
    }
}
