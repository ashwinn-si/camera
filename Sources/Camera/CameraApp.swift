import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = BoothModel.current else { return .terminateNow }
        if model.hasUnsavedDrawing {
            let alert = NSAlert()
            alert.messageText = "Quit without saving your drawing?"
            alert.informativeText = "The original photo is safe, but your drawing will be lost."
            alert.addButton(withTitle: "Keep Editing")
            alert.addButton(withTitle: "Quit Without Saving").hasDestructiveAction = true
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        guard model.isSaving else { return .terminateNow }
        Task { @MainActor in
            await model.finishSaving()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct CameraApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = BoothModel()

    var body: some Scene {
        Window("Camera", id: "main") {
            MainView(model: model, camera: model.camera, library: model.library, settings: model.settings)
                .frame(minWidth: 720, minHeight: 560)
                .preferredColorScheme(.dark)
                .keepsWindowOpen(model.hasUnsavedDrawing)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1000, height: 755) // the built-in camera's shape, so nothing is cropped
        .commands {
            CommandMenu("Capture") {
                // Space is handled by BoothModel's key monitor, so it works regardless of focus.
                Button(captureTitle) { model.shutter() }
                    .disabled(!model.isShowingCamera)
                Button("Take Now, Skip Timer") { model.captureNow() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.isShowingCamera || model.recording != .off)
                Divider()
                Group {
                    Button("Photo Mode") { model.mode = .photo }
                        .keyboardShortcut("1")
                    Button("Video Mode") { model.mode = .video }
                        .keyboardShortcut("2")
                }
                .disabled(!model.isShowingCamera || model.recording != .off || model.countdown != nil)
                Divider()
                Group {
                    Button("Zoom In") { model.camera.setZoom(model.camera.zoom * 1.25) }
                        .keyboardShortcut("+")
                    Button("Zoom Out") { model.camera.setZoom(model.camera.zoom / 1.25) }
                        .keyboardShortcut("-")
                    Button("Actual Size") { model.camera.resetZoom() }
                        .keyboardShortcut("0")
                }
                .disabled(!model.isShowingCamera) // A photo has its own zoom controls.
                Divider()
                Button("All Photos") { model.screen = .allPhotos }
                    .keyboardShortcut("l")
                    .disabled(!model.isShowingCamera || model.recording != .off)
                Button("Show Photos Folder") { model.library.revealInFinder([]) }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }

        Settings { SettingsView(settings: model.settings) }
    }

    private var captureTitle: String {
        if model.recording != .off { return "Stop Recording (Space)" }
        if model.countdown != nil { return "Cancel Timer (Space)" }
        return model.mode == .photo ? "Take Photo (Space)" : "Record Video (Space)"
    }
}

private extension View {
    /// Turns off the close button and ⌘W, where the system allows it, so closing can't discard work.
    @ViewBuilder func keepsWindowOpen(_ keep: Bool) -> some View {
        if #available(macOS 15, *) {
            windowDismissBehavior(keep ? .disabled : .automatic)
        } else {
            self
        }
    }
}
