import Foundation

/// Exponential delay between attempts: `base`, twice that, four times that ... up to `cap`.
public struct RetryBackoff: Equatable, Sendable {
    public var base: TimeInterval
    public var cap: TimeInterval

    public init(base: TimeInterval, cap: TimeInterval) {
        self.base = max(0, base)
        self.cap = max(self.base, cap)
    }

    /// Delay before the next attempt after `failures` consecutive failures (0 when nothing failed yet).
    public func delay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        // 2^30 is far beyond any sensible cap; the limit only keeps the power finite.
        return min(cap, base * pow(2, Double(min(failures - 1, 30))))
    }
}
