import Foundation

/// Rolling buffer of the most recent segments.
///
/// This is the pure bookkeeping behind loop recording: it decides which segments
/// fall off the back of the loop, and it never touches the file system. Every
/// mutating call returns the segments whose files may be deleted *right now*.
///
/// Segments that are being saved are not in here any more: `removeAll()` hands them over
/// to `ProtectedFootage`, and from then on the loop cannot delete them.
public struct LoopBuffer: Equatable, Sendable {
    public private(set) var segments: [Segment] = []
    public private(set) var maxSegments: Int

    public init(maxSegments: Int) {
        self.maxSegments = max(1, maxSegments)
    }

    /// Sum of the durations of all finished segments.
    public var totalDuration: TimeInterval {
        segments.compactMap(\.duration).reduce(0, +)
    }

    /// Adds a finished segment and evicts the oldest ones beyond the limit. It is the newest one, unless finishing it took
    /// so long that later ones came first; then it goes to its place among them.
    ///
    /// Which one is older is a matter of `Segment.isRecorded(before:)`, never of the start times: after the clock was set
    /// back, the segments that are recorded have earlier times than the ones in here, and are the newest all the same.
    @discardableResult
    public mutating func append(_ segment: Segment) -> [Segment] {
        let index = segments.lastIndex { !segment.isRecorded(before: $0) }.map { $0 + 1 } ?? 0
        segments.insert(segment, at: index)
        return evictOverflow()
    }

    /// Changes the loop length. Shrinking evicts the oldest segments.
    @discardableResult
    public mutating func setMaxSegments(_ value: Int) -> [Segment] {
        maxSegments = max(1, value)
        return evictOverflow()
    }

    /// Empties the buffer and returns what was in it.
    @discardableResult
    public mutating func removeAll() -> [Segment] {
        defer { segments.removeAll() }
        return segments
    }

    // MARK: - Private

    private mutating func evictOverflow() -> [Segment] {
        guard segments.count > maxSegments else { return [] }
        let overflow = segments.count - maxSegments
        let evicted = Array(segments.prefix(overflow))
        segments.removeFirst(overflow)
        return evicted
    }
}
