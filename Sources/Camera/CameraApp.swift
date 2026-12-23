import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = BoothModel.current, model.recording != .off else { return .terminateNow }
        Task { @MainActor in
            await model.finishRecording()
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
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1000, height: 755) // the built-in camera's shape, so nothing is cropped
        .commands {
            CommandMenu("Capture") {
                // Space is handled by BoothModel's key monitor, so it works regardless of focus.
                Button("Take Photo or Video (Space)") { model.shutter() }
                Button("Take Now, Skip Timer") { model.captureNow() }
                    .keyboardShortcut(.return, modifiers: .command)
                Divider()
                Button("Photo Mode") { if model.recording == .off { model.mode = .photo } }
                    .keyboardShortcut("1")
                Button("Video Mode") { if model.recording == .off { model.mode = .video } }
                    .keyboardShortcut("2")
                Divider()
                Button("Zoom In") { model.camera.setZoom(model.camera.zoom * 1.25) }
                    .keyboardShortcut("+")
                Button("Zoom Out") { model.camera.setZoom(model.camera.zoom / 1.25) }
                    .keyboardShortcut("-")
                Button("Actual Size") { model.camera.resetZoom() }
                    .keyboardShortcut("0")
                Divider()
                Button("Show Photos Folder") { model.library.revealInFinder([]) }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }

        Settings { SettingsView(settings: model.settings) }
    }
}
