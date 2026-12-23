import XCTest
@testable import DashCamCore

final class LoopBufferTests: XCTestCase {
    func testAppendBelowLimitEvictsNothing() {
        var buffer = LoopBuffer(maxSegments: 3)
        for segment in makeSegments(3) {
            XCTAssertTrue(buffer.append(segment).isEmpty)
        }
        XCTAssertEqual(buffer.segments.count, 3)
    }

    func testOverflowEvictsOldestFirst() {
        var buffer = LoopBuffer(maxSegments: 3)
        let segments = makeSegments(5)
        var evicted: [Segment] = []
        segments.forEach { evicted += buffer.append($0) }

        XCTAssertEqual(evicted.map(\.id), [segments[0].id, segments[1].id])
        XCTAssertEqual(buffer.segments.map(\.id), [segments[2].id, segments[3].id, segments[4].id])
    }

    func testBufferNeverExceedsMaxSegments() {
        var buffer = LoopBuffer(maxSegments: 4)
        for segment in makeSegments(50) {
            buffer.append(segment)
            XCTAssertLessThanOrEqual(buffer.segments.count, 4)
        }
        XCTAssertEqual(buffer.segments.count, 4)
    }

    func testShrinkingTheLoopEvictsTheOldest() {
        var buffer = LoopBuffer(maxSegments: 5)
        let segments = makeSegments(5)
        segments.forEach { buffer.append($0) }

        let evicted = buffer.setMaxSegments(2)
        XCTAssertEqual(evicted.map(\.id), segments[0..<3].map(\.id))
        XCTAssertEqual(buffer.segments.map(\.id), segments[3...].map(\.id))
    }

    func testGrowingTheLoopEvictsNothing() {
        var buffer = LoopBuffer(maxSegments: 2)
        makeSegments(2).forEach { buffer.append($0) }
        XCTAssertTrue(buffer.setMaxSegments(10).isEmpty)
        XCTAssertEqual(buffer.segments.count, 2)
    }

    func testMaxSegmentsIsClampedToAtLeastOne() {
        var buffer = LoopBuffer(maxSegments: 0)
        XCTAssertEqual(buffer.maxSegments, 1)
        buffer.setMaxSegments(-4)
        XCTAssertEqual(buffer.maxSegments, 1)
    }

    func testTotalDurationIgnoresUnfinishedSegments() {
        var buffer = LoopBuffer(maxSegments: 10)
        buffer.append(makeSegment(startingAt: 0, duration: 60))
        buffer.append(makeSegment(startingAt: 60, duration: 45))
        buffer.append(makeSegment(startingAt: 120, duration: nil))
        XCTAssertEqual(buffer.totalDuration, 105, accuracy: 0.001)
    }

    func testRemoveAllReturnsEverythingAndEmptiesTheBuffer() {
        var buffer = LoopBuffer(maxSegments: 5)
        let segments = makeSegments(3)
        segments.forEach { buffer.append($0) }

        XCTAssertEqual(buffer.removeAll().map(\.id), segments.map(\.id))
        XCTAssertTrue(buffer.segments.isEmpty)
        XCTAssertEqual(buffer.totalDuration, 0)
    }

    // MARK: - Policy

    func testMaxSegmentsCoversTheBufferDuration() {
        XCTAssertEqual(LoopBufferPolicy.maxSegments(bufferDuration: 900, segmentDuration: 60), 15)
        XCTAssertEqual(LoopBufferPolicy.maxSegments(bufferDuration: 21_600, segmentDuration: 60), 360)
    }

    func testMaxSegmentsRoundsPartialSegmentsUp() {
        XCTAssertEqual(LoopBufferPolicy.maxSegments(bufferDuration: 900, segmentDuration: 40), 23)
    }

    func testMaxSegmentsHandlesDegenerateInput() {
        XCTAssertEqual(LoopBufferPolicy.maxSegments(bufferDuration: 0, segmentDuration: 60), 1)
        XCTAssertEqual(LoopBufferPolicy.maxSegments(bufferDuration: 900, segmentDuration: 0), 1)
        XCTAssertEqual(LoopBufferPolicy.maxSegments(bufferDuration: -5, segmentDuration: 60), 1)
    }

    func testALateSegmentGoesToItsPlace() {
        let segments = makeSegments(4)
        var buffer = LoopBuffer(maxSegments: 3)
        buffer.append(segments[1])
        buffer.append(segments[2])
        buffer.append(segments[0])
        XCTAssertEqual(buffer.segments, Array(segments[..<3]))
        XCTAssertEqual(buffer.append(segments[3]), [segments[0]])
    }

    // MARK: - The clock

    /// Segments in the order they are recorded in. By the clock, each starts so many seconds after `referenceDate`.
    private func record(at offsets: TimeInterval...) -> [Segment] {
        offsets.map { makeSegment(startingAt: $0) }
    }

    /// Files of an earlier session, as they are found on disk.
    private func find(at offsets: TimeInterval...) -> [Segment] {
        offsets.map {
            let start = referenceDate.addingTimeInterval($0)
            let name = SegmentNaming.segmentFilename(startTime: start, id: UUID())
            return Segment(existingFilename: name, startTime: start, isProtected: false)
        }
    }

    func testWhatIsRecordedAfterTheClockWasSetBackIsNotEvictedFromAFullLoop() {
        let segments = record(at: 1000, 1060, 500, 560)
        var buffer = LoopBuffer(maxSegments: 2)
        buffer.append(segments[0])
        buffer.append(segments[1])

        XCTAssertEqual(buffer.append(segments[2]), [segments[0]], "the oldest one, not the one with the earliest time")
        XCTAssertEqual(buffer.segments, [segments[1], segments[2]])
        XCTAssertEqual(buffer.append(segments[3]), [segments[1]])
        XCTAssertEqual(buffer.segments, [segments[2], segments[3]])
    }

    func testALoopThatShrinksAfterTheClockWasSetBackKeepsTheNewest() {
        let segments = record(at: 1000, 1060, 500, 560)
        var buffer = LoopBuffer(maxSegments: 4)
        segments.forEach { buffer.append($0) }

        XCTAssertEqual(buffer.setMaxSegments(2), [segments[0], segments[1]])
        XCTAssertEqual(buffer.segments, [segments[2], segments[3]])
    }

    func testALateSegmentGoesToItsPlaceAlthoughTheClockWasSetBack() {
        // The clock was set back while the second one was recorded, and its writer is the last to be done.
        let segments = record(at: 1000, 1060, 500, 560)
        var buffer = LoopBuffer(maxSegments: 3)
        for late in [segments[0], segments[2], segments[3]] {
            XCTAssertTrue(buffer.append(late).isEmpty)
        }

        XCTAssertEqual(buffer.append(segments[1]), [segments[0]], "not one of those recorded after it")
        XCTAssertEqual(buffer.segments, Array(segments[1...]))
    }

    func testALateSegmentTheLoopIsPastIsEvictedWhateverItsTime() {
        let segments = record(at: 1000, 1060, 500, 560)
        var buffer = LoopBuffer(maxSegments: 2)
        buffer.append(segments[2])
        buffer.append(segments[3])

        XCTAssertEqual(buffer.append(segments[1]), [segments[1]])
        XCTAssertEqual(buffer.segments, [segments[2], segments[3]])
    }

    func testTheOrderOfRecordingIsKeptInWhateverOrderTheSegmentsAreFinished() {
        let clocks: [[TimeInterval]] = [
            [0, 60, 120, 180, 240], [240, 180, 120, 60, 0], [1000, 1060, 500, 560, 620], [0, 0, 0, 0, 0], [0, 7200, 60, 30, 3600]
        ]
        for offsets in clocks {
            let segments = offsets.map { makeSegment(startingAt: $0) }
            for finished in [[4, 3, 2, 1, 0], [2, 0, 4, 1, 3], [1, 4, 0, 3, 2], [0, 1, 2, 3, 4]] {
                var buffer = LoopBuffer(maxSegments: 5)
                finished.forEach { buffer.append(segments[$0]) }
                XCTAssertEqual(buffer.segments, segments, "\(offsets), finished in the order \(finished)")
            }
        }
    }

    func testFootageOfAnEarlierSessionComesBeforeAllThatIsRecordedNow() {
        // The clock was set back since that session, so its files have later times than anything that is recorded.
        let found = find(at: 5000, 4000)
        let live = record(at: 60, 0, 30)
        var buffer = LoopBuffer(maxSegments: 4)
        buffer.append(live[0])
        buffer.append(found[0])
        buffer.append(live[1])
        buffer.append(found[1])
        XCTAssertEqual(buffer.segments, [found[1], found[0], live[0], live[1]], "its own order is that of the times")

        XCTAssertEqual(buffer.append(live[2]), [found[1]])
        XCTAssertEqual(buffer.setMaxSegments(2), [found[0], live[0]])
        XCTAssertEqual(buffer.segments, [live[1], live[2]])
    }

    func testFootageOfAnEarlierSessionIsEvictedBeforeWhatIsRecordedNow() {
        let live = record(at: 0, 60)
        var buffer = LoopBuffer(maxSegments: 2)
        live.forEach { buffer.append($0) }

        let found = find(at: 5000)
        XCTAssertEqual(buffer.append(found[0]), found, "there is no room for it behind the newer ones")
        XCTAssertEqual(buffer.segments, live)
    }
}
