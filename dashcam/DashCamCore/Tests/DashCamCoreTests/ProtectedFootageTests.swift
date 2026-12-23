import XCTest
@testable import DashCamCore

final class ProtectedFootageTests: FootageTestCase {
    // MARK: - Segments that cannot be moved

    func testAClipWithoutItsImpactSegmentIsReportedAndNotSaved() throws {
        var footage = makeFootage()
        let files = try writeSegments(3)
        faults.unmovable = [files[2].lastPathComponent]
        let id = try XCTUnwrap(protect(Array(files[..<2]), in: &footage, isOpen: true))
        XCTAssertEqual(footage.condition(of: id), .complete)
        XCTAssertNil(footage.next(now: time(0)), "still open")

        XCTAssertTrue(footage.add([.file(files[2])], to: id, now: time(0)))
        footage.release(id, now: time(0))

        XCTAssertEqual(footage.condition(of: id), .retrying)
        XCTAssertEqual(footage.waitingClips, 1)
        XCTAssertEqual(footage.waitingReason, "incomplete")
        XCTAssertEqual(footage.incompleteClips, 0, "nobody has to decide anything yet")
        XCTAssertNil(footage.next(now: time(0)))
        XCTAssertEqual(footage.nextRetry, time(60))
    }

    func testARetryMovesTheMissingSegmentAndThenOffersTheWholeClip() throws {
        var footage = makeFootage()
        let files = try writeSegments(3)
        // The middle one: it has to get back to its place.
        faults.unmovable = [files[1].lastPathComponent]
        let id = try XCTUnwrap(protect(files, in: &footage))

        XCTAssertNil(footage.next(now: time(30)), "tried again, and failed again")
        XCTAssertEqual(footage.nextRetry, time(90))
        faults.unmovable = []
        XCTAssertNil(footage.next(now: time(31)), "not due yet")
        footage.retryNow(now: time(31))
        let clip = try XCTUnwrap(footage.next(now: time(31)))

        XCTAssertEqual(clip.id, id)
        XCTAssertEqual(names(clip.files), names(files))
        XCTAssertTrue(clip.pendingFiles.isEmpty)
        XCTAssertEqual(footage.condition(of: id), .complete)
        XCTAssertNil(footage.waitingReason)
        XCTAssertEqual(try contents(of: loop), [])
    }

    func testAClipOfWhichNothingCouldBeMovedStaysVisibleAndIsRetried() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        faults.unmovable = Set(names(files))
        let id = try XCTUnwrap(protect(files, in: &footage))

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
        protect([files[0]], in: &footage)
        XCTAssertNil(footage.next(now: time(0)), "returns even without a delay between attempts")

        footage = makeFootage()
        protect([files[0]], in: &footage)
        let second = protect([files[1]], in: &footage, startingAt: 60)
        XCTAssertEqual(footage.next(now: time(30))?.id, second)
    }

    func testAMissingSegmentIsNotWaitedForButNeverForgotten() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        faults.unmovable = [files[1].lastPathComponent]
        let id = try XCTUnwrap(protect(files, in: &footage))
        try FileManager.default.removeItem(at: files[1])

        XCTAssertNil(footage.next(now: time(30)), "what is left must not pass for the whole clip")
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertEqual(footage.waitingClips, 0)
        XCTAssertEqual(footage.incompleteClips, 1)
        XCTAssertNil(footage.nextRetry, "trying again does not bring it back")

        // The next launch knows it, too.
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertNil(footage.next(now: .distantFuture))
        XCTAssertEqual(footage.incompleteClips, 1)

        footage.approveIncomplete()
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(names(clip.files), names([files[0]]))
        XCTAssertEqual(clip.missingFiles, names([files[1]]))
        try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
        XCTAssertEqual(footage.incompleteClips, 0)
        XCTAssertEqual(try contents(of: protected), [])
    }

    func testASegmentIsOnlyGoneIfItsDirectoryCanBeRead() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        faults.unmovable = [files[1].lastPathComponent]
        faults.unlistable = ["segments"]
        let id = try XCTUnwrap(protect(files, in: &footage))
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(footage.condition(of: id), .retrying)

        faults.unlistable = []
        faults.unmovable = []
        footage.retryNow(now: time(30))
        XCTAssertEqual(footage.next(now: time(30)).map { names($0.files) }, names(files))
    }

    func testAMissingSegmentJoinsItsClipAfterARelaunch() throws {
        let files = try writeSegments(3)
        faults.unmovable = [files[1].lastPathComponent]
        var footage = makeFootage()
        let id = protect(files, in: &footage)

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
        protect(Array(files[..<2]), in: &footage)
        try footage.discardFailed(now: time(0))

        XCTAssertEqual(footage.waitingClips, 0)
        XCTAssertEqual(try contents(of: protected), [])
        XCTAssertEqual(try contents(of: loop), names([files[2]]), "a segment of the loop is none of its business")
    }

    // MARK: - Reading and saving

    func testATransientReadErrorLosesNeitherFilesNorState() throws {
        var footage = makeFootage()
        let files = try writeSegments(3)
        let id = try XCTUnwrap(protect(files, in: &footage))
        let clip = try XCTUnwrap(footage.next(now: time(0)))

        // Two of three are in Photos, the third cannot be played. Then the directory cannot be read.
        faults.unlistable = [id]
        XCTAssertThrowsError(try footage.saved(Array(clip.files[..<2]), of: clip, unreadable: "damaged", now: time(0)))
        XCTAssertGreaterThan(footage.unreadableSegments, 0, "not forgotten")
        faults.unlistable = ["protected"]
        footage.retryNow(now: time(0))
        XCTAssertGreaterThan(footage.unreadableSegments, 0)

        faults.unlistable = []
        footage.retryNow(now: time(0))
        XCTAssertEqual(footage.unreadableSegments, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clip.files[2].path))
        XCTAssertNil(footage.next(now: time(0)))
    }

    func testASavedClipIsNotSavedAgainWhenItsDirectoryCannotBeRead() throws {
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(try writeSegments(2), in: &footage))
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        faults.unlistable = [id]
        XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
        footage.retryNow(now: time(0))
        XCTAssertNil(footage.next(now: time(9999)))
        XCTAssertEqual(footage.waitingClips, 0)

        faults.unlistable = []
        XCTAssertEqual(makeFootage().waitingClips, 0)
        XCTAssertEqual(try contents(of: protected), [], "the next launch clears the empty directory")
    }

    func testSegmentsThatVanishFromAClipAreMissingUnlessTheyWereSaved() throws {
        var footage = makeFootage()
        let files = try writeSegments(3)
        let id = try XCTUnwrap(protect(files, in: &footage))
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        try footage.saved([clip.files[0]], of: clip, unreadable: "damaged", now: time(0))
        footage = makeFootage()
        XCTAssertEqual(footage.condition(of: id), .complete)

        try FileManager.default.removeItem(at: clip.files[1])
        XCTAssertEqual(try reloaded(id).missingFiles, names([files[1]]))
        footage.retryNow(now: time(0))
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertNil(footage.next(now: .distantFuture))
    }

    func testAFailedSaveWaitsAndKeepsEverything() throws {
        var footage = makeFootage()
        protect(try writeSegments(2), in: &footage)
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        footage.failed(clip, .retryable, message: "busy", now: time(0))
        XCTAssertEqual(footage.waitingReason, "busy")
        XCTAssertNil(footage.next(now: time(29)))
        XCTAssertEqual(footage.next(now: time(30)), clip)
        XCTAssertTrue(clip.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testNothingToProtect() {
        var footage = makeFootage()
        XCTAssertNil(protect([], in: &footage))
        XCTAssertEqual(footage.waitingClips, 0)
    }
}
