import XCTest
@testable import DashCamCore

final class ExportQueueTests: XCTestCase {
    private let now = referenceDate
    private let backoff = RetryBackoff(base: 30, cap: 100)

    func testClipsAreExportedOldestFirstUntilNoneAreLeft() {
        var queue = makeQueue([clip("a"), clip("b", .manual)])
        XCTAssertEqual(queue.next(now: now)?.id, "a")
        queue.succeeded("a")
        XCTAssertEqual(queue.next(now: now)?.id, "b")
        queue.succeeded("b")
        XCTAssertNil(queue.next(now: now))
        XCTAssertTrue(queue.waiting.isEmpty)
    }

    func testASavedClipIsNeverOfferedAgainEvenIfItsFilesCouldNotBeDeleted() {
        var queue = makeQueue([clip("a")])
        queue.succeeded("a")
        queue.update([clip("a")])
        queue.retryNow()
        XCTAssertNil(queue.next(now: now))
    }

    func testAFailedClipStaysWaitingAndIsRetriedWithBackoff() {
        var queue = makeQueue([clip("a")])
        queue.failed("a", .retryable, message: "Photos is busy", now: now)

        XCTAssertEqual(queue.waiting.map(\.id), ["a"], "a failed clip must stay visible")
        XCTAssertEqual(queue.waitingReason, "Photos is busy")
        XCTAssertNil(queue.next(now: now.addingTimeInterval(29)))
        XCTAssertEqual(queue.nextRetry, now.addingTimeInterval(30))
        XCTAssertEqual(queue.next(now: now.addingTimeInterval(30))?.id, "a")

        queue.failed("a", .retryable, message: "still busy", now: now)
        XCTAssertEqual(queue.nextRetry, now.addingTimeInterval(60))
    }

    func testAFailedClipDoesNotBlockTheOthers() {
        var queue = makeQueue([clip("a"), clip("b")])
        queue.failed("a", .retryable, message: "", now: now)
        XCTAssertEqual(queue.next(now: now)?.id, "b")
        XCTAssertEqual(queue.failed.map(\.id), ["a"])
    }

    func testAccessProblemsWaitForTheUserButRetryOnDemand() {
        var queue = makeQueue([clip("a")])
        queue.failed("a", .needsUser, message: "Photos access denied", now: now)
        XCTAssertNil(queue.next(now: .distantFuture))
        XCTAssertNil(queue.nextRetry)
        XCTAssertEqual(queue.waitingReason, "Photos access denied")

        queue.retryNow()
        XCTAssertEqual(queue.next(now: now)?.id, "a")
    }

    func testUnreadableFootageIsListedSeparatelyAndNotRetried() {
        var queue = makeQueue([clip("a")])
        queue.failed("a", .unreadable, message: "", now: now)
        queue.retryNow()
        XCTAssertNil(queue.next(now: .distantFuture))
        XCTAssertTrue(queue.waiting.isEmpty)
        XCTAssertEqual(queue.unreadable.map(\.id), ["a"])
    }

    func testRecoveredFootageWaitsForTheUsersDecision() {
        var queue = makeQueue([clip("r", .recovered), clip("c")])
        XCTAssertEqual(queue.recovered.map(\.id), ["r"])
        XCTAssertEqual(queue.next(now: now)?.id, "c")

        queue.approveRecovered()
        XCTAssertTrue(queue.recovered.isEmpty)
        XCTAssertEqual(queue.next(now: now)?.id, "r")
    }

    func testAnIncompleteClipWaitsForTheUsersDecision() {
        var lacking = clip("a")
        lacking.missingFiles = ["seg_gone.mov"]
        var queue = makeQueue([lacking, clip("b")])
        XCTAssertEqual(queue.incomplete.map(\.id), ["a"])
        XCTAssertEqual(queue.waiting.map(\.id), ["b"])
        XCTAssertEqual(queue.next(now: now)?.id, "b")
        queue.retryNow()
        queue.approveRecovered()
        XCTAssertEqual(queue.next(now: now)?.id, "b", "only a decision about this one counts")

        queue.approveIncomplete()
        XCTAssertEqual(queue.next(now: now)?.id, "a")
        queue.reopen("a")
        XCTAssertEqual(queue.incomplete.map(\.id), ["a"])
    }

    func testAClipOfWhichNothingIsHereCannotBeApproved() {
        var never = clip("a")
        never.awaitedFiles = ["seg_never.mov"]
        never.files = []
        var rest = clip("b")
        rest.missingFiles = ["seg_gone.mov"]
        var queue = makeQueue([never, rest])
        XCTAssertEqual(queue.savableIncomplete.map(\.id), ["b"])
        queue.approveIncomplete()
        XCTAssertEqual(queue.waiting.map(\.id), ["b"], "it would wait forever")
        XCTAssertEqual(queue.incomplete.map(\.id), ["a"], "so that it can still be deleted")
        never.files = [never.directory.appendingPathComponent("seg_late.mov")]
        queue.update([never, rest])
        XCTAssertEqual(queue.incomplete.map(\.id), ["a"], "nobody has said anything about the late one")
        never.files = []

        // The approval of one that has lost its files since is of no use, either.
        rest.files = []
        queue.update([never, rest])
        XCTAssertEqual(queue.incomplete.map(\.id), ["a", "b"])
        XCTAssertTrue(queue.savableIncomplete.isEmpty)
        XCTAssertTrue(queue.waiting.isEmpty)
    }

    /// Only its manifest is still to be written. That goes on by itself, and gives the user nothing to save.
    func testAClipWithoutFilesIsPutInOrderButNeverOfferedForSaving() {
        for trigger in [ClipMetadata.Trigger.recovered, .collision] {
            var gone = clip("a", trigger)
            gone.files = []
            gone.missingFiles = ["seg_gone.mov"]
            var queue = makeQueue([])
            queue.update([gone], retrying: ["a"])
            XCTAssertTrue(queue.savableIncomplete.isEmpty)
            XCTAssertTrue(queue.recovered.isEmpty)
            queue.approveIncomplete()
            queue.approveRecovered()
            XCTAssertEqual(queue.next(now: now)?.id, "a", "to be put in order")
            queue.failed("a", .retryable, message: "full", now: now)
            XCTAssertNil(queue.next(now: now))
            XCTAssertNotNil(queue.nextRetry)
            queue.update([gone])
            XCTAssertNil(queue.next(now: .distantFuture))
            XCTAssertNil(queue.nextRetry)
            XCTAssertEqual(queue.incomplete.map(\.id), ["a"], "so that it can be deleted")
        }
    }

    func testAClipThatIsBeingPutInOrderNeedsNoDecision() {
        var lacking = clip("a")
        lacking.pendingFiles = ["seg_later.mov"]
        var queue = makeQueue([])
        queue.update([lacking], retrying: ["a"])
        XCTAssertEqual(queue.waiting.map(\.id), ["a"])
        XCTAssertEqual(queue.next(now: now)?.id, "a")
        queue.update([lacking])
        queue.hold("a")
        XCTAssertTrue(queue.incomplete.isEmpty, "still open")
        queue.release("a")
        XCTAssertEqual(queue.incomplete.map(\.id), ["a"])
    }

    func testAClipIsHeldBackWhileFootageIsStillBeingAdded() {
        var queue = makeQueue([clip("a")])
        queue.hold("a")
        XCTAssertNil(queue.next(now: now))
        XCTAssertEqual(queue.waiting.map(\.id), ["a"])
        queue.release("a")
        XCTAssertEqual(queue.next(now: now)?.id, "a")
    }

    func testStateOfVanishedClipsIsForgotten() {
        var queue = makeQueue([clip("a")])
        queue.failed("a", .needsUser, message: "x", now: now)
        queue.update([])
        XCTAssertNil(queue.waitingReason)
        queue.update([clip("a")])
        XCTAssertEqual(queue.next(now: now)?.id, "a")
    }

    // MARK: - Backoff

    func testBackoffDoublesUpToTheCap() {
        XCTAssertEqual((0...4).map(backoff.delay(afterFailures:)), [0, 30, 60, 100, 100])
        XCTAssertEqual(backoff.delay(afterFailures: 10_000), 100)
    }

    // MARK: - Helpers

    private func makeQueue(_ clips: [ProtectedClip]) -> ExportQueue {
        var queue = ExportQueue(backoff: backoff)
        queue.update(clips)
        return queue
    }

    private func clip(_ id: String, _ trigger: ClipMetadata.Trigger = .collision) -> ProtectedClip {
        let directory = URL(fileURLWithPath: "/clips/\(id)")
        return ProtectedClip(
            id: id, directory: directory, trigger: trigger, startDate: referenceDate, location: nil,
            files: [directory.appendingPathComponent("seg.mov")]
        )
    }
}
