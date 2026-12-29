import AVFoundation
import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers

/// A photo or video file in the save folder. Identity is the file, not its timestamp.
struct Photo: Identifiable, Hashable, Sendable {
    let url: URL
    let date: Date
    var id: URL { url }
    var isVideo: Bool { url.pathExtension.lowercased() == "mov" }

    static func == (a: Photo, b: Photo) -> Bool { a.url == b.url }
    func hash(into hasher: inout Hasher) { hasher.combine(url) }
}

@MainActor
final class PhotoLibrary: ObservableObject {
    /// Newest first.
    @Published private(set) var photos: [Photo] = []
    @Published var errorMessage: String?

    /// The window's undo manager, so Edit > Undo brings back trashed photos.
    weak var undoManager: UndoManager?

    private let settings: AppSettings
    /// Used when the save folder can't be written, such as an unplugged drive.
    private let fallbackFolder: URL
    private let showInFinder: ([URL]) -> Void
    private var folder: URL
    private var reloadTask: Task<Void, Never>?
    private var reloadID = 0
    private var reportedUnreadable = false
    private var subscriptions: Set<AnyCancellable> = []

    init(settings: AppSettings, fallbackFolder: URL = AppSettings.defaultSaveFolder,
         showInFinder: @escaping ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }) {
        self.settings = settings
        self.fallbackFolder = fallbackFolder
        self.showInFinder = showInFinder
        folder = settings.saveFolder
        // @Published emits in willSet, so use the emitted value rather than settings.saveFolder.
        settings.$saveFolder
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] in self?.folderChanged(to: $0) }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &subscriptions)
        reload()
    }

    private func folderChanged(to newFolder: URL) {
        guard newFolder != folder else { return }
        folder = newFolder
        photos = []
        reportedUnreadable = false
        reload()
    }

    func reload() {
        reloadID += 1
        let id = reloadID
        let folder = self.folder
        reloadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try PhotoFiles.list(in: folder) }
            }.value
            guard let self, id == self.reloadID else { return }
            self.reloadTask = nil
            switch result {
            case .success(let found):
                self.reportedUnreadable = false
                if found != self.photos { self.photos = found }
            case .failure(let error):
                self.photos = []
                // Reloads happen on every activation; don't nag each time.
                if !self.reportedUnreadable {
                    self.reportedUnreadable = true
                    self.errorMessage = "Couldn’t read the photo folder “\(folder.path)”. \(error.localizedDescription)"
                }
            }
        }
    }

    @discardableResult
    func save(_ jpeg: Data, date: Date) async -> Photo? {
        await add { try PhotoFiles.write(jpeg, date: date, to: $0) }
    }

    /// Moves a finished recording into the save folder. If it can't be moved anywhere, the recording stays where it is.
    @discardableResult
    func save(video: URL, date: Date) async -> Photo? {
        let target = folder
        let photo = await add { try PhotoFiles.move(video: video, date: date, to: $0) }
        // The app may be quitting, when an alert would go unseen, so point at the file itself.
        if let photo {
            if photo.url.deletingLastPathComponent().path != target.path { showInFinder([photo.url]) }
        } else if FileManager.default.fileExists(atPath: video.path) {
            errorMessage = (errorMessage ?? "") + " The recording is still in a temporary folder, now shown in Finder. Move it somewhere safe."
            showInFinder([video])
        }
        return photo
    }

    private func add(_ write: @escaping @Sendable (URL) throws -> Photo) async -> Photo? {
        let target = folder
        let result = await Task.detached(priority: .userInitiated) { Result { try write(target) } }.value
        if case .failure(let error) = result, target.path != fallbackFolder.path {
            let fallback = fallbackFolder
            if let photo = await Task.detached(priority: .userInitiated, operation: { try? write(fallback) }).value {
                errorMessage = "Couldn’t save to “\(target.path)”, so it was saved to “\(fallback.path)” instead. \(error.localizedDescription)"
                return photo
            }
        }
        switch result {
        case .success(let photo):
            // The folder may have changed while writing: the file is safe, but not part of this list.
            if target == folder, !photos.contains(photo) {
                let index = photos.firstIndex { PhotoFiles.isNewer(photo, $0) } ?? photos.endIndex
                photos.insert(photo, at: index)
                // A listing already in flight may predate this file.
                if reloadTask != nil { reload() }
            }
            return photo
        case .failure(let error):
            errorMessage = "Couldn’t save to “\(target.path)”. \(error.localizedDescription)"
            return nil
        }
    }

    /// Writes one clipboard item per photo: a file URL plus image data that is converted only when pasted.
    @discardableResult
    func copy(_ photos: [Photo], to pasteboard: NSPasteboard = .general) -> Bool {
        guard !photos.isEmpty else { return false }
        var items: [NSPasteboardItem] = []
        for photo in photos {
            do {
                let item = NSPasteboardItem()
                item.setString(photo.url.absoluteString, forType: .fileURL)
                if photo.isVideo { items.append(item); continue } // Pastes as a file.
                let data = try Data(contentsOf: photo.url, options: .mappedIfSafe)
                item.setDataProvider(PhotoPasteboardProvider(jpeg: data), forTypes: PhotoPasteboardProvider.types)
                items.append(item)
            } catch {
                errorMessage = "Couldn’t copy “\(photo.url.lastPathComponent)”. \(error.localizedDescription)"
                return false
            }
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects(items) else {
            errorMessage = "Couldn’t put the photos on the clipboard."
            return false
        }
        return true
    }

    func trash(_ photos: [Photo]) {
        guard !photos.isEmpty else { return }
        let removed = Set(photos)
        self.photos.removeAll { removed.contains($0) }
        Task {
            let (trashed, failure) = await Task.detached(priority: .userInitiated) { () -> ([TrashedPhoto], String?) in
                var trashed: [TrashedPhoto] = []
                var failure: String?
                for photo in photos where FileManager.default.fileExists(atPath: photo.url.path) {
                    do {
                        var location: NSURL?
                        try FileManager.default.trashItem(at: photo.url, resultingItemURL: &location)
                        if let location { trashed.append(TrashedPhoto(photo: photo, location: location as URL)) }
                    } catch {
                        failure = "Couldn’t move “\(photo.url.lastPathComponent)” to the Trash. \(error.localizedDescription)"
                    }
                }
                return (trashed, failure)
            }.value
            if let failure { errorMessage = failure }
            if !trashed.isEmpty { registerUndo { $0.restore(trashed) } }
            reload()
        }
    }

    /// Puts trashed files back where they were; never replaces a file.
    private func restore(_ trashed: [TrashedPhoto]) {
        registerUndo { $0.trash(trashed.map(\.photo)) } // Becomes Redo.
        Task {
            let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                var failure: String?
                for item in trashed {
                    do {
                        try FileManager.default.moveItem(at: item.location, to: item.photo.url)
                    } catch {
                        failure = "Couldn’t put back “\(item.photo.url.lastPathComponent)”. \(error.localizedDescription)"
                    }
                }
                return failure
            }.value
            if let failure { errorMessage = failure }
            reload()
        }
    }

    private func registerUndo(_ action: @escaping @MainActor (PhotoLibrary) -> Void) {
        undoManager?.registerUndo(withTarget: self) { library in
            MainActor.assumeIsolated { action(library) }
        }
        undoManager?.setActionName("Move to Trash")
    }

    func revealInFinder(_ photos: [Photo]) {
        if !photos.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(photos.map(\.url))
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch {
            errorMessage = "Couldn’t open “\(folder.path)”. \(error.localizedDescription)"
        }
    }
}

private struct TrashedPhoto: Sendable {
    let photo: Photo
    let location: URL
}

/// File operations, free of actor state so they can run off the main thread.
private enum PhotoFiles {
    static let prefix = "Camera "

    static func isNewer(_ a: Photo, _ b: Photo) -> Bool {
        if a.date != b.date { return a.date > b.date }
        let nameA = a.url.deletingPathExtension().lastPathComponent
        let nameB = b.url.deletingPathExtension().lastPathComponent
        return nameA.compare(nameB, options: .numeric) == .orderedDescending
    }

    static func list(in folder: URL) throws -> [Photo] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch CocoaError.fileReadNoSuchFile {
            return [] // Created by the first save.
        }
        return names
            .filter { $0.hasPrefix(prefix) && ["jpg", "mov"].contains(($0 as NSString).pathExtension.lowercased()) }
            .map { photo(at: folder.appendingPathComponent($0, isDirectory: false)) }
            .sorted(by: isNewer)
    }

    static func photo(at url: URL) -> Photo {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return Photo(url: url, date: attributes?[.creationDate] as? Date ?? .distantPast)
    }

    static func write(_ data: Data, date: Date, to folder: URL) throws -> Photo {
        try place(date: date, in: folder, fileExtension: "jpg") { try data.write(to: $0) }
    }

    static func move(video: URL, date: Date, to folder: URL) throws -> Photo {
        let files = FileManager.default
        return try place(date: date, in: folder, fileExtension: "mov") {
            try files.moveItem(at: video, to: $0)
        } cleanUp: { temporary in
            // This may be the only copy of the recording, so put it back rather than delete it.
            if files.fileExists(atPath: video.path) {
                try? files.removeItem(at: temporary)
            } else {
                try? files.moveItem(at: temporary, to: video)
            }
        }
    }

    /// Writes completely under a hidden name, then renames exclusively: never partial, never overwriting.
    private static func place(date: Date, in folder: URL, fileExtension: String, write: (URL) throws -> Void,
                              cleanUp: (URL) -> Void = { try? FileManager.default.removeItem(at: $0) }) throws -> Photo {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".Camera-\(UUID().uuidString).tmp", isDirectory: false)
        defer { if files.fileExists(atPath: temporary.path) { cleanUp(temporary) } }
        try write(temporary)
        try? files.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: temporary.path)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss.SSS"
        let stem = prefix + formatter.string(from: date)

        for attempt in 1...10_000 {
            let name = attempt == 1 ? stem : "\(stem) \(attempt)"
            let url = folder.appendingPathComponent("\(name).\(fileExtension)", isDirectory: false)
            if renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 { return photo(at: url) }
            let code = errno
            if code == EEXIST { continue }
            guard code == ENOTSUP || code == EINVAL else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            // Some volumes (network, FAT) lack exclusive rename; moveItem also refuses to replace a file.
            do {
                try files.moveItem(at: temporary, to: url)
            } catch CocoaError.fileWriteFileExists {
                continue
            }
            return photo(at: url)
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

/// Converts a copied photo when another app asks for it, so copying hundreds of photos stays instant.
private final class PhotoPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    static let types: [NSPasteboard.PasteboardType] = [.png, .tiff]
    private let jpeg: Data

    init(jpeg: Data) { self.jpeg = jpeg }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = PhotoImages.decode(source, maxPixels: nil) else { return }
        let output = NSMutableData()
        let format = type == .png ? UTType.png : UTType.tiff
        guard let destination = CGImageDestinationCreateWithData(output, format.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) { item.setData(output as Data, forType: type) }
    }
}

/// Off-main image decoding with a small thumbnail cache.
enum PhotoImages {
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 200 * 1024 * 1024
        return cache
    }()

    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    static let thumbnailPixels = 480

    static func cachedThumbnail(_ url: URL) -> CGImage? { cache.object(forKey: url.path as NSString) }

    static func thumbnail(_ url: URL) async -> CGImage? {
        if let hit = cachedThumbnail(url) { return hit }
        let image = url.pathExtension.lowercased() == "mov"
            ? await videoFrame(url) : await load(url, maxPixels: thumbnailPixels)
        if let image { cache.setObject(image, forKey: url.path as NSString, cost: image.bytesPerRow * image.height) }
        return image
    }

    private static func videoFrame(_ url: URL) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: thumbnailPixels, height: thumbnailPixels)
        return try? await generator.image(at: .zero).image
    }

    static func full(_ url: URL) async -> CGImage? { await load(url, maxPixels: nil) }

    private static func load(_ url: URL, maxPixels: Int?) async -> CGImage? {
        let operation = BlockOperation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // The completion block also runs for operations cancelled before starting (fast scrolling).
                let box = ImageBox()
                operation.addExecutionBlock {
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return }
                    box.image = decode(source, maxPixels: maxPixels)
                }
                operation.completionBlock = { continuation.resume(returning: box.image) }
                queue.addOperation(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    /// Decodes upright (EXIF orientation applied), at full size when `maxPixels` is nil.
    static func decode(_ source: CGImageSource, maxPixels: Int?) -> CGImage? {
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let maxPixels {
            options[kCGImageSourceThumbnailMaxPixelSize] = maxPixels
        } else if let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int,
                  let height = info[kCGImagePropertyPixelHeight] as? Int {
            options[kCGImageSourceThumbnailMaxPixelSize] = max(width, height)
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private final class ImageBox: @unchecked Sendable { var image: CGImage? }
}
