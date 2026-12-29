import AVFoundation
import XCTest
@testable import Camera

@MainActor
final class PhotoLibraryTests: XCTestCase {
    private var root: URL!
    private var suite: String!
    private var shown: [URL] = []

    private var folder: URL { root.appendingPathComponent("Photos", isDirectory: true) }
    private var fallback: URL { root.appendingPathComponent("Fallback", isDirectory: true) }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CameraTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "CameraTests-\(UUID().uuidString)"
        shown = []
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeLibrary(folder: URL, fallback: URL? = nil) -> PhotoLibrary {
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.saveFolder = folder
        return PhotoLibrary(settings: settings, fallbackFolder: fallback ?? self.fallback,
                            showInFinder: { [weak self] in self?.shown = $0 })
    }

    /// A path that can never be a folder, because a file is in the way.
    private func unusableFolder() throws -> URL {
        let file = root.appendingPathComponent("file")
        try Data().write(to: file)
        return file.appendingPathComponent("Photos", isDirectory: true)
    }

    private func recording() throws -> URL {
        let url = root.appendingPathComponent("recording.mov")
        try Data("movie".utf8).write(to: url)
        return url
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(condition(), what)
    }

    func testSavesWithoutReplacing() async throws {
        let library = makeLibrary(folder: folder)
        let date = Date()
        let first = await library.save(Data("a".utf8), date: date)
        let second = await library.save(Data("b".utf8), date: date)
        XCTAssertNotEqual(first?.url, second?.url)
        XCTAssertEqual(library.photos.count, 2)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(first).url), Data("a".utf8))
        XCTAssertNil(library.errorMessage)
    }

    func testPhotoFallsBackWhenFolderIsUnusable() async throws {
        let library = makeLibrary(folder: try unusableFolder())
        let photo = await library.save(Data("a".utf8), date: Date())
        XCTAssertEqual(photo?.url.deletingLastPathComponent().path, fallback.path)
        XCTAssertNotNil(library.errorMessage)
    }

    func testVideoFallsBackAndIsShown() async throws {
        let library = makeLibrary(folder: try unusableFolder())
        let video = try recording()
        let saved = await library.save(video: video, date: Date())
        let url = try XCTUnwrap(saved).url
        XCTAssertEqual(try Data(contentsOf: url), Data("movie".utf8))
        XCTAssertEqual(shown, [url])
    }

    func testVideoSurvivesWhenNothingIsWritable() async throws {
        let unusable = try unusableFolder()
        let library = makeLibrary(folder: unusable, fallback: unusable)
        let video = try recording()
        let saved = await library.save(video: video, date: Date())
        XCTAssertNil(saved)
        XCTAssertEqual(try Data(contentsOf: video), Data("movie".utf8))
        XCTAssertEqual(shown, [video])
        XCTAssertNotNil(library.errorMessage)
    }

    func testTrashUndoAndRedo() async throws {
        let library = makeLibrary(folder: folder)
        let undo = UndoManager()
        library.undoManager = undo
        let saved = await library.save(Data("a".utf8), date: Date())
        let photo = try XCTUnwrap(saved)

        library.trash([photo])
        try await wait("can undo") { undo.canUndo }
        XCTAssertFalse(FileManager.default.fileExists(atPath: photo.url.path))
        XCTAssertEqual(undo.undoActionName, "Move to Trash")

        undo.undo()
        try await wait("photo is back") { library.photos == [photo] }
        XCTAssertEqual(try Data(contentsOf: photo.url), Data("a".utf8))

        XCTAssertTrue(undo.canRedo)
        undo.redo()
        try await wait("trashed again") { !FileManager.default.fileExists(atPath: photo.url.path) && undo.canUndo }
        undo.undo() // Leaves nothing behind in the real Trash.
        try await wait("back again") { library.photos == [photo] }
    }
}

final class VideoRecorderTests: XCTestCase {
    func testRecordsFrames() async throws {
        let recorder = VideoRecorder()
        recorder.setFraming(.init(viewAspect: 16.0 / 9.0, zoom: 1, center: CGPoint(x: 0.5, y: 0.5), mirrored: false))
        let hasSound = try await recorder.start(imageSize: CGSize(width: 640, height: 360), videoClock: nil, audio: false)
        XCTAssertFalse(hasSound)
        for index in 0..<10 {
            recorder.append(try frame(at: CMTime(value: CMTimeValue(index), timescale: 30)), isMirrored: false)
            try await Task.sleep(for: .milliseconds(30))
        }
        let finished = try await recorder.stop()
        let url = try XCTUnwrap(finished)
        defer { try? FileManager.default.removeItem(at: url) }
        let duration = try await AVURLAsset(url: url).load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0.2)
    }

    private func frame(at time: CMTime) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let image = try XCTUnwrap(buffer)
        return try CMSampleBuffer(imageBuffer: image, formatDescription: CMVideoFormatDescription(imageBuffer: image),
                                  sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time,
                                                                   decodeTimeStamp: .invalid))
    }
}
