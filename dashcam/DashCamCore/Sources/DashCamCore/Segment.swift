import Foundation

/// One recorded file of the rolling buffer.
public struct Segment: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let filename: String
    /// What the clock said when it started. That is for the name and for the user: the clock may be set back while
    /// recording, so `sequence` tells which of two segments is the earlier one.
    public let startTime: Date
    public var endTime: Date?
    public var isProtected: Bool
    /// Its place among everything that is recorded in this session, taken from `RecordingSequence` when it starts, long before
    /// its writer is done. `RecordingSequence.earlierSession` for a file that was found on disk, and for a segment that was
    /// read back from data: the number is not written out, because it means nothing to another launch.
    public private(set) var sequence = RecordingSequence.earlierSession

    public var duration: TimeInterval? {
        guard let endTime else { return nil }
        return max(0, endTime.timeIntervalSince(startTime))
    }

    /// A new segment that starts at `startTime`; the file name is derived from it. It is the latest one that is recorded,
    /// unless `sequence` says otherwise.
    public init(startTime: Date = Date(), id: UUID = UUID(), sequence: UInt64 = RecordingSequence.next()) {
        self.id = id
        self.filename = SegmentNaming.segmentFilename(startTime: startTime, id: id)
        self.startTime = startTime
        self.endTime = nil
        self.isProtected = false
        self.sequence = sequence
    }

    /// Restore a segment from an existing file on disk. It is footage of an earlier session.
    public init(existingFilename: String, startTime: Date, isProtected: Bool, id: UUID = UUID()) {
        self.id = id
        self.filename = existingFilename
        self.startTime = startTime
        self.endTime = nil
        self.isProtected = isProtected
    }

    /// Whether this one was recorded before `other`. Footage of an earlier session comes before all of this one; among
    /// itself it has nothing but the clock to go by.
    public func isRecorded(before other: Segment) -> Bool {
        (sequence, startTime) < (other.sequence, other.startTime)
    }

    private enum CodingKeys: String, CodingKey {
        case id, filename, startTime, endTime, isProtected
    }
}
