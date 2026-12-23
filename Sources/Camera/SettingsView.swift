import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject private var settings: AppSettings
    @State private var path: String
    @State private var pathError: String?
    @State private var cloudSynced = false

    init(settings: AppSettings) {
        self.settings = settings
        _path = State(initialValue: Self.display(settings.saveFolder))
    }

    var body: some View {
        Form {
            folderSection
            timerSection
            Section("Camera") {
                Toggle("Mirror photos", isOn: $settings.mirror)
                Toggle("Flash the screen", isOn: $settings.flash)
                Toggle("Play shutter sound", isOn: $settings.shutterSound)
                Toggle("Record sound with videos", isOn: $settings.recordSound)
                Toggle("Copy each new photo automatically", isOn: $settings.autoCopy)
            }
            Section {
                Label("Press Space to take a photo, or to start and stop a video.", systemImage: "keyboard")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { cloudSynced = SaveFolder.isCloudSynced(settings.saveFolder) }
        .onChange(of: settings.saveFolder) { _, folder in
            path = Self.display(folder)
            pathError = nil
            cloudSynced = SaveFolder.isCloudSynced(folder)
        }
    }

    // MARK: Save folder

    private var hasUnsavedPath: Bool { path != Self.display(settings.saveFolder) }

    private var folderSection: some View {
        Section("Save photos to") {
            HStack {
                TextField("Save folder", text: $path, prompt: Text("~/Pictures/Camera"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .onSubmit(savePath)
                    .onChange(of: path) { pathError = nil }
                    .accessibilityLabel("Save folder path")
                Button("Save", action: savePath)
                    .disabled(!hasUnsavedPath)
                    .help("Use this folder")
            }
            if let pathError {
                Label(pathError, systemImage: "exclamationmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if hasUnsavedPath {
                Text("Press Return or click Save to use this folder.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if cloudSynced {
                Label("This folder looks cloud synced, so photos may be uploaded. To keep them only on this Mac, use a folder in ~/Pictures.",
                      systemImage: "exclamationmark.icloud.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Choose…", action: chooseFolder)
                Button("Show in Finder", action: showFolder)
                Spacer()
                Button("Reset to Default") { use(AppSettings.defaultSaveFolder) }
                    .disabled(settings.saveFolder.path == AppSettings.defaultSaveFolder.path && !hasUnsavedPath)
            }
        }
    }

    private func savePath() {
        do {
            use(try SaveFolder.parse(path))
        } catch {
            pathError = error.localizedDescription
        }
    }

    /// Switches folders only once the new one is proven usable; otherwise the old one stays.
    private func use(_ folder: URL) {
        do {
            try SaveFolder.prepare(folder)
            settings.saveFolder = folder
            path = Self.display(folder)
            pathError = nil
        } catch {
            pathError = error.localizedDescription
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.saveFolder
        panel.message = "Choose where Camera saves your photos."
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK, let url = panel.url { use(url) }
    }

    private func showFolder() {
        do {
            try FileManager.default.createDirectory(at: settings.saveFolder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(settings.saveFolder)
        } catch {
            pathError = "Couldn’t open the folder. \(error.localizedDescription)"
        }
    }

    private static func display(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }

    // MARK: Timer

    private var timer: Binding<Int> {
        Binding {
            settings.timerSeconds
        } set: { value in
            let range = AppSettings.timerRange
            settings.timerSeconds = min(max(value, range.lowerBound), range.upperBound)
        }
    }

    private var timerSection: some View {
        Section("Timer") {
            Picker("Countdown", selection: timer) {
                ForEach(AppSettings.timerPresets, id: \.self) { Text(Self.timerName($0)).tag($0) }
                if !AppSettings.timerPresets.contains(settings.timerSeconds) {
                    Divider()
                    Text("Custom: \(Self.timerName(settings.timerSeconds))").tag(settings.timerSeconds)
                }
            }
            LabeledContent("Custom seconds") {
                HStack(spacing: 6) {
                    TextField("Custom seconds", value: timer, format: .number)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                    Stepper("Custom seconds", value: timer, in: AppSettings.timerRange).labelsHidden()
                }
            }
            .help("From \(AppSettings.timerRange.lowerBound) to \(AppSettings.timerRange.upperBound) seconds")
        }
    }

    private static func timerName(_ seconds: Int) -> String {
        switch seconds {
        case 0: "Off (instant)"
        case 1: "1 second"
        default: "\(seconds) seconds"
        }
    }
}

/// Checks on a folder the user typed or picked.
private enum SaveFolder {
    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    static func parse(_ text: String) throws -> URL {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Finder's "Copy as Pathname" and terminals may add quotes.
        for quote in ["'", "\""] where path.count > 1 && path.hasPrefix(quote) && path.hasSuffix(quote) {
            path = String(path.dropFirst().dropLast())
        }
        if path.hasPrefix("file://"), let url = URL(string: path) { path = url.path }
        guard !path.isEmpty else { throw Problem("Enter a folder path.") }
        path = (path as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { throw Problem("Enter a full path that starts with / or ~.") }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    static func prepare(_ folder: URL) throws {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        if files.fileExists(atPath: folder.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw Problem("That path is a file, not a folder.") }
        } else {
            do {
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                throw Problem("Couldn’t create that folder. \(error.localizedDescription)")
            }
        }
        // Really writing is the only check that also covers macOS privacy permissions.
        let probe = folder.appendingPathComponent(".Camera-\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try Data().write(to: probe)
            try? files.removeItem(at: probe)
        } catch {
            throw Problem("Camera can’t save to that folder. \(error.localizedDescription)")
        }
    }

    static func isCloudSynced(_ folder: URL) -> Bool {
        let files = FileManager.default
        let library = files.homeDirectoryForCurrentUser.appendingPathComponent("Library").path
        let roots = ["\(library)/Mobile Documents", "\(library)/CloudStorage"]
        let resolved = folder.resolvingSymlinksInPath()
        if roots.contains(where: { resolved.path == $0 || resolved.path.hasPrefix($0 + "/") }) { return true }
        // A folder that doesn't exist yet inherits its parent's syncing.
        var existing = resolved
        while !files.fileExists(atPath: existing.path), existing.path != "/" { existing.deleteLastPathComponent() }
        return files.isUbiquitousItem(at: existing)
    }
}
