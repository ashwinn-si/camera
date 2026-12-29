import AVFoundation
import SwiftUI

struct MainView: View {
    @ObservedObject var model: BoothModel
    @ObservedObject var camera: CameraController
    @ObservedObject var library: PhotoLibrary
    @ObservedObject var settings: AppSettings

    @State private var flashOpacity = 0.0
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Group {
            if model.openPhoto != nil {
                PhotoViewer(library: library, photo: $model.openPhoto, isEditing: $model.isEditing,
                            hasUnsavedDrawing: $model.hasUnsavedDrawing)
            } else if model.screen == .allPhotos {
                AllPhotosView(library: library, open: { model.openPhoto = $0 }, close: { model.showCamera() })
            } else {
                cameraScreen
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.11))
        .onAppear { camera.start() }
        .onChange(of: undoManager, initial: true) { _, manager in library.undoManager = manager }
        .onDisappear { model.cancelCountdown(); Task { await model.finishRecording(); camera.stop() } }
        .onChange(of: model.isShowingCamera) { _, showing in if !showing { model.cancelCountdown() } }
        .onChange(of: model.shotCount) { _, _ in
            flashOpacity = settings.flash ? 1 : 0.35
            withAnimation(.easeOut(duration: settings.flash ? 0.35 : 0.15)) { flashOpacity = 0 }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { library.errorMessage != nil },
            set: { if !$0 { library.errorMessage = nil } }
        )) {
            Button("OK") { library.errorMessage = nil }
        } message: { Text(library.errorMessage ?? "") }
    }

    /// The picture fills the whole window; everything else floats on top of it.
    private var cameraScreen: some View {
        ZStack {
            stage.ignoresSafeArea()
            if let left = model.countdown {
                Text("\(left)")
                    .font(.system(size: 190, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                    .animation(.snappy, value: left)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 16)
                    .allowsHitTesting(false)
            }
            VStack(spacing: 14) {
                if case .on(let start) = model.recording {
                    HStack(spacing: 7) {
                        Circle().fill(.white).frame(width: 9, height: 9)
                        Text(start, style: .timer).monospacedDigit()
                        if !model.recordingHasSound { Image(systemName: "mic.slash.fill") }
                    }
                    .pill(tint: .red)
                    .help(model.recordingHasSound ? "Recording" : silentReason)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(model.recordingHasSound ? "Recording" : "Recording without sound")
                }
                Spacer()
                ControlBar(model: model, camera: camera, settings: settings)
                if !library.photos.isEmpty, model.recording == .off {
                    Filmstrip(library: library, selected: $model.openPhoto, showAll: { model.screen = .allPhotos })
                        .floatingPanel(in: RoundedRectangle(cornerRadius: 18))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(16)
            .animation(.snappy, value: library.photos.isEmpty)
            .animation(.snappy, value: model.recording)
            Color.white.opacity(flashOpacity).ignoresSafeArea().allowsHitTesting(false)
        }
    }

    private var silentReason: String {
        settings.recordSound
            ? "Recording without sound. Check that a microphone is connected and allowed in System Settings › Privacy & Security › Microphone."
            : "Recording without sound. Turn sound on in Settings."
    }

    @ViewBuilder private var stage: some View {
        ZStack {
            Color.black
            switch camera.status {
            case .running:
                LivePreview(camera: camera)
            case .idle, .requestingAccess:
                ProgressView("Starting camera…")
            case .denied:
                notice("Camera access is off", "Allow Camera in System Settings › Privacy & Security › Camera, then reopen the app.") {
                    Button("Open System Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
                    }
                }
            case .noCamera:
                notice("No camera found", "Connect a camera and it will appear here.") { EmptyView() }
            case .failed(let reason):
                notice("The camera stopped", reason) { Button("Try Again") { camera.start() } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private func notice<A: View>(_ title: String, _ text: String, @ViewBuilder action: () -> A) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "video.slash").font(.system(size: 40)).foregroundStyle(.secondary)
            Text(title).font(.title2.bold())
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
            action().focusable(false)
        }
        .padding(40)
    }
}

/// Live camera image: pinch to zoom, drag to move around while zoomed, double-click to reset.
private struct LivePreview: View {
    @ObservedObject var camera: CameraController
    @State private var pinchStart: CGFloat?
    @State private var lastDrag: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            CameraPreview(camera: camera)
                .onChange(of: geo.size, initial: true) { _, size in
                    if size.width > 0, size.height > 0 { camera.setViewAspect(size.width / size.height) }
                }
                .overlay {
                    // Transparent SwiftUI surface, so gestures don't depend on the AppKit view.
                    Color.clear.contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                let step = CGSize(width: value.translation.width - lastDrag.width,
                                                  height: value.translation.height - lastDrag.height)
                                lastDrag = value.translation
                                // The image follows the pointer, so the visible region moves the other way.
                                camera.pan(byNormalized: CGSize(
                                    width: -step.width / geo.size.width * camera.visibleSize.width,
                                    height: -step.height / geo.size.height * camera.visibleSize.height))
                            }
                            .onEnded { _ in lastDrag = .zero })
                        .simultaneousGesture(MagnifyGesture()
                            .onChanged { value in
                                let start = pinchStart ?? camera.zoom
                                pinchStart = start
                                camera.setZoom(start * value.magnification)
                            }
                            .onEnded { _ in pinchStart = nil })
                        .onTapGesture(count: 2) { camera.resetZoom() }
                }
        }
    }
}

private struct ControlBar: View {
    @ObservedObject var model: BoothModel
    @ObservedObject var camera: CameraController
    @ObservedObject var settings: AppSettings

    var body: some View {
        ZStack {
            HStack(spacing: 10) {
                Group {
                    modeSwitch
                    timerMenu
                    if camera.devices.count > 1 { cameraMenu }
                }
                .disabled(model.recording != .off || model.countdown != nil)
                Spacer()
                zoomControl
                SettingsLink { Image(systemName: "gearshape.fill").pill(width: 38) }
                    .buttonStyle(.plain)
                    .help("Settings: save folder, timer and more")
                    .accessibilityLabel("Settings")
            }
            shutterButton
        }
        .focusable(false)
    }

    private var shutterButton: some View {
        Button { model.shutter() } label: {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 4).frame(width: 72, height: 72)
                RoundedRectangle(cornerRadius: isRecording ? 8 : 29)
                    .fill(Color(red: 1, green: 0.23, blue: 0.19))
                    .frame(width: isRecording ? 30 : 58, height: isRecording ? 30 : 58)
                if !isRecording { Image(systemName: shutterSymbol).font(.title2.bold()).foregroundStyle(.white) }
            }
            .shadow(color: .black.opacity(0.35), radius: 6)
            .contentShape(Circle())
        }
        .buttonStyle(ShutterStyle())
        .disabled(camera.status != .running || model.recording == .starting || model.recording == .saving)
        .help("\(shutterName) (Space)")
        .accessibilityLabel(shutterName)
    }

    private var isRecording: Bool { model.recording != .off }

    private var shutterSymbol: String {
        if model.countdown != nil { return "xmark" }
        return model.mode == .photo ? "camera.fill" : "video.fill"
    }

    private var shutterName: String {
        if isRecording { return "Stop recording" }
        if model.countdown != nil { return "Cancel timer" }
        return model.mode == .photo ? "Take photo" : "Record video"
    }

    private var modeSwitch: some View {
        HStack(spacing: 2) {
            modeButton(.photo, "camera.fill", "Photo (⌘1)")
            modeButton(.video, "video.fill", "Video (⌘2)")
        }
        .foregroundStyle(.white)
        .padding(3)
        .floatingPanel(in: Capsule())
    }

    private func modeButton(_ mode: BoothModel.Mode, _ symbol: String, _ name: String) -> some View {
        Button { model.mode = mode } label: {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 40, height: 32)
                .background(.white.opacity(model.mode == mode ? 0.3 : 0), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .iconButton(name)
        .accessibilityAddTraits(model.mode == mode ? .isSelected : [])
    }

    private var timerMenu: some View {
        Menu {
            Picker("Timer", selection: $settings.timerSeconds) {
                ForEach(timerChoices, id: \.self) { Text($0 == 0 ? "No timer" : "\($0) s").tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "timer")
                Text(settings.timerSeconds == 0 ? "Instant" : "\(settings.timerSeconds) s").monospacedDigit()
            }
            .pill()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.countdown != nil)
        .help("Timer. Set any custom length in Settings.")
        .accessibilityLabel("Timer")
    }

    private var timerChoices: [Int] {
        Set(AppSettings.timerPresets + [settings.timerSeconds]).sorted()
    }

    private var cameraMenu: some View {
        Menu {
            ForEach(camera.devices, id: \.uniqueID) { device in
                Button { camera.select(deviceID: device.uniqueID) } label: {
                    if device.uniqueID == camera.selectedDeviceID {
                        Label(device.localizedName, systemImage: "checkmark")
                    } else {
                        Text(device.localizedName)
                    }
                }
            }
        } label: { Image(systemName: "web.camera").pill(width: 38) }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose camera")
        .accessibilityLabel("Choose camera")
    }

    private var zoomControl: some View {
        HStack(spacing: 8) {
            Image(systemName: "minus.magnifyingglass")
            Slider(value: Binding(get: { camera.zoom }, set: { camera.setZoom($0) }), in: 1...CameraController.maxZoom)
                .controlSize(.small)
                .tint(.white)
                .frame(width: 100)
                .accessibilityLabel("Zoom")
            Button { camera.resetZoom() } label: {
                Text(String(format: "%.1f×", camera.zoom)).monospacedDigit().frame(width: 34)
            }
            .buttonStyle(.plain)
            .help("Reset zoom")
        }
        .pill()
    }
}

private struct ShutterStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}
