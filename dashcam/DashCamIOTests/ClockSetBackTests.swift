import DashCamCore
import XCTest

/// The clock is set back while recording, because the network or the user corrects it. What is recorded from then on has
/// earlier times than what is in the loop, and is the newest footage all the same. The files here are not real videos.
final class ClockSetBackTests: XCTestCase {
    /// Where the loops here delete what falls off them.
    private let ioQueue = DispatchQueue(label: "clock-set-back-tests.io")

    /// Waits until every file that has fallen off a loop so far is deleted.
    private func drain() { ioQueue.sync {} }

    /// Segments in the order they start in. By the clock, each starts so many seconds after the first could have.
    private func record(at offsets: TimeInterval...) -> [Segment] {
        offsets.map { Segment(startTime: Date(timeIntervalSince1970: 1_773_930_235 + $0)) }
    }

    @MainActor
    private func makeLoop(of size: Int, in directories: FootageDirectories) -> LoopBufferManager {
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments, ioQueue: ioQueue)
        loop.updateMaxSegments(size)
        return loop
    }

    @MainActor
    private func assertTheLoop(
        _ loop: LoopBufferManager, holds segments: [Segment], in directories: FootageDirectories, line: UInt = #line
    ) {
        XCTAssertEqual(loop.segments.map(\.filename), segments.map(\.filename), line: line)
        drain()
        XCTAssertEqual(Set(videoFiles(in: directories.segments)), Set(segments.map(\.filename)), "on disk", line: line)
    }

    @MainActor
    func testAFullLoopKeepsWhatIsRecordedAfterTheClockWasSetBack() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let loop = makeLoop(of: 2, in: directories)
        let segments = record(at: 1000, 1060, 500, 560, 620)
        for (index, segment) in segments.enumerated() {
            loop.handle(.started(segment))
            try finish(segment, in: loop, directories)
            assertTheLoop(loop, holds: Array(segments[max(0, index - 1)...index]), in: directories)
        }
    }

    @MainActor
    func testALateWriterGoesToItsPlaceAfterTheClockWasSetBack() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let loop = makeLoop(of: 3, in: directories)
        // The clock is set back while the second one is recorded, and its writer is the last to be done.
        let segments = record(at: 1000, 1060, 500, 560, 620)
        loop.handle(.started(segments[0]))
        try finish(segments[0], in: loop, directories)
        loop.handle(.started(segments[1]))
        for segment in segments[2...3] {
            loop.handle(.started(segment))
            try finish(segment, in: loop, directories)
        }
        assertTheLoop(loop, holds: [segments[0], segments[2], segments[3]], in: directories)

        try finish(segments[1], in: loop, directories)
        assertTheLoop(loop, holds: Array(segments[1...3]), in: directories)
        loop.handle(.started(segments[4]))
        try finish(segments[4], in: loop, directories)
        assertTheLoop(loop, holds: Array(segments[2...4]), in: directories)
    }

    @MainActor
    func testAWriterThatIsStuckSinceTheClockWasSetBackIsNotGivenUpForOlderFootage() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let loop = makeLoop(of: 2, in: directories)
        let segments = record(at: 1000, 1060, 500, 560)
        for segment in segments[...1] {
            loop.handle(.started(segment))
            try finish(segment, in: loop, directories)
        }
        loop.handle(.started(segments[2]))
        loop.handle(.started(segments[3]))
        try finish(segments[3], in: loop, directories)
        assertTheLoop(loop, holds: [segments[1], segments[3]], in: directories)

        try finish(segments[2], in: loop, directories)
        assertTheLoop(loop, holds: [segments[2], segments[3]], in: directories)
    }

    @MainActor
    func testAWriterThatIsStuckSinceBeforeTheClockWasSetBackIsGivenUpWhenTheLoopIsPastIt() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let loop = makeLoop(of: 2, in: directories)
        let segments = record(at: 1060, 500, 560, 620)
        loop.handle(.started(segments[0]))
        for segment in segments[1...] {
            loop.handle(.started(segment))
            try finish(segment, in: loop, directories)
        }
        assertTheLoop(loop, holds: [segments[2], segments[3]], in: directories)

        try finish(segments[0], in: loop, directories)
        assertTheLoop(loop, holds: [segments[2], segments[3]], in: directories)
    }

    @MainActor
    func testAGapSinceTheClockWasSetBackIsNotForgottenWhenOlderFootageFallsOffTheLoop() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let protection = makeProtection(directories) { _ in XCTFail("nothing here can be played") }
        let loop = makeLoop(of: 2, in: directories)
        let segments = record(at: 1000, 1060, 500, 560)
        for segment in segments[...1] {
            loop.handle(.started(segment))
            try finish(segment, in: loop, directories)
        }
        loop.handle(.started(segments[2]))
        loop.handle(.lost(segments[2], CocoaError(.fileWriteOutOfSpace)))
        loop.handle(.started(segments[3]))
        try finish(segments[3], in: loop, directories)
        assertTheLoop(loop, holds: [segments[1], segments[3]], in: directories)

        loop.beginClip(.manual, location: nil, in: protection)
        let clip = try XCTUnwrap(loop.endClip(.manual))
        XCTAssertEqual(protection.condition(of: clip), .incomplete, "a segment is missing between the two")
    }

    @MainActor
    func testAClipIsInTheOrderOfRecordingAlthoughTheClockWasSetBack() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let protection = makeProtection(directories) { _ in XCTFail("nothing here can be played") }
        let loop = makeLoop(of: 15, in: directories)
        let segments = record(at: 1000, 1060, 500, 560)
        loop.handle(.started(segments[0]))
        try finish(segments[0], in: loop, directories)
        loop.handle(.started(segments[1]))
        loop.handle(.started(segments[2]))
        try finish(segments[2], in: loop, directories)

        loop.beginClip(.manual, location: nil, in: protection)
        loop.handle(.started(segments[3]))
        try finish(segments[3], in: loop, directories)
        let clip = try XCTUnwrap(loop.endClip(.manual))
        XCTAssertEqual(protection.condition(of: clip), .incomplete, "one writer is not done")
        try finish(segments[1], in: loop, directories)
        XCTAssertEqual(protection.condition(of: clip), .complete)
        XCTAssertEqual(try protectedNames(directories), segments.map(\.filename))
        assertTheLoop(loop, holds: [], in: directories)
    }

    /// As after a collision: the recorder says where the clip ends when it starts the next segment.
    @MainActor
    func testAClipEndsWhereTheRecorderSaysAlthoughTheClockWasSetBackSinceTheImpact() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let protection = makeProtection(directories) { _ in XCTFail("nothing here can be played") }
        let loop = makeLoop(of: 15, in: directories)
        let (impact, after) = (record(at: 1000)[0], record(at: 1005)[0])
        loop.handle(.started(impact))
        loop.beginClip(.collision, location: nil, in: protection)
        try finish(impact, in: loop, directories)
        loop.handle(.started(after))
        // Here the clock is set back.
        let end = RecordingSequence.next()
        let next = record(at: 500)[0]
        loop.handle(.started(next))

        let clip = try XCTUnwrap(loop.endClip(.collision, through: end))
        XCTAssertEqual(protection.condition(of: clip), .incomplete, "it waits for the segment after the impact")
        try finish(next, in: loop, directories)
        try finish(after, in: loop, directories)
        XCTAssertEqual(protection.condition(of: clip), .complete)
        XCTAssertEqual(try protectedNames(directories), [impact.filename, after.filename])
        assertTheLoop(loop, holds: [next], in: directories)
    }
}
