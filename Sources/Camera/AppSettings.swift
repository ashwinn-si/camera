import Foundation

/// User preferences, persisted in UserDefaults.
@MainActor
final class AppSettings: ObservableObject {
    /// Built-in timer choices in seconds. 0 means "take the photo instantly".
    static let timerPresets = [0, 1, 2, 3, 5, 10, 15, 30]
    static let timerRange = 0...120

    /// ~/Pictures is not part of iCloud's "Desktop & Documents" sync, so photos stay on this Mac.
    nonisolated static let defaultSaveFolder = FileManager.default
        .urls(for: .picturesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Camera", isDirectory: true)

    private let defaults: UserDefaults

    @Published var saveFolder: URL { didSet { defaults.set(saveFolder.path, forKey: "saveFolder") } }
    @Published var timerSeconds: Int { didSet { defaults.set(timerSeconds, forKey: "timerSeconds") } }
    @Published var mirror: Bool { didSet { defaults.set(mirror, forKey: "mirror") } }
    @Published var flash: Bool { didSet { defaults.set(flash, forKey: "flash") } }
    @Published var shutterSound: Bool { didSet { defaults.set(shutterSound, forKey: "shutterSound") } }
    @Published var autoCopy: Bool { didSet { defaults.set(autoCopy, forKey: "autoCopy") } }

    @Published var recordSound: Bool { didSet { defaults.set(recordSound, forKey: "recordSound") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: ["mirror": true, "flash": false, "shutterSound": true, "recordSound": true])
        saveFolder = defaults.string(forKey: "saveFolder")
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultSaveFolder
        timerSeconds = min(max(defaults.integer(forKey: "timerSeconds"), 0), 120)
        mirror = defaults.bool(forKey: "mirror")
        flash = defaults.bool(forKey: "flash")
        shutterSound = defaults.bool(forKey: "shutterSound")
        recordSound = defaults.bool(forKey: "recordSound")
        autoCopy = defaults.bool(forKey: "autoCopy")
    }
}
