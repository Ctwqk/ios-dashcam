import Foundation

/// Free-space thresholds for the on-disk loop buffer.
public struct StoragePolicy: Equatable, Sendable {
    /// Below this the HUD shows a low-storage warning.
    public var lowStorageThresholdBytes: Int64
    /// Free space the buffer must not eat into. When free space drops below it,
    /// the loop is shortened (oldest footage is dropped first).
    public var reserveBytes: Int64
    /// The loop is never shortened below this many segments.
    public var minimumSegments: Int

    public static let gibibyte: Int64 = 1_073_741_824
    public static let mebibyte: Int64 = 1_048_576

    public init(
        lowStorageThresholdBytes: Int64 = StoragePolicy.gibibyte,
        reserveBytes: Int64 = 512 * StoragePolicy.mebibyte,
        minimumSegments: Int = 2
    ) {
        self.lowStorageThresholdBytes = lowStorageThresholdBytes
        self.reserveBytes = reserveBytes
        self.minimumSegments = max(1, minimumSegments)
    }

    public func isLow(freeBytes: Int64) -> Bool {
        freeBytes < lowStorageThresholdBytes
    }

    /// How many segments the loop may currently hold given the free disk space.
    ///
    /// Returns `configuredMax` when there is enough free space. Otherwise it
    /// estimates the average segment size from what is on disk and returns the
    /// count that frees up the shortfall, clamped to `minimumSegments...configuredMax`.
    public func allowedSegments(
        configuredMax: Int,
        currentCount: Int,
        bufferBytes: Int64,
        freeBytes: Int64
    ) -> Int {
        let configured = max(1, configuredMax)
        guard freeBytes < reserveBytes, currentCount > 0, bufferBytes > 0 else { return configured }

        let shortfall = Double(reserveBytes - freeBytes)
        let averageSegmentBytes = Double(bufferBytes) / Double(currentCount)
        let toDrop = Int((shortfall / averageSegmentBytes).rounded(.up))
        let allowed = max(min(minimumSegments, configured), currentCount - toDrop)
        return min(configured, allowed)
    }
}
