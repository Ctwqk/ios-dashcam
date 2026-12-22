import DashCamCore
import XCTest

/// Writers that are done only after nobody wants their segment any more, or after the user has tried to delete it.
/// The files here are not real videos.
final class LateWriterTests: XCTestCase {
    /// How the loop gets past a segment whose writer is stuck.
    private enum Loop: CaseIterable {
        /// 15 segments, the default.
        case full
        /// 2 segments, because the disk is nearly full.
        case shrunk

        var size: Int { self == .full ? 15 : 2 }

        /// Storage is checked again and again while recording.
        @MainActor
        func checkStorage(of loop: LoopBufferManager) {
            guard self == .shrunk, loop.segments.count > 1 else { return }
            loop.enforceQuota(freeBytes: 0, bufferBytes: Int64(loop.segments.count) * StoragePolicy.gibibyte)
        }
    }

    /// Where the loops here delete what falls off them.
    private let ioQueue = DispatchQueue(label: "late-writer-tests.io")

    /// Waits until every file that has fallen off a loop so far is deleted.
    private func drain() { ioQueue.sync {} }

    @MainActor
    private func makeLoop(in directories: FootageDirectories) -> LoopBufferManager {
        LoopBufferManager(config: DashcamConfig(), directory: directories.segments, ioQueue: ioQueue)
    }

    /// Records until the loop is past `stuck`, whose writer was given up.
    @MainActor
    private func recordPast(_ stuck: Segment, _ kind: Loop, in directories: FootageDirectories) throws -> LoopBufferManager {
        let loop = makeLoop(in: directories)
        loop.handle(.started(stuck))
        for _ in 0..<(kind.size + 1) {
            _ = try addSegments(1, to: loop, in: directories)
            kind.checkStorage(of: loop)
        }
        XCTAssertEqual(loop.segments.count, kind.size, "the oldest one has fallen off")
        drain()
        XCTAssertEqual(Set(videoFiles(in: directories.root)), Set(loop.segments.map(\.filename)))
        return loop
    }

    @MainActor
    func testADiscardedSegmentTheLoopWasPastNeverGetsIntoTheNextClip() async throws {
        let error = CocoaError(.fileWriteOutOfSpace)
        let outcomes: [(Segment) -> SegmentEvent] = [{ .finished($0) }, { .lost($0, error) }, { .empty($0) }]
        for kind in Loop.allCases {
            for outcome in outcomes {
                let directories = try FootageDirectories()
                defer { directories.remove() }
                let protection = makeProtection(directories) { _ in }
                let stuck = Segment()
                let loop = try recordPast(stuck, kind, in: directories)

                loop.discardAllSegments()
                XCTAssertEqual(try tombstones(directories), [stuck.filename], "it may still come")
                let next = try addSegments(1, to: loop, in: directories)
                try Data([1]).write(to: directories.segments.appendingPathComponent(stuck.filename))
                loop.handle(outcome(stuck))
                XCTAssertEqual(loop.segments.map(\.filename), next)
                XCTAssertFalse(videoFiles(in: directories.root).contains(stuck.filename), "deleted at once")
                XCTAssertEqual(try tombstones(directories), [])

                loop.beginClip(.manual, location: nil, in: protection)
                let clip = try XCTUnwrap(loop.endClip(.manual))
                XCTAssertEqual(protection.condition(of: clip), .complete, "nothing is missing")
                XCTAssertEqual(try protectedClips(directories).flatMap(\.expectedFiles), next)
                XCTAssertEqual(try protectedNames(directories), next)
            }
        }
    }

    /// The app is closed before the writer is done, or its segment comes only after the next clip was saved.
    @MainActor
    func testADiscardedSegmentTheLoopWasPastIsNotRecovered() async throws {
        for kind in Loop.allCases {
            for isClipSaved in [true, false] {
                let directories = try FootageDirectories()
                defer { directories.remove() }
                let stuck = Segment()
                let loop = try recordPast(stuck, kind, in: directories)
                loop.discardAllSegments()
                if isClipSaved {
                    let next = try addSegments(1, to: loop, in: directories)
                    loop.beginClip(.collision, location: nil, in: makeProtection(directories) { _ in })
                    XCTAssertNotNil(loop.endClip(.collision))
                    XCTAssertEqual(try protectedClips(directories).flatMap(\.expectedFiles), next)
                }
                try Data([1]).write(to: directories.segments.appendingPathComponent(stuck.filename))

                let protection = makeProtection(directories) { _ in }
                protection.recoverSegments(from: directories.segments)
                XCTAssertEqual(protection.status, FootageStatus(waitingClips: isClipSaved ? 1 : 0))
                XCTAssertFalse(videoFiles(in: directories.root).contains(stuck.filename))
                XCTAssertEqual(try tombstones(directories), [])
            }
        }
    }

    /// Nobody has deleted anything, but the loop is longer again when the writer is done. What was before a gap stays out.
    @MainActor
    func testASegmentTheLoopIsPastDoesNotComeBackIntoIt() async throws {
        for kind in Loop.allCases {
            for isLost in [true, false] {
                let directories = try FootageDirectories()
                defer { directories.remove() }
                let stuck = Segment()
                let loop = try recordPast(stuck, kind, in: directories)
                loop.updateMaxSegments(20)
                loop.enforceQuota(freeBytes: .max, bufferBytes: 1)
                let kept = loop.segments.map(\.filename)
                try Data([1]).write(to: directories.segments.appendingPathComponent(stuck.filename))
                loop.handle(isLost ? .lost(stuck, CocoaError(.fileWriteOutOfSpace)) : .finished(stuck))
                XCTAssertEqual(loop.segments.map(\.filename), kept)
                XCTAssertFalse(videoFiles(in: directories.root).contains(stuck.filename))

                let protection = makeProtection(directories) { _ in }
                loop.beginClip(.manual, location: nil, in: protection)
                let clip = try XCTUnwrap(loop.endClip(.manual))
                XCTAssertEqual(protection.condition(of: clip), .complete)
                XCTAssertEqual(try protectedNames(directories), kept)
            }
        }
    }

    /// A clip is still waiting for its segment, however far the loop is, but nobody for the other one.
    @MainActor
    func testOnlyAClipThatWaitsForASegmentTheLoopIsPastStillGetsIt() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let protection = makeProtection(directories) { _ in }
        let loop = makeLoop(in: directories)
        let awaited = Segment()
        loop.handle(.started(awaited))
        loop.beginClip(.collision, location: nil, in: protection)
        let clip = try XCTUnwrap(loop.endClip(.collision))
        let stuck = Segment()
        loop.handle(.started(stuck))
        _ = try addSegments(16, to: loop, in: directories)
        drain()
        loop.discardAllSegments()
        XCTAssertEqual(try tombstones(directories), [stuck.filename])
        try finish(stuck, in: loop, directories)
        try finish(awaited, in: loop, directories)
        XCTAssertEqual(protection.condition(of: clip), .complete)
        XCTAssertEqual(try protectedNames(directories), [awaited.filename])
        XCTAssertEqual(videoFiles(in: directories.root), [awaited.filename])
        XCTAssertEqual(try tombstones(directories), [])
    }

    /// The disk was full when the user deleted the clip. When its last segment comes, there is space again.
    @MainActor
    func testAClipTheUserTriedToDeleteIsNotSavedWhenItsLastSegmentComes() async throws {
        for trigger in [ClipMetadata.Trigger.manual, .collision] {
            for isDeleted in [true, false] {
                let directories = try FootageDirectories()
                defer { directories.remove() }
                let disk = Disk()
                var saved = 0
                let protection = FileProtectionManager(
                    directory: directories.protected, exportDirectory: directories.exports,
                    backoff: RetryBackoff(base: 0.02, cap: 0.1),
                    fileSystem: ClipFileSystem(write: { data, file in
                        if disk.isFull { throw CocoaError(.fileWriteOutOfSpace) }
                        try ClipFileSystem.live.write(data, file)
                    }),
                    inspect: { _ in true }, saveToPhotos: { _, _, _ in saved += 1 }
                )
                let loop = makeLoop(in: directories)
                let stuck = Segment()
                loop.handle(.started(stuck))
                loop.beginClip(trigger, location: nil, in: protection)
                let clip = try XCTUnwrap(loop.endClip(trigger))
                disk.isFull = true
                protection.discardIncomplete()
                XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1, hasUndeletedFootage: true))

                disk.isFull = false
                try finish(stuck, in: loop, directories)
                protection.exportPending()
                protection.retryExports()
                drain()
                XCTAssertTrue(protection.isIdle, "nothing is on its way to Photos, now or later")
                XCTAssertEqual(saved, 0, "the user has not asked for that")
                XCTAssertEqual(protection.status, FootageStatus(hasUndeletedFootage: true, undeletedClips: 1))
                XCTAssertEqual(protection.condition(of: clip), .complete)
                XCTAssertEqual(try protectedNames(directories), [stuck.filename])

                if isDeleted {
                    protection.discardUndeleted()
                } else {
                    protection.saveUndeleted()
                }
                await waitUntil { protection.status == FootageStatus() }
                XCTAssertEqual(saved, isDeleted ? 0 : 1)
                XCTAssertEqual(videoFiles(in: directories.root), [])
                XCTAssertEqual(try tombstones(directories), [])
            }
        }
    }

    // MARK: - Helpers

    private final class Disk: @unchecked Sendable {
        var isFull = false
    }

    /// The names on the list of deleted segments.
    private func tombstones(_ directories: FootageDirectories) throws -> Set<String> {
        let list = directories.root.appendingPathComponent("deleted-segments.json")
        guard FileManager.default.fileExists(atPath: list.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: list))
    }
}
