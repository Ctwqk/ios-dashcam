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

            // The writer is done after all, and leaves a file.
            try Data([1]).write(to: file)
            loop.handle(outcome(stuck))
            XCTAssertTrue(loop.segments.isEmpty)
            await waitUntil { self.videoFiles(in: directories.root).isEmpty }

            // The next clip has nothing to do with it.
            let next = try addSegments(1, to: loop, in: directories)
            loop.beginClip(.manual, location: nil, in: protection)
            let clip = try XCTUnwrap(loop.endClip(.manual))
            XCTAssertEqual(protection.condition(of: clip), .complete)
            XCTAssertEqual(try protectedNames(directories), next)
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
}
