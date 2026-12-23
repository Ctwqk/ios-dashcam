import Foundation

/// Counts what happens while recording, so that it is known afterwards what came first.
///
/// The clock cannot tell. It is set whenever the device hears the right time from the network, or the user changes it,
/// and that may be to an earlier time than the last segment started at. A segment that is recorded then is still the
/// newest one, whatever the time in its name.
///
/// The count starts again with each launch, so a number says nothing to another one.
public enum RecordingSequence {
    /// For footage of an earlier session, which has no number: it is older than everything that is recorded now.
    public static let earlierSession: UInt64 = 0

    /// A number greater than every one given out before, on whatever thread that was.
    public static func next() -> UInt64 {
        counter.next()
    }

    private static let counter = Counter()

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var last = RecordingSequence.earlierSession

        func next() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            last += 1
            return last
        }
    }
}
