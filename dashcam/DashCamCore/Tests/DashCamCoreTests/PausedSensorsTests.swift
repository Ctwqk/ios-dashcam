import XCTest
@testable import DashCamCore

final class PausedSensorsTests: XCTestCase {
    private var scheduled: [(delay: TimeInterval, work: () -> Void)] = []
    private var stops = 0
    private lazy var sensors = PausedSensors(
        schedule: { [unowned self] in scheduled.append(($0, $1)) },
        stopSensors: { [unowned self] in stops += 1 }
    )

    func testALongPauseStopsTheSensors() {
        sensors.recordingStarted()
        sensors.paused()
        XCTAssertEqual(scheduled.map(\.delay), [600])
        XCTAssertEqual(stops, 0, "a short pause keeps them running")
        scheduled[0].work()
        XCTAssertEqual(stops, 1)
    }

    func testResumingInTimeKeepsThemRunning() {
        sensors.recordingStarted()
        sensors.paused()
        sensors.recordingStarted()
        scheduled[0].work()
        XCTAssertEqual(stops, 0)
    }

    func testANewPauseGetsItsOwnFullTimeout() {
        sensors.recordingStarted()
        sensors.paused()
        sensors.recordingStarted()
        sensors.paused()
        XCTAssertEqual(scheduled.map(\.delay), [600, 600])
        scheduled[0].work()
        XCTAssertEqual(stops, 0, "the timeout of the first pause is void")
        scheduled[1].work()
        XCTAssertEqual(stops, 1)
    }

    func testAFailedResumeStopsThemRightAway() {
        sensors.recordingStarted()
        sensors.paused()
        sensors.recordingEnded()
        XCTAssertEqual(stops, 1)
        scheduled[0].work()
        XCTAssertEqual(stops, 1, "nothing is left to stop")
    }

    func testAPauseBeforeRecordingEverStartedTimesOutToo() {
        sensors.paused()
        scheduled[0].work()
        XCTAssertEqual(stops, 1)
    }
}
