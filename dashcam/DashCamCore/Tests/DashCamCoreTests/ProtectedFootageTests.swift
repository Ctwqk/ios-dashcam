import XCTest
@testable import DashCamCore

final class ProtectedFootageTests: XCTestCase {
    /// Which files cannot be moved, and which directories cannot be listed, at the moment.
    private final class Faults: @unchecked Sendable {
        var unmovable: Set<String> = []
        var unlistable: Set<String> = []
    }

    private var root = URL(fileURLWithPath: "/")
    private let faults = Faults()
    private var loop: URL { root.appendingPathComponent("segments") }
    private var protected: URL { root.appendingPathComponent("protected") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("footage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: loop, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    // MARK: - Segments that cannot be moved

    func testAClipWithoutItsImpactSegmentIsReportedAndNotSaved() throws {
        var footage = makeFootage()
        let files = try writeSegments(3)
        faults.unmovable = [files[2].lastPathComponent]
        let id = try XCTUnwrap(footage.protect(Array(files[..<2]), metadata: metadata(), location: nil, now: time(0)))
        footage.hold(id)
        XCTAssertFalse(footage.isIncomplete(id))

        footage.protect([files[2]], metadata: metadata(), location: nil, addingTo: id, now: time(0))
        footage.release(id)

        XCTAssertTrue(footage.isIncomplete(id))
        XCTAssertEqual(footage.waitingClips, 1)
        XCTAssertEqual(footage.waitingReason, "incomplete")
        XCTAssertNil(footage.next(now: time(0)))
        XCTAssertEqual(footage.nextRetry, time(30))
    }

    func testARetryMovesTheMissingSegmentAndThenOffersTheWholeClip() throws {
        var footage = makeFootage()
        let files = try writeSegments(3)
        // The middle one: it has to get back to its place.
        faults.unmovable = [files[1].lastPathComponent]
        let id = try XCTUnwrap(footage.protect(files, metadata: metadata(), location: nil, now: time(0)))

        XCTAssertNil(footage.next(now: time(30)), "tried again, and failed again")
        XCTAssertEqual(footage.nextRetry, time(90))
        faults.unmovable = []
        XCTAssertNil(footage.next(now: time(31)), "not due yet")
        footage.retryNow()
        let clip = try XCTUnwrap(footage.next(now: time(31)))

        XCTAssertEqual(clip.id, id)
        XCTAssertEqual(names(clip.files), names(files))
        XCTAssertTrue(clip.pendingFiles.isEmpty)
        XCTAssertFalse(footage.isIncomplete(id))
        XCTAssertNil(footage.waitingReason)
        XCTAssertEqual(try contents(of: loop), [])
    }

    func testAClipOfWhichNothingCouldBeMovedStaysVisibleAndIsRetried() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        faults.unmovable = Set(names(files))
        let id = try XCTUnwrap(footage.protect(files, metadata: metadata(), location: nil, now: time(0)))

        XCTAssertEqual(footage.waitingClips, 1)
        XCTAssertEqual(footage.waitingReason, "incomplete")
        XCTAssertNil(footage.next(now: time(0)))

        faults.unmovable = []
        let clip = try XCTUnwrap(footage.next(now: time(30)))
        XCTAssertEqual(clip.id, id)
        XCTAssertEqual(names(clip.files), names(files))
    }

    func testAnIncompleteClipDoesNotBlockOthers() throws {
        var footage = makeFootage(backoff: RetryBackoff(base: 0, cap: 0))
        let files = try writeSegments(2)
        faults.unmovable = [files[0].lastPathComponent]
        footage.protect([files[0]], metadata: metadata(), location: nil, now: time(0))
        XCTAssertNil(footage.next(now: time(0)), "returns even without a delay between attempts")

        footage = makeFootage()
        footage.protect([files[0]], metadata: metadata(), location: nil, now: time(0))
        let second = footage.protect([files[1]], metadata: metadata(startingAt: 60), location: nil, now: time(0))
        XCTAssertEqual(footage.next(now: time(30))?.id, second)
    }

    func testAMissingSegmentIsNotWaitedForForever() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        faults.unmovable = [files[1].lastPathComponent]
        footage.protect(files, metadata: metadata(), location: nil, now: time(0))
        try FileManager.default.removeItem(at: files[1])
        XCTAssertEqual(footage.next(now: time(30)).map { names($0.files) }, names([files[0]]))
    }

    func testAMissingSegmentJoinsItsClipAfterARelaunch() throws {
        let files = try writeSegments(3)
        faults.unmovable = [files[1].lastPathComponent]
        var footage = makeFootage()
        let id = footage.protect(files, metadata: metadata(), location: nil, now: time(0))

        // Still not possible at the next launch, and the loop's directory cannot even be read at the one after it.
        footage = makeFootage()
        XCTAssertEqual(try footage.recoverSegments(from: loop, now: time(0)), 0)
        XCTAssertNil(footage.next(now: time(0)))
        XCTAssertEqual(footage.waitingReason, "incomplete")
        footage = makeFootage()
        faults.unlistable = ["segments"]
        XCTAssertThrowsError(try footage.recoverSegments(from: loop, now: time(0)))
        XCTAssertNil(footage.next(now: time(0)))
        XCTAssertEqual(footage.waitingReason, "incomplete")

        faults.unlistable = []
        faults.unmovable = []
        footage = makeFootage()
        XCTAssertEqual(try footage.recoverSegments(from: loop, now: time(0)), 1)
        XCTAssertEqual(footage.recoveredSegments, 0, "it belongs to the collision, nobody has to be asked")
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(clip.id, id)
        XCTAssertEqual(names(clip.files), names(files))
    }

    func testLeftoverFootageThatCannotBeMovedIsStillOffered() throws {
        let files = try writeSegments(2)
        faults.unmovable = Set(names(files))
        var footage = makeFootage()
        XCTAssertEqual(try footage.recoverSegments(from: loop, now: time(0)), 0)
        XCTAssertEqual(footage.recoveredSegments, 2)

        faults.unmovable = []
        XCTAssertNil(footage.next(now: time(0)))
        footage.approveRecovered()
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names(files))
    }

    func testDeletingAnIncompleteClipDeletesItsMissingSegmentsToo() throws {
        var footage = makeFootage()
        let files = try writeSegments(3)
        faults.unmovable = [files[1].lastPathComponent]
        footage.protect(Array(files[..<2]), metadata: metadata(), location: nil, now: time(0))
        try footage.discardFailed()

        XCTAssertEqual(footage.waitingClips, 0)
        XCTAssertEqual(try contents(of: protected), [])
        XCTAssertEqual(try contents(of: loop), names([files[2]]), "a segment of the loop is none of its business")
    }

    // MARK: - Reading and saving

    func testATransientReadErrorLosesNeitherFilesNorState() throws {
        var footage = makeFootage()
        let files = try writeSegments(3)
        let id = try XCTUnwrap(footage.protect(files, metadata: metadata(), location: nil, now: time(0)))
        let clip = try XCTUnwrap(footage.next(now: time(0)))

        // Two of three are in Photos, the third cannot be played. Then the directory cannot be read.
        faults.unlistable = [id]
        XCTAssertThrowsError(try footage.saved(Array(clip.files[..<2]), of: clip, unreadable: "damaged", now: time(0)))
        XCTAssertGreaterThan(footage.unreadableSegments, 0, "not forgotten")
        faults.unlistable = ["protected"]
        footage.retryNow()
        XCTAssertGreaterThan(footage.unreadableSegments, 0)

        faults.unlistable = []
        footage.retryNow()
        XCTAssertEqual(footage.unreadableSegments, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clip.files[2].path))
        XCTAssertNil(footage.next(now: time(0)))
    }

    func testASavedClipIsNotSavedAgainWhenItsDirectoryCannotBeRead() throws {
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(try writeSegments(2), metadata: metadata(), location: nil, now: time(0)))
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        faults.unlistable = [id]
        XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
        footage.retryNow()
        XCTAssertNil(footage.next(now: time(9999)))
        XCTAssertEqual(footage.waitingClips, 0)

        faults.unlistable = []
        XCTAssertEqual(makeFootage().waitingClips, 0)
        XCTAssertEqual(try contents(of: protected), [], "the next launch clears the empty directory")
    }

    func testAFailedSaveWaitsAndKeepsEverything() throws {
        var footage = makeFootage()
        footage.protect(try writeSegments(2), metadata: metadata(), location: nil, now: time(0))
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        footage.failed(clip, .retryable, message: "busy", now: time(0))
        XCTAssertEqual(footage.waitingReason, "busy")
        XCTAssertNil(footage.next(now: time(29)))
        XCTAssertEqual(footage.next(now: time(30)), clip)
        XCTAssertTrue(clip.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testNothingToProtect() {
        var footage = makeFootage()
        XCTAssertNil(footage.protect([], metadata: metadata(), location: nil, now: time(0)))
        XCTAssertEqual(footage.waitingClips, 0)
    }

    // MARK: - Helpers

    /// A new value finds everything on disk, as after a relaunch.
    private func makeFootage(backoff: RetryBackoff = RetryBackoff(base: 30, cap: 1800)) -> ProtectedFootage {
        let faults = faults
        let store = ProtectedClipStore(directory: protected, fileSystem: ClipFileSystem(
            contents: { url in
                if faults.unlistable.contains(url.lastPathComponent) { throw CocoaError(.fileReadUnknown) }
                return try ClipFileSystem.live.contents(url)
            },
            move: { file, destination in
                if faults.unmovable.contains(file.lastPathComponent) { throw CocoaError(.fileWriteUnknown) }
                try ClipFileSystem.live.move(file, destination)
            }
        ))
        return ProtectedFootage(store: store, backoff: backoff, incompleteMessage: "incomplete")
    }

    private func metadata(startingAt offset: TimeInterval = 0) -> ClipMetadata {
        ClipMetadata(
            trigger: .collision, startDate: referenceDate.addingTimeInterval(offset), segmentCount: 1, duration: 60
        )
    }

    private func time(_ offset: TimeInterval) -> Date { referenceDate.addingTimeInterval(offset) }

    private func writeSegments(_ count: Int) throws -> [URL] {
        try makeSegments(count).enumerated().map { index, segment in
            let url = loop.appendingPathComponent(segment.filename)
            try Data("\(index)".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: segment.startTime], ofItemAtPath: url.path)
            return url
        }
    }

    private func names(_ files: [URL]) -> [String] { files.map(\.lastPathComponent) }

    private func contents(of directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }
}
