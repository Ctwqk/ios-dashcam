import Foundation

/// Runs `work` on the main thread after `delay` seconds. Tests pass one that only records what was asked for.
public typealias DelayScheduler = (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void

/// Decides when GPS and motion sensing stop although the user did not stop recording. They keep running during a short
/// pause (a phone call), but must not drain the battery all night.
///
/// Whether they are due depends on this type's own record of the pause, not on what the UI shows: an attempt to resume
/// that fails ends the paused state without recording again. Call everything on the main thread.
public final class PausedSensors {
    public static let timeout: TimeInterval = 10 * 60

    private let schedule: DelayScheduler
    private let stopSensors: () -> Void
    private var isRecording = false
    private var generation = 0

    public init(schedule: @escaping DelayScheduler, stopSensors: @escaping () -> Void) {
        self.schedule = schedule
        self.stopSensors = stopSensors
    }

    /// Recording runs (again), and the sensors with it.
    public func recordingStarted() {
        generation += 1
        isRecording = true
    }

    /// Recording was interrupted and may go on: the sensors stop if it has not within the timeout.
    public func paused() {
        generation += 1
        isRecording = false
        let generation = generation
        schedule(Self.timeout) { [weak self] in
            guard let self, self.generation == generation, !self.isRecording else { return }
            self.stopSensors()
        }
    }

    /// Recording does not go on, because the user stopped it or because resuming failed: nothing to wait for.
    public func recordingEnded() {
        generation += 1
        isRecording = false
        stopSensors()
    }
}
