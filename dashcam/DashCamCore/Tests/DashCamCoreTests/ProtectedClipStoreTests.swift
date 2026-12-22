import XCTest
@testable import DashCamCore

final class ProtectedClipStoreTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private var loop: URL { root.appendingPathComponent("segments") }
    private var store: ProtectedClipStore { ProtectedClipStore(directory: root.appendingPathComponent("protected")) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("clipstore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: loop, withIntermediateDirectories: true)
        store.prepare()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    // MARK: - Protecting

    func testProtectMovesFilesOutOfTheLoopAndKeepsTheirContentAndOrder() throws {
        let files = try writeSegments(3)
        let location = ClipLocation(
            latitude: 52.5, longitude: 13.4, altitude: 34, horizontalAccuracy: 5, verticalAccuracy: 8, timestamp: referenceDate
        )
        let result = store.protect(files, metadata: metadata(.collision), location: location)

        XCTAssertTrue(result.unmoved.isEmpty)
        XCTAssertEqual(try names(in: loop), [])
        // A new store value reads everything back from disk, as after a relaunch.
        let clip = try XCTUnwrap(try clips().first)
        XCTAssertEqual(clip, result.clip)
        XCTAssertEqual(clip.trigger, .collision)
        XCTAssertEqual(clip.startDate, referenceDate)
        XCTAssertEqual(clip.location, location)
        XCTAssertEqual(clip.files.map(\.lastPathComponent), files.map(\.lastPathComponent))
        XCTAssertEqual(try clip.files.map { try String(contentsOf: $0, encoding: .utf8) }, ["0", "1", "2"])
    }

    func testAFileThatCannotBeMovedIsReportedAndTheOthersAreStillProtected() throws {
        let files = try writeSegments(2)
        let missing = loop.appendingPathComponent("seg_gone.mov")
        let result = store.protect([files[0], missing, files[1]], metadata: metadata(.collision))

        XCTAssertEqual(result.unmoved, [missing])
        XCTAssertEqual(result.clip?.files.count, 2)
    }

    func testNothingIsLeftBehindWhenNoFileCouldBeMoved() throws {
        let missing = loop.appendingPathComponent("seg_gone.mov")
        let result = store.protect([missing], metadata: metadata(.manual))

        XCTAssertNil(result.clip)
        XCTAssertEqual(result.unmoved, [missing])
        XCTAssertEqual(try names(in: store.directory), [])
        XCTAssertEqual(store.protect([], metadata: metadata(.manual)), .init(clip: nil, unmoved: []))
    }

    func testAnUnusableStoreLeavesTheFilesInTheLoop() throws {
        let blocked = root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let files = try writeSegments(2)
        let result = ProtectedClipStore(directory: blocked).protect(files, metadata: metadata(.collision))

        XCTAssertNil(result.clip)
        XCTAssertEqual(result.unmoved, files)
        XCTAssertEqual(try names(in: loop).count, 2)
    }

    func testThePostImpactSegmentJoinsTheSameClip() throws {
        let files = try writeSegments(3)
        let clip = try XCTUnwrap(store.protect(Array(files[0..<2]), metadata: metadata(.collision)).clip)
        let extended = try XCTUnwrap(store.add([files[2]], to: clip).clip)

        XCTAssertEqual(extended.id, clip.id)
        XCTAssertEqual(extended.files.map(\.lastPathComponent), files.map(\.lastPathComponent))
        XCTAssertEqual(try clips(), [extended])
    }

    func testAClipSurvivesAMissingOrBrokenManifest() throws {
        let files = try writeSegments(3)
        let clip = try XCTUnwrap(store.protect(files, metadata: metadata(.collision)).clip)
        let manifest = clip.directory.appendingPathComponent(ProtectedClipStore.manifestName)

        try Data("{".utf8).write(to: manifest)
        XCTAssertEqual(try clips().first?.trigger, .collision)
        try FileManager.default.removeItem(at: manifest)
        store.prepare()

        let loaded = try XCTUnwrap(try clips().first)
        XCTAssertEqual(loaded.id, clip.id)
        XCTAssertEqual(loaded.trigger, .collision)
        XCTAssertEqual(loaded.files.map(\.lastPathComponent), files.map(\.lastPathComponent))
    }

    // MARK: - Launch

    func testLeftoverSegmentsAreRecoveredInRecordingOrderIncludingOldMP4s() throws {
        // The clock went back an hour at a time zone border: by name the second file would come first.
        try write("a", to: loop.appendingPathComponent("seg_20260319_142355_AB12CD34.mp4"), modified: 0)
        try write("b", to: loop.appendingPathComponent("seg_20260319_132455_AB12CD35.mov"), modified: 60)
        try write("x", to: loop.appendingPathComponent("notes.txt"), modified: 90)

        let clip = try XCTUnwrap(try store.recoverSegments(from: loop).first?.clip)
        XCTAssertEqual(clip.trigger, .recovered)
        XCTAssertEqual(try clip.files.map { try String(contentsOf: $0, encoding: .utf8) }, ["a", "b"])
        XCTAssertEqual(try names(in: loop), ["notes.txt"])
        XCTAssertEqual(try clips(), [clip])
        XCTAssertTrue(try store.recoverSegments(from: loop).isEmpty, "nothing left to recover")
    }

    func testLaunchNeverDeletesFootage() throws {
        let clip = try XCTUnwrap(store.protect(try writeSegments(2), metadata: metadata(.collision)).clip)
        let loose = store.directory.appendingPathComponent("dashcam_collision_20260101_000000_AAAAAAAA.mp4")
        try write("merged", to: loose, modified: 0)
        let abandoned = store.directory.appendingPathComponent("dashcam_manual_20260101_000000_BBBBBBBB")
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)

        for _ in 0..<3 {
            store.prepare()
            try store.adoptLooseFiles()
            try store.recoverSegments(from: loop)
        }

        let clips = try clips()
        XCTAssertEqual(clips.count, 2)
        XCTAssertTrue(clips.contains(clip))
        let adopted = try XCTUnwrap(clips.first { $0.trigger == .recovered })
        XCTAssertEqual(try String(contentsOf: adopted.files[0], encoding: .utf8), "merged")
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path), "an empty clip directory is cleared")
    }

    // MARK: - Removing

    func testRemovingExportedFilesKeepsTheRestAndDropsAnEmptyClip() throws {
        let clip = try XCTUnwrap(store.protect(try writeSegments(3), metadata: metadata(.manual)).clip)

        try store.remove([clip.files[0], clip.files[2]], from: clip)
        let rest = try XCTUnwrap(try clips().first)
        XCTAssertEqual(rest.files, [clip.files[1]])

        try store.remove(rest.files, from: rest)
        XCTAssertTrue(try clips().isEmpty)
        XCTAssertEqual(try names(in: store.directory), [])
    }

    func testDiscardRemovesOnlyThatClip() throws {
        let files = try writeSegments(2)
        let first = try XCTUnwrap(store.protect([files[0]], metadata: metadata(.manual)).clip)
        let second = try XCTUnwrap(store.protect([files[1]], metadata: metadata(.collision)).clip)
        try store.discard(first)
        try store.discard(first)
        XCTAssertEqual(try clips(), [second])
    }

    // MARK: - Directories that cannot be read

    func testExportedFilesAreRemovedButNothingElseWhenTheClipCannotBeListed() throws {
        let clip = try XCTUnwrap(store.protect(try writeSegments(3), metadata: metadata(.manual)).clip)
        let failing = store(failingToList: { $0.lastPathComponent == clip.id })

        // Only one was exported. What else is in the directory cannot be told, so it has to stay.
        XCTAssertThrowsError(try failing.remove([clip.files[0]], from: clip))
        XCTAssertEqual(try clips().first?.files, Array(clip.files[1...]))

        // A directory that looked empty by mistake must survive, too.
        let blind = ProtectedClipStore(directory: store.directory, fileSystem: ClipFileSystem(
            contents: { _ in [] }, move: ClipFileSystem.live.move
        ))
        try blind.remove([clip.files[1]], from: clip)
        XCTAssertEqual(try clips().first?.files, [clip.files[2]])
    }

    func testAClipThatCannotBeListedIsReportedAndNotTouched() throws {
        let files = try writeSegments(2)
        let first = try XCTUnwrap(store.protect([files[0]], metadata: metadata(.manual)).clip)
        let second = try XCTUnwrap(store.protect([files[1]], metadata: metadata(.collision)).clip)
        let failing = store(failingToList: { $0.lastPathComponent == first.id })

        failing.prepare()
        XCTAssertEqual(try failing.list(), .init(clips: [second], unreadable: [first.id]))
        XCTAssertEqual(Set(try clips().map(\.id)), [first.id, second.id])
    }

    func testAnUnreadableStoreOrLoopIsAnErrorAndNotEmpty() throws {
        let files = try writeSegments(2)
        XCTAssertThrowsError(try store(failingToList: { _ in true }).list())
        let loopName = loop.lastPathComponent
        let failing = store(failingToList: { $0.lastPathComponent == loopName })
        XCTAssertThrowsError(try failing.recoverSegments(from: loop))
        XCTAssertEqual(try names(in: loop), files.map(\.lastPathComponent).sorted())
    }

    func testAClipThatCannotBeReadBackAfterMovingIsStillReportedWithItsFiles() throws {
        let files = try writeSegments(2)
        let result = store(failingToList: { _ in true }).protect(files, metadata: metadata(.collision))
        XCTAssertTrue(result.unmoved.isEmpty)
        XCTAssertEqual(try clips().first, result.clip)
    }

    // MARK: - Helpers

    private func clips() throws -> [ProtectedClip] { try store.list().clips }

    private func store(failingToList fails: @escaping @Sendable (URL) -> Bool) -> ProtectedClipStore {
        ProtectedClipStore(directory: store.directory, fileSystem: ClipFileSystem(
            contents: { url in
                if fails(url) { throw CocoaError(.fileReadUnknown) }
                return try ClipFileSystem.live.contents(url)
            },
            move: ClipFileSystem.live.move
        ))
    }

    private func metadata(_ trigger: ClipMetadata.Trigger) -> ClipMetadata {
        ClipMetadata(trigger: trigger, startDate: referenceDate, segmentCount: 1, duration: 60)
    }

    private func writeSegments(_ count: Int) throws -> [URL] {
        try makeSegments(count).enumerated().map { index, segment in
            let url = loop.appendingPathComponent(segment.filename)
            try write("\(index)", to: url, modified: TimeInterval(index) * 60)
            return url
        }
    }

    private func write(_ text: String, to url: URL, modified: TimeInterval) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: referenceDate.addingTimeInterval(modified)], ofItemAtPath: url.path
        )
    }

    private func names(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }
}
