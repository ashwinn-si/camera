import AppKit
import SwiftUI
import XCTest
@testable import Camera

/// Drives the All Photos grid with real key events in an off-screen window.
@MainActor
final class GalleryKeyboardTests: XCTestCase {
    func testArrowsMoveAndReturnOpens() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CameraTests-\(UUID().uuidString)", isDirectory: true)
        let suite = "CameraTests-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.saveFolder = root
        let library = PhotoLibrary(settings: settings, fallbackFolder: root, showInFinder: { _ in })
        for index in 0..<12 {
            _ = await library.save(Data("x".utf8), date: Date(timeIntervalSince1970: 1_000_000 + Double(index)))
        }

        var opened: Photo?
        NSApplication.shared.setActivationPolicy(.accessory)
        let window = KeyWindow(contentRect: NSRect(x: -5000, y: -5000, width: 720, height: 560),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AllPhotosView(library: library, open: { opened = $0 }, close: {}))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(500))

        // 720 points fit 4 columns: first photo, one right, one down = index 5.
        for key in [Key.right, .right, .down, .enter] {
            window.sendEvent(try key.event(in: window))
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(opened.flatMap { library.photos.firstIndex(of: $0) }, 5)
    }
}

/// Off-screen windows of a background process are never key, which SwiftUI focus needs.
private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

private enum Key {
    case right, down, enter

    @MainActor func event(in window: NSWindow) throws -> NSEvent {
        let (code, text): (UInt16, String) = switch self {
        case .right: (124, "\u{F703}")
        case .down: (125, "\u{F701}")
        case .enter: (36, "\r")
        }
        return try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: self == .enter ? [] : [.numericPad, .function],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
}
