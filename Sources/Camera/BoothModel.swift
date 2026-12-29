import AppKit
import Combine

/// Ties the camera, timer and photo library together.
@MainActor
final class BoothModel: ObservableObject {
    enum Screen: Equatable { case camera, allPhotos }
    enum Mode { case photo, video }
    enum Recording: Equatable { case off, starting, on(since: Date), saving }

    /// For the app delegate, which must finish a recording before quitting.
    private(set) static weak var current: BoothModel?

    let settings: AppSettings
    let camera: CameraController
    let library: PhotoLibrary

    @Published var screen: Screen = .camera
    @Published var openPhoto: Photo?
    @Published var isEditing = false
    @Published var mode = Mode.photo
    @Published private(set) var recording = Recording.off
    /// False while a video is being recorded without sound, whether by choice or for want of a microphone.
    @Published private(set) var recordingHasSound = true
    /// True while the markup editor holds a drawing that isn't saved.
    @Published var hasUnsavedDrawing = false
    /// Seconds left while a timer is running.
    @Published private(set) var countdown: Int?
    /// Changes with every photo taken; drives the flash effect.
    @Published private(set) var shotCount = 0

    private var countdownTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var recordingTask: Task<Void, Never>?
    /// Photos still being encoded or written, by shot number.
    private var photoTasks: [Int: Task<Void, Never>] = [:]
    private var awakeActivity: NSObjectProtocol?
    private var subscriptions: Set<AnyCancellable> = []
    private let shutterSounds: [NSSound]
    private var nextSound = 0

    init() {
        let settings = AppSettings()
        self.settings = settings
        camera = CameraController()
        library = PhotoLibrary(settings: settings)

        // Several copies, so rapid shots each get a click.
        let url = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Shutter.aif")
        shutterSounds = (0..<4).compactMap { _ in NSSound(contentsOf: url, byReference: false) }

        Self.current = self

        // A camera that goes away ends the video, keeping what was recorded.
        camera.$status
            .filter { $0 != .running }
            .sink { [weak self] _ in self?.stopRecording() }
            .store(in: &subscriptions)
        camera.onRecordingFailure = { [weak self] in self?.stopRecording() }
        settings.$mirror
            .sink { [camera] in camera.setMirrored($0) }
            .store(in: &subscriptions)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated { self.handleKey(event) } ? nil : event
        }
    }

    var isShowingCamera: Bool { screen == .camera && openPhoto == nil }

    /// Space bar / shutter button: instant, or starts the timer if one is set. Pressing again cancels a running timer.
    func shutter() {
        if isEditing { return }
        if countdown != nil { return cancelCountdown() }
        if recording != .off { return stopRecording() }
        guard isShowingCamera else { return showCamera() }
        guard camera.status == .running else { return }
        if settings.timerSeconds == 0 { captureNow() } else { startCountdown(settings.timerSeconds) }
    }

    func captureNow() {
        cancelCountdown()
        guard isShowingCamera, camera.status == .running, recording == .off else { return }
        if mode == .video { return startRecording() }
        let date = Date()
        // No click or flash unless there really is a picture.
        guard let encoding = camera.captureJPEG() else {
            library.errorMessage = "Couldn’t take the photo. The camera isn’t ready yet; try again in a moment."
            return
        }
        shotCount += 1
        let shot = shotCount
        photoTasks[shot] = Task {
            defer { photoTasks[shot] = nil }
            guard let jpeg = await encoding.value else {
                library.errorMessage = "Couldn’t save the photo. The picture could not be processed."
                return
            }
            if let photo = await library.save(jpeg, date: date), settings.autoCopy {
                _ = library.copy([photo])
            }
        }
        if settings.shutterSound, !shutterSounds.isEmpty {
            let sound = shutterSounds[nextSound % shutterSounds.count]
            nextSound += 1
            sound.stop()
            sound.play()
        }
    }

    // MARK: Video

    private func startRecording() {
        recording = .starting
        // Nobody touches the Mac during a long recording, which would otherwise let it sleep.
        awakeActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Recording a video")
        recordingTask = Task {
            do {
                recordingHasSound = try await camera.startRecording(audio: settings.recordSound)
                recording = .on(since: Date())
                // The camera may have gone away while starting.
                if camera.status != .running { stopRecording() }
            } catch {
                recordingEnded()
                library.errorMessage = "Couldn’t start recording. \(error.localizedDescription)"
            }
        }
    }

    func stopRecording() {
        guard case .on(let start) = recording else { return }
        recording = .saving
        recordingTask = Task {
            do {
                if let movie = try await camera.stopRecording() {
                    await library.save(video: movie, date: start)
                }
            } catch {
                library.errorMessage = "Couldn’t save the video. \(error.localizedDescription)"
            }
            recordingEnded()
        }
    }

    private func recordingEnded() {
        recording = .off
        if let awakeActivity { ProcessInfo.processInfo.endActivity(awakeActivity) }
        awakeActivity = nil
    }

    /// Work that would be lost if the app quit now.
    var isSaving: Bool { recording != .off || !photoTasks.isEmpty }

    /// Returns once every photo and video is on disk.
    func finishSaving() async {
        await finishRecording()
        for task in photoTasks.values { await task.value }
    }

    /// Ends and saves any recording; returns once the file is in place.
    func finishRecording() async {
        if recording == .starting { await recordingTask?.value }
        stopRecording()
        await recordingTask?.value
    }

    func showCamera() {
        openPhoto = nil
        screen = .camera
    }

    func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdown = nil
    }

    private func startCountdown(_ seconds: Int) {
        countdown = seconds
        countdownTask = Task { [weak self] in
            for left in stride(from: seconds, to: 0, by: -1) {
                self?.countdown = left
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            self?.captureNow()
        }
    }

    /// Returns true if the key was used.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let window = event.window, !(window is NSPanel),
              window.identifier?.rawValue.contains("Settings") != true,
              event.window?.attachedSheet == nil,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              !(event.window?.firstResponder is NSText) else { return false }
        switch event.keyCode {
        case 49: // space; ignore auto-repeat so holding it doesn't fill the disk
            if openPhoto?.isVideo == true { return false } // play or pause
            if !event.isARepeat { shutter() }
            return true
        case 53 where countdown != nil: // escape
            cancelCountdown()
            return true
        default:
            return false
        }
    }
}
