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

    func testAFileThatIsGoneIsReportedAndTheOthersAreStillProtected() throws {
        let files = try writeSegments(2)
        let missing = loop.appendingPathComponent("seg_gone.mov")
        let result = store.protect([files[0], missing, files[1]], metadata: metadata(.collision))

        XCTAssertEqual(result.unmoved, [], "there is nothing to try again")
        XCTAssertEqual(result.clip.files.count, 2)
        XCTAssertEqual(result.clip.missingFiles, ["seg_gone.mov"])
        XCTAssertFalse(result.clip.isComplete)
        XCTAssertEqual(try clips(), [result.clip], "the next launch knows, too")
    }

    func testOnlyAClipThatNeverHadFootageLeavesNothingBehind() throws {
        let missing = loop.appendingPathComponent("seg_gone.mov")
        let result = store.protect([missing], metadata: metadata(.manual))

        XCTAssertEqual(result.clip.files, [])
        XCTAssertEqual(result.clip.missingFiles, ["seg_gone.mov"])
        store.prepare()
        XCTAssertEqual(try clips(), [result.clip], "footage was lost, and the next launch knows")
        try store.discard(result.clip)
        XCTAssertEqual(store.protect([], metadata: metadata(.manual)).clip.expectedFiles, [])
        XCTAssertEqual(try names(in: store.directory), [])
    }

    func testAnUnusableStoreLeavesTheFilesInTheLoop() throws {
        let blocked = root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let files = try writeSegments(2)
        let result = ProtectedClipStore(directory: blocked).protect(files, metadata: metadata(.collision))

        XCTAssertEqual(result.clip.files, [])
        XCTAssertFalse(result.isRecorded)
        XCTAssertEqual(result.unmoved, files)
        XCTAssertEqual(try names(in: loop).count, 2)
    }

    func testThePostImpactSegmentJoinsTheSameClip() throws {
        let files = try writeSegments(3)
        let clip = store.protect(Array(files[0..<2]), metadata: metadata(.collision)).clip
        let extended = store.add([files[2]], to: clip).clip

        XCTAssertEqual(extended.id, clip.id)
        XCTAssertEqual(extended.files.map(\.lastPathComponent), files.map(\.lastPathComponent))
        XCTAssertEqual(try clips(), [extended])
    }

    func testTheManifestIsWrittenBeforeAnythingIsMoved() throws {
        let files = try writeSegments(2)
        let directory = store.directory
        let failing = ProtectedClipStore(directory: directory, fileSystem: ClipFileSystem(
            write: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        ))
        let result = failing.protect(files, metadata: metadata(.collision))
        XCTAssertFalse(result.isRecorded)
        XCTAssertEqual(result.unmoved, files)
        XCTAssertEqual(result.clip.pendingFiles, files.map(\.lastPathComponent))
        XCTAssertEqual(try names(in: loop).count, 2)

        // Killed right after the first move: the manifest names what is still in the loop's directory.
        let interrupted = ProtectedClipStore(directory: directory, fileSystem: ClipFileSystem(
            move: { file, destination in
                guard file == files[0] else { throw CocoaError(.fileWriteUnknown) }
                try ClipFileSystem.live.move(file, destination)
                let clip = try XCTUnwrap(try ProtectedClipStore(directory: directory).list().clips.first)
                XCTAssertEqual(clip.files.map(\.lastPathComponent), [files[0].lastPathComponent])
                XCTAssertEqual(clip.pendingFiles, [files[1].lastPathComponent])
                XCTAssertFalse(clip.isComplete)
            }
        ))
        XCTAssertEqual(interrupted.protect(files, metadata: metadata(.collision)).unmoved, [files[1]])
    }

    func testFilesTheCallerDoesNotKnowComeFirstAndLeaveTheClipUnconfirmed() throws {
        let files = try writeSegments(3)
        let clip = store.protect(Array(files[0..<2]), metadata: metadata(.collision)).clip
        try FileManager.default.removeItem(at: clip.directory.appendingPathComponent(ProtectedClipStore.manifestName))
        let unknown = ProtectedClip(
            id: clip.id, directory: clip.directory, trigger: .collision, startDate: referenceDate, location: nil, files: []
        )
        let extended = store.add([files[2]], to: unknown).clip
        XCTAssertEqual(extended.files.map(\.lastPathComponent), files.map(\.lastPathComponent))
        XCTAssertFalse(extended.isComplete)
        XCTAssertEqual(try clips(), [extended])
    }

    func testAClipSurvivesAMissingOrBrokenManifest() throws {
        let files = try writeSegments(3)
        let clip = store.protect(files, metadata: metadata(.collision)).clip
        let manifest = clip.directory.appendingPathComponent(ProtectedClipStore.manifestName)

        try Data("{".utf8).write(to: manifest)
        XCTAssertEqual(try clips().first?.trigger, .collision)
        try FileManager.default.removeItem(at: manifest)
        store.prepare()

        let loaded = try XCTUnwrap(try clips().first)
        XCTAssertEqual(loaded.id, clip.id)
        XCTAssertEqual(loaded.trigger, .collision)
        XCTAssertEqual(loaded.files.map(\.lastPathComponent), files.map(\.lastPathComponent))
        XCTAssertFalse(loaded.isComplete, "nobody can tell")
        XCTAssertEqual(try store.list().unrecorded, [clip.id])
    }

    // MARK: - Launch

    func testLeftoverSegmentsAreRecoveredInRecordingOrderIncludingOldMP4s() throws {
        // The clock went back an hour at a time zone border: by name the second file would come first.
        try write("a", to: loop.appendingPathComponent("seg_20260319_142355_AB12CD34.mp4"), modified: 0)
        try write("b", to: loop.appendingPathComponent("seg_20260319_132455_AB12CD35.mov"), modified: 60)
        try write("x", to: loop.appendingPathComponent("notes.txt"), modified: 90)

        let found = try store.videoFiles(in: loop)
        let clip = store.protect(found, metadata: store.recoveredMetadata(of: found)).clip
        XCTAssertEqual(clip.trigger, .recovered)
        XCTAssertEqual(try clip.files.map { try String(contentsOf: $0, encoding: .utf8) }, ["a", "b"])
        XCTAssertEqual(try names(in: loop), ["notes.txt"])
        XCTAssertEqual(try clips(), [clip])
        XCTAssertFalse(store.inRecordingOrder(clip.files).isCertain, "that is only a guess")
    }

    func testLaunchNeverDeletesFootage() throws {
        let clip = try store.protect(writeSegments(2), metadata: metadata(.collision)).clip
        let loose = store.directory.appendingPathComponent("dashcam_collision_20260101_000000_AAAAAAAA.mp4")
        try write("merged", to: loose, modified: 0)
        let abandoned = store.directory.appendingPathComponent("dashcam_manual_20260101_000000_BBBBBBBB")
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)

        for _ in 0..<3 {
            store.prepare()
            try store.adoptLooseFiles()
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
        let clip = try store.protect(writeSegments(3), metadata: metadata(.manual)).clip

        try store.remove([clip.files[0], clip.files[2]], from: clip)
        let rest = try XCTUnwrap(try clips().first)
        XCTAssertEqual(rest.files, [clip.files[1]])

        try store.remove(rest.files, from: rest)
        XCTAssertTrue(try clips().isEmpty)
        XCTAssertEqual(try names(in: store.directory), [])
    }

    func testMissingSegmentsAreForgottenOnlyIfTheUserKnewOfThem() throws {
        for accepted in [[], ["seg_gone.mov"], ["seg_other.mov"]] {
            let missing = loop.appendingPathComponent("seg_gone.mov")
            let clip = store.protect(try writeSegments(1) + [missing], metadata: metadata(.manual)).clip
            try store.remove(clip.files, from: clip, accepting: accepted)
            store.prepare()
            XCTAssertEqual(try clips().map(\.missingFiles), accepted == ["seg_gone.mov"] ? [] : [["seg_gone.mov"]])
            for clip in try clips() { try store.discard(clip) }
            XCTAssertEqual(try names(in: store.directory), [])
        }
    }

    func testAnInterruptedRemovalIsFinishedAtTheNextLaunch() throws {
        let clip = store.protect(try writeSegments(2), metadata: metadata(.manual)).clip
        let kept = clip.files.map { root.appendingPathComponent($0.lastPathComponent) }
        for (file, copy) in zip(clip.files, kept) { try FileManager.default.copyItem(at: file, to: copy) }
        let failing = store(failingToList: { $0.lastPathComponent == clip.id })
        XCTAssertThrowsError(try failing.remove(clip.files, from: clip))
        for (file, copy) in zip(clip.files, kept) { try FileManager.default.copyItem(at: copy, to: file) }

        XCTAssertEqual(try clips(), [], "they are in Photos already")
        store.prepare()
        XCTAssertEqual(try names(in: store.directory), [])
    }

    func testDiscardRemovesOnlyThatClip() throws {
        let files = try writeSegments(2)
        let first = store.protect([files[0]], metadata: metadata(.manual)).clip
        let second = store.protect([files[1]], metadata: metadata(.collision)).clip
        try store.discard(first)
        try store.discard(first)
        XCTAssertEqual(try clips(), [second])
    }

    // MARK: - Directories that cannot be read

    func testWhatCannotBeToldToBeADirectoryIsReported() throws {
        let clip = try store.protect(writeSegments(1), metadata: metadata(.manual)).clip
        let id = clip.id
        let failing = ProtectedClipStore(directory: store.directory, fileSystem: ClipFileSystem(isDirectory: { url in
            if url.lastPathComponent == id { throw CocoaError(.fileReadUnknown) }
            return try ClipFileSystem.live.isDirectory(url)
        }))
        failing.prepare()
        XCTAssertEqual(try failing.list(), .init(clips: [], unreadable: [id], unrecorded: []))
        XCTAssertEqual(try clips(), [clip])
    }

    func testExportedFilesAreRemovedButNothingElseWhenTheClipCannotBeListed() throws {
        let clip = try store.protect(writeSegments(3), metadata: metadata(.manual)).clip
        let failing = store(failingToList: { $0.lastPathComponent == clip.id })

        // Only one was exported. What else is in the directory cannot be told, so it has to stay.
        XCTAssertThrowsError(try failing.remove([clip.files[0]], from: clip))
        XCTAssertEqual(try clips().first?.files, Array(clip.files[1...]))

        // A directory that looked empty by mistake must survive, too.
        let blind = ProtectedClipStore(directory: store.directory, fileSystem: ClipFileSystem(
            contents: { _ in [] }
        ))
        try blind.remove([clip.files[1]], from: clip)
        XCTAssertEqual(try clips().first?.files, [clip.files[2]])
    }

    /// Only then is it certain that no other segment belongs to the clip.
    func testRemovingEndsWithAManifestThatMakesSenseOrWithoutADirectory() throws {
        let clip = store.protect(try writeSegments(1), metadata: metadata(.manual)).clip
        let manifest = clip.directory.appendingPathComponent(ProtectedClipStore.manifestName)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: store.directory.path)
        XCTAssertThrowsError(try store.remove(clip.files, from: clip))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)

        let isFull: @Sendable (Data, URL) throws -> Void = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        try Data("{".utf8).write(to: manifest)
        let stuck = ProtectedClipStore(directory: store.directory, fileSystem: ClipFileSystem(write: isFull, remove: { file in
            if file == manifest { throw CocoaError(.fileWriteUnknown) }
            try ClipFileSystem.live.remove(file)
        }))
        XCTAssertThrowsError(try stuck.remove(clip.files, from: clip))
        XCTAssertEqual(try names(in: clip.directory), [manifest.lastPathComponent])

        // `rmdir` refuses it.
        let hidden = clip.directory.appendingPathComponent(".hidden")
        try Data().write(to: hidden)
        let full = ProtectedClipStore(directory: store.directory, fileSystem: ClipFileSystem(write: isFull))
        XCTAssertThrowsError(try full.remove(clip.files, from: clip))
        XCTAssertEqual(try names(in: clip.directory), [hidden.lastPathComponent])
        try store.remove(clip.files, from: clip)
        XCTAssertEqual(try names(in: clip.directory), [hidden, manifest].map(\.lastPathComponent))
        XCTAssertEqual(try clips(), [], "the manifest says that all is saved")

        try FileManager.default.removeItem(at: hidden)
        try full.remove(clip.files, from: clip)
        XCTAssertEqual(try names(in: store.directory), [])
        XCTAssertNoThrow(try full.remove(clip.files, from: clip), "it is gone")
    }

    func testAClipThatCannotBeListedIsReportedAndNotTouched() throws {
        let files = try writeSegments(2)
        let first = store.protect([files[0]], metadata: metadata(.manual)).clip
        let second = store.protect([files[1]], metadata: metadata(.collision)).clip
        let failing = store(failingToList: { $0.lastPathComponent == first.id })

        failing.prepare()
        XCTAssertEqual(try failing.list(), .init(clips: [second], unreadable: [first.id], unrecorded: []))
        XCTAssertEqual(Set(try clips().map(\.id)), [first.id, second.id])
    }

    func testAnUnreadableStoreOrLoopIsAnErrorAndNotEmpty() throws {
        let files = try writeSegments(2)
        XCTAssertThrowsError(try store(failingToList: { _ in true }).list())
        let loopName = loop.lastPathComponent
        let failing = store(failingToList: { $0.lastPathComponent == loopName })
        XCTAssertThrowsError(try failing.videoFiles(in: loop))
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
            }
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
