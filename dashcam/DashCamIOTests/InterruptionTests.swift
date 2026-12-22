import AVFoundation
import DashCamCore
import UIKit
import XCTest

@MainActor
final class InterruptionTests: XCTestCase {
    func testForegroundWaitsForCaptureInterruptionToEnd() async {
        let center = NotificationCenter()
        let session = AVCaptureSession()
        var active = false
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.01, applicationIsActive: { active }
        )
        service.startObserving()
        service.setRecordingActive(true)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        interrupt(session, center: center)
        await flushNotifications()

        active = true
        let premature = expectation(description: "must not resume during camera interruption")
        premature.isInverted = true
        service.onShouldRestart = { premature.fulfill() }
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await fulfillment(of: [premature], timeout: 0.1)
        XCTAssertNotNil(service.interruptionReason)

        let resumed = expectation(description: "all interruptions ended")
        service.onShouldRestart = { resumed.fulfill() }
        center.post(name: .AVCaptureSessionInterruptionEnded, object: session)
        await fulfillment(of: [resumed], timeout: 1)
        XCTAssertNil(service.interruptionReason)
    }

    func testCaptureRecoveryWaitsForForeground() async {
        let center = NotificationCenter()
        let session = AVCaptureSession()
        var active = false
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.01, applicationIsActive: { active }
        )
        service.startObserving()
        service.setRecordingActive(true)
        interrupt(session, center: center)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.post(name: .AVCaptureSessionInterruptionEnded, object: session)
        await flushNotifications()
        XCTAssertNotNil(service.interruptionReason)
        XCTAssertFalse(service.isRecovering)

        active = true
        let resumed = expectation(description: "resume when foregrounded")
        service.onShouldRestart = { resumed.fulfill() }
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await fulfillment(of: [resumed], timeout: 1)
    }

    func testNewInterruptionCancelsScheduledRestart() async {
        let center = NotificationCenter()
        let session = AVCaptureSession()
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.05, applicationIsActive: { true }
        )
        service.startObserving()
        service.setRecordingActive(true)
        interrupt(session, center: center)
        center.post(name: .AVCaptureSessionInterruptionEnded, object: session)
        await flushNotifications()
        XCTAssertTrue(service.isRecovering)
        let premature = expectation(description: "stale restart cancelled")
        premature.isInverted = true
        service.onShouldRestart = { premature.fulfill() }
        interrupt(session, center: center)
        await fulfillment(of: [premature], timeout: 0.15)
        XCTAssertFalse(service.isRecovering)
    }

    func testManualStopCancelsScheduledRestart() async {
        let center = NotificationCenter()
        let session = AVCaptureSession()
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.05, applicationIsActive: { true }
        )
        service.startObserving()
        service.setRecordingActive(true)
        interrupt(session, center: center)
        center.post(name: .AVCaptureSessionInterruptionEnded, object: session)
        await flushNotifications()
        let restarted = expectation(description: "manual stop wins")
        restarted.isInverted = true
        service.onShouldRestart = { restarted.fulfill() }
        service.stopObserving()
        await fulfillment(of: [restarted], timeout: 0.15)
        XCTAssertFalse(service.isRecovering)
    }

    func testObserversDoNotStackAndIgnoreOtherSessions() async {
        let center = NotificationCenter()
        let session = AVCaptureSession()
        let service = AutoRestartService(session: session, notificationCenter: center)
        var stops = 0
        service.onShouldStop = { stops += 1 }
        service.startObserving()
        service.startObserving()
        interrupt(AVCaptureSession(), center: center)
        await flushNotifications()
        XCTAssertEqual(stops, 0)
        interrupt(session, center: center)
        await flushNotifications()
        XCTAssertEqual(stops, 1)
        service.stopObserving()
    }

    func testRuntimeErrorStopsRecordingBeforeRetry() async {
        let center = NotificationCenter()
        let session = AVCaptureSession()
        let service = AutoRestartService(session: session, notificationCenter: center)
        let stopped = expectation(description: "runtime error pauses writer")
        service.onShouldStop = { stopped.fulfill() }
        service.startObserving()
        service.setRecordingActive(true)
        postRuntimeError(session, center: center)
        await fulfillment(of: [stopped], timeout: 1)
        service.stopObserving()
    }

    func testRepeatedRuntimeErrorsWaitLongerUntilTheCameraWasStable() async {
        let center = NotificationCenter()
        let session = AVCaptureSession()
        let clock = ManualClock()
        let service = AutoRestartService(
            session: session, notificationCenter: center, recoveryDelay: 0.5,
            runtimeBackoff: RetryBackoff(base: 0.1, cap: 0.4),
            now: { clock.now }, schedule: { clock.pending.append(($0, $1)) }, applicationIsActive: { true }
        )
        var restarts = 0
        service.onShouldRestart = { restarts += 1 }
        service.startObserving()
        service.setRecordingActive(true)

        // Seconds since the previous error, and the delay before the restart after this one.
        let errors: [(pause: TimeInterval, delay: TimeInterval)] = [
            (0, 0.1), (1, 0.2), (1, 0.4), (1, 0.4),
            (60, 0.4), // the retry came 0.4 s after the error, so the camera ran for less than a minute
            (61, 0.1), (1, 0.2)
        ]
        for (index, error) in errors.enumerated() {
            clock.now += error.pause
            postRuntimeError(session, center: center)
            await flushNotifications()
            XCTAssertEqual(clock.pending.map(\.delay), [error.delay], "error \(index)")
            XCTAssertNotNil(service.interruptionReason)

            clock.runPending()
            XCTAssertEqual(clock.pending.map(\.delay), [0.5], "the usual delay once nothing interrupts any more")
            XCTAssertEqual(restarts, index)
            clock.runPending()
            XCTAssertEqual(restarts, index + 1)
        }
        service.stopObserving()
    }

    func testANewRuntimeErrorReplacesTheScheduledRetry() async {
        let center = NotificationCenter()
        let session = AVCaptureSession()
        let clock = ManualClock()
        let service = AutoRestartService(
            session: session, notificationCenter: center, runtimeBackoff: RetryBackoff(base: 0.1, cap: 0.4),
            now: { clock.now }, schedule: { clock.pending.append(($0, $1)) }, applicationIsActive: { true }
        )
        service.startObserving()
        service.setRecordingActive(true)
        postRuntimeError(session, center: center)
        postRuntimeError(session, center: center)
        await flushNotifications()
        XCTAssertEqual(clock.pending.map(\.delay), [0.1, 0.2])

        clock.pending.removeFirst().work()
        XCTAssertNotNil(service.interruptionReason, "the first retry is void")
        clock.pending.removeFirst().work()
        XCTAssertNil(service.interruptionReason)
        service.stopObserving()
    }

    /// Time passes only when a test says so.
    private final class ManualClock {
        var now = Date(timeIntervalSinceReferenceDate: 0)
        var pending: [(delay: TimeInterval, work: () -> Void)] = []

        /// Runs what was scheduled so far, but not what that schedules.
        func runPending() {
            let due = pending
            pending = []
            due.forEach { $0.work() }
        }
    }

    private func postRuntimeError(_ session: AVCaptureSession, center: NotificationCenter) {
        let error = NSError(domain: AVFoundationErrorDomain, code: AVError.mediaServicesWereReset.rawValue)
        center.post(name: .AVCaptureSessionRuntimeError, object: session, userInfo: [AVCaptureSessionErrorKey: error])
    }

    private func interrupt(_ session: AVCaptureSession, center: NotificationCenter) {
        center.post(name: .AVCaptureSessionWasInterrupted, object: session, userInfo: [
            AVCaptureSessionInterruptionReasonKey: AVCaptureSession.InterruptionReason.audioDeviceInUseByAnotherClient.rawValue
        ])
    }

    private func flushNotifications() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
