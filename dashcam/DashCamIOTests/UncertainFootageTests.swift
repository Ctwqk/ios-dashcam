import DashCamCore
import XCTest

/// Clips the user decides about while a writer is still busy, and footage of which nobody knows the order.
/// The files here are not real videos.
final class UncertainFootageTests: XCTestCase {
    // MARK: - Writers that are late

    @MainActor
    func testNothingOfADeletedClipComesBackWhenItsWriterIsDone() async throws {
        let error = CocoaError(.fileWriteOutOfSpace)
        let outcomes: [(Segment) -> SegmentEvent] = [{ .finished($0) }, { .lost($0, error) }, { .empty($0) }]
        for outcome in outcomes {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let protection = makeProtection(directories) { _ in XCTFail("nothing here can be played") }
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
            _ = try addSegments(1, to: loop, in: directories)
            let stuck = Segment()
            let file = directories.segments.appendingPathComponent(stuck.filename)
            try Data([1]).write(to: file)
            loop.handle(.started(stuck))
            loop.beginClip(.collision, location: nil, in: protection)
            XCTAssertNotNil(loop.endClip(.collision))

            protection.discardIncomplete()
            XCTAssertEqual(protection.status, FootageStatus())
            XCTAssertEqual(videoFiles(in: directories.root), [], "what the writer has written so far is deleted, too")

            // The writer is done after all, and leaves a file. It is gone as soon as the writer has been heard.
            try Data([1]).write(to: file)
            loop.handle(outcome(stuck))
            XCTAssertEqual(videoFiles(in: directories.root), [])
            XCTAssertTrue(loop.segments.isEmpty)
            XCTAssertEqual(try tombstones(directories), [])

            // The next clip has nothing to do with it.
            let next = try addSegments(1, to: loop, in: directories)
            loop.beginClip(.manual, location: nil, in: protection)
            let clip = try XCTUnwrap(loop.endClip(.manual))
            XCTAssertEqual(protection.condition(of: clip), .complete)
            XCTAssertEqual(try protectedNames(directories), next)
        }
    }

    /// The late segment of a deleted clip or loop cannot be deleted, or the app is closed before its writer is done.
    @MainActor
    func testDeletedFootageDoesNotComeBackAtTheNextLaunch() async throws {
        for (isClip, isDelivered) in [(true, true), (true, false), (false, true), (false, false)] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let faults = Faults()
            let fileSystem = ClipFileSystem(remove: { file in
                if faults.undeletable.contains(file.lastPathComponent) { throw CocoaError(.fileWriteUnknown) }
                try ClipFileSystem.live.remove(file)
            })
            func launch() -> FileProtectionManager {
                FileProtectionManager(
                    directory: directories.protected, exportDirectory: directories.exports, fileSystem: fileSystem,
                    saveToPhotos: { _, _, _ in XCTFail("the user has deleted it") }
                )
            }
            var protection = launch()
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments, fileSystem: fileSystem)
            let finished = try addSegments(1, to: loop, in: directories)
            let stuck = Segment()
            loop.handle(.started(stuck))
            if isClip {
                loop.beginClip(.collision, location: nil, in: protection)
                XCTAssertNotNil(loop.endClip(.collision))
                protection.discardIncomplete()
                XCTAssertEqual(videoFiles(in: directories.root), [])
                faults.undeletable = [stuck.filename]
            } else {
                faults.undeletable = [stuck.filename, finished[0]]
                loop.discardAllSegments()
            }
            try Data([1]).write(to: directories.segments.appendingPathComponent(stuck.filename))
            if isDelivered { loop.handle(.finished(stuck)) }
            XCTAssertTrue(loop.segments.isEmpty)
            let left = Set(isClip ? [stuck.filename] : [stuck.filename, finished[0]])
            XCTAssertEqual(try tombstones(directories), left)

            for _ in 1...2 {
                protection = launch()
                protection.recoverSegments(from: directories.segments)
                XCTAssertEqual(protection.status, FootageStatus())
                XCTAssertEqual(Set(videoFiles(in: directories.segments)), left, "it still cannot be deleted")
                XCTAssertEqual(videoFiles(in: directories.protected), [])
            }
            faults.undeletable = []
            protection = launch()
            protection.recoverSegments(from: directories.segments)
            XCTAssertEqual(protection.status, FootageStatus())
            XCTAssertEqual(videoFiles(in: directories.root), [])
            XCTAssertEqual(try tombstones(directories), [])
        }
    }

    @MainActor
    func testAClipOfWhichNothingIsHereCanOnlyBeDeleted() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let protection = makeProtection(directories) { _ in XCTFail("there is nothing to save") }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        loop.handle(.started(Segment()))
        loop.beginClip(.manual, location: nil, in: protection)
        XCTAssertNotNil(loop.endClip(.manual))
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1))
        protection.saveIncomplete()
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1), "not waiting to be saved forever")
        protection.discardIncomplete()
        XCTAssertEqual(protection.status, FootageStatus())
    }

    // MARK: - Order

    /// Two segments of an earlier version: either the clock was set back an hour between them, or the first writer was slow.
    @MainActor
    func testSegmentsInAnUncertainOrderAreNotMerged() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let files = ["seg_20260319_142355_AB12CD34.mov", "seg_20260319_132455_AB12CD35.mov"]
        for (index, name) in files.enumerated() {
            let file = directories.segments.appendingPathComponent(name)
            try Data([1]).write(to: file)
            let date = Date(timeIntervalSince1970: 1_773_930_235 + Double(index) * 60)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        var saved: [String] = []
        var dates: [Date] = []
        var isFull = true
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports,
            backoff: RetryBackoff(base: 3600, cap: 3600), inspect: { _ in true },
            saveToPhotos: { file, date, _ in
                if isFull, !saved.isEmpty { throw FileProtectionManager.SaveError.photosSaveFailed }
                saved.append(file.lastPathComponent)
                dates.append(date)
            }
        )
        var reports: [ExportReport] = []
        protection.onExportFinished = { reports.append($0) }
        protection.recoverSegments(from: directories.segments)
        protection.saveRecovered()

        // What is saved is not saved again, and the rest is not forgotten.
        await waitUntil { protection.status.waitingReason != nil && !protection.status.isExporting }
        XCTAssertEqual(saved, [files[0]])
        XCTAssertEqual(reports.map(\.isPartial), [true])
        XCTAssertEqual(protection.status.waitingClips, 1)
        XCTAssertEqual(protection.savedCount, 0)
        XCTAssertEqual(videoFiles(in: directories.protected), [files[1]])
        isFull = false
        protection.retryExports()
        await waitUntil { protection.status == FootageStatus() }
        XCTAssertEqual(saved, files)
        XCTAssertEqual(protection.savedCount, 1)
        XCTAssertEqual(dates, files.compactMap { SegmentNaming.parseSegmentFilename($0)?.startTime }, "each has its own")
        XCTAssertEqual(videoFiles(in: directories.root), [])
    }

    /// Los Angeles, 2026-11-01: recorded at 01:59:30 PDT, and at 01:00:30 PST by a writer that was done sooner. Names and time
    /// stamps agree on the wrong order.
    @MainActor
    func testSegmentsOfAnEarlierVersionAreNeverMergedWithoutAManifest() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let files = [("seg_20261101_015930_AAAAAAAA.mov", 42.0), ("seg_20261101_010030_BBBBBBBB.mov", 37.0)]
        for (name, finished) in files {
            let file = directories.segments.appendingPathComponent(name)
            try Data([1]).write(to: file)
            let date = Date(timeIntervalSince1970: 1_793_523_600 + finished) // 09:00:00Z
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        var saved: Set<String> = []
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports, inspect: { _ in true },
            saveToPhotos: { file, _, _ in saved.insert(file.lastPathComponent) }
        )
        protection.recoverSegments(from: directories.segments)
        XCTAssertEqual(protection.status, FootageStatus(recoveredSegments: 2))
        protection.saveRecovered()
        await waitUntil { protection.status == FootageStatus() }
        XCTAssertEqual(saved, Set(files.map(\.0)), "one video for each")
    }

    // MARK: - Helpers

    /// Which files cannot be deleted at the moment.
    private final class Faults: @unchecked Sendable {
        var undeletable: Set<String> = []
    }

    /// The names on the list of deleted segments.
    private func tombstones(_ directories: FootageDirectories) throws -> Set<String> {
        let list = directories.root.appendingPathComponent("deleted-segments.json")
        guard FileManager.default.fileExists(atPath: list.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: list))
    }
}
