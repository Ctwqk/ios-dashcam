import XCTest
@testable import DashCamCore

/// What was recorded first, when the clock does not tell.
final class RecordingSequenceTests: XCTestCase {
    func testEachNumberIsGreaterThanTheOneBefore() {
        var last = RecordingSequence.earlierSession
        for _ in 0..<100 {
            let next = RecordingSequence.next()
            XCTAssertGreaterThan(next, last)
            last = next
        }
    }

    func testNoNumberIsGivenOutTwiceOnDifferentThreads() {
        let lock = NSLock()
        var numbers: [[UInt64]] = Array(repeating: [], count: 8)
        DispatchQueue.concurrentPerform(iterations: numbers.count) { thread in
            let mine = (0..<500).map { _ in RecordingSequence.next() }
            lock.lock()
            numbers[thread] = mine
            lock.unlock()
        }
        XCTAssertEqual(Set(numbers.joined()).count, 4000)
        for mine in numbers {
            XCTAssertEqual(mine, mine.sorted(), "later is greater")
        }
    }

    func testASegmentGetsItsPlaceWhenItStarts() {
        let first = Segment(startTime: referenceDate)
        let second = Segment(startTime: referenceDate.addingTimeInterval(-3600))
        let third = Segment(startTime: referenceDate.addingTimeInterval(-3600))

        XCTAssertGreaterThan(first.sequence, RecordingSequence.earlierSession)
        XCTAssertTrue(first.isRecorded(before: second), "although the clock was set back an hour in between")
        XCTAssertTrue(second.isRecorded(before: third), "although the clock says it is the same moment")
        XCTAssertFalse(second.isRecorded(before: first))
        XCTAssertFalse(first.isRecorded(before: first))
    }

    func testFinishingASegmentDoesNotChangeItsPlace() {
        let first = makeSegment(startingAt: 60, duration: nil)
        let second = makeSegment(startingAt: 0, duration: nil)
        var late = first
        late.endTime = referenceDate.addingTimeInterval(7200)

        XCTAssertEqual(late.sequence, first.sequence)
        XCTAssertTrue(late.isRecorded(before: second))
    }

    func testAFileOfAnEarlierSessionIsOlderThanAllThatIsRecordedNow() {
        let live = makeSegment(startingAt: 0)
        let found = [7200.0, 3600].map {
            Segment(existingFilename: "seg_\($0).mov", startTime: referenceDate.addingTimeInterval($0), isProtected: false)
        }

        for file in found {
            XCTAssertEqual(file.sequence, RecordingSequence.earlierSession)
            XCTAssertTrue(file.isRecorded(before: live), "although its time is later")
            XCTAssertFalse(live.isRecorded(before: file))
        }
        XCTAssertTrue(found[1].isRecorded(before: found[0]), "among themselves, the clock is all there is")
        XCTAssertFalse(found[0].isRecorded(before: found[1]))
    }

    /// Its number would mean something else to the next launch, where the count starts again.
    func testASegmentThatIsReadBackIsOfAnEarlierSession() throws {
        let segment = makeSegment(startingAt: 3600)
        let data = try JSONEncoder().encode(segment)
        XCTAssertFalse(try XCTUnwrap(String(data: data, encoding: .utf8)).contains("sequence"))

        let stored = try JSONDecoder().decode(Segment.self, from: data)
        XCTAssertEqual(stored.sequence, RecordingSequence.earlierSession)
        XCTAssertEqual([stored.id, segment.id], [segment.id, stored.id])
        XCTAssertEqual([stored.filename, stored.startTime.description], [segment.filename, segment.startTime.description])
        XCTAssertEqual(stored.endTime, segment.endTime)
        XCTAssertTrue(stored.isRecorded(before: makeSegment(startingAt: 0)))
        XCTAssertTrue(stored.isRecorded(before: segment))
    }
}
