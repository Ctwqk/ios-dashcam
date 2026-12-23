import XCTest
@testable import DashCamCore

final class NamingAndMetadataTests: XCTestCase {
    private let fixedID = UUID(uuidString: "AB12CD34-0000-0000-0000-000000000000")!

    func testSegmentFilenameFormat() {
        let name = SegmentNaming.segmentFilename(startTime: referenceDate.addingTimeInterval(0.25), id: fixedID)
        XCTAssertEqual(name, "seg_20260319_142355250Z_AB12CD34.mov")
    }

    func testSegmentFilenameRoundTrips() throws {
        let start = referenceDate.addingTimeInterval(0.25)
        let name = SegmentNaming.segmentFilename(startTime: start, id: fixedID)
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let parsed = try XCTUnwrap(SegmentNaming.parseSegmentFilename(name, timeZone: tokyo), "the zone is in the name")
        XCTAssertEqual(parsed.startTime.timeIntervalSince1970, start.timeIntervalSince1970, accuracy: 0.0001)
        XCTAssertEqual(parsed.shortID, "AB12CD34")
    }

    func testOnlyNamesWithTheExactTimeTellTheOrder() {
        let names = [2, 0.1, 0].map { offset in
            SegmentNaming.segmentFilename(startTime: referenceDate.addingTimeInterval(offset), id: UUID())
        }
        XCTAssertEqual(SegmentNaming.recordingOrder(of: names), names.reversed())
        XCTAssertNil(SegmentNaming.recordingOrder(of: names + ["seg_20260319_142355_AB12CD34.mov"]), "in local time")
        XCTAssertNil(SegmentNaming.recordingOrder(of: names + ["seg_20260319_142355000Z_AB12CD34.mov"]), "at the same time")
    }

    func testFilenameIgnoresTheUsersCalendar() {
        // A Buddhist-calendar user would otherwise get year 2569 from a plain DateFormatter.
        let name = SegmentNaming.segmentFilename(startTime: referenceDate, id: fixedID)
        XCTAssertTrue(name.hasPrefix("seg_2026"))
    }

    func testSegmentsStartingInTheSameSecondGetDistinctNames() {
        let first = Segment(startTime: referenceDate)
        let second = Segment(startTime: referenceDate)
        XCTAssertNotEqual(first.filename, second.filename)
    }

    func testParsingAcceptsSegmentsOfThisAndEarlierVersions() {
        for name in ["seg_20260319_142355_AB12CD34.mov", "seg_20260319_142355_AB12CD34.mp4"] {
            XCTAssertEqual(SegmentNaming.parseSegmentFilename(name, timeZone: utc)?.startTime, referenceDate, name)
        }
    }

    func testClipDirectoryNameTellsTheTrigger() {
        for trigger in ClipMetadata.Trigger.allCases {
            let name = ClipMetadata(trigger: trigger, startDate: referenceDate, segmentCount: 1, duration: 0).directoryName()
            XCTAssertEqual(ClipMetadata.trigger(fromDirectoryName: name), trigger)
        }
        XCTAssertNil(ClipMetadata.trigger(fromDirectoryName: "exports"))
    }

    func testParsingRejectsForeignFilenames() {
        let rejected = [
            "",
            "notes.txt",
            "seg_20260319_142355_AB12CD34.avi",
            "seg_20260319_142355.mp4",
            "seg_20260319_142355_XYZ12345.mp4",
            "seg_20260319_142355_AB12CD3.mp4",
            "seg_20261399_142355_AB12CD34.mp4",
            "seg_20260319_256100_AB12CD34.mp4",
            "seg_20260319_142355Z_AB12CD34.mov",
            "merged_AB12CD34.mp4"
        ]
        for name in rejected {
            XCTAssertNil(SegmentNaming.parseSegmentFilename(name, timeZone: utc), name)
        }
    }

    func testSegmentInitUsesTheNamingScheme() {
        let segment = Segment(startTime: referenceDate, id: fixedID)
        XCTAssertEqual(segment.filename, "seg_20260319_142355000Z_AB12CD34.mov")
        XCTAssertNil(segment.endTime)
        XCTAssertFalse(segment.isProtected)
        XCTAssertNil(segment.duration)
    }

    func testSegmentDurationIsNeverNegative() {
        var segment = Segment(startTime: referenceDate)
        segment.endTime = referenceDate.addingTimeInterval(-5)
        XCTAssertEqual(segment.duration, 0)
        segment.endTime = referenceDate.addingTimeInterval(42)
        XCTAssertEqual(segment.duration, 42)
    }

    func testSegmentIsCodable() throws {
        var segment = Segment(existingFilename: "seg_20260319_142355_AB12CD34.mov", startTime: referenceDate, isProtected: true)
        segment.endTime = referenceDate.addingTimeInterval(60)
        let data = try JSONEncoder().encode(segment)
        XCTAssertEqual(try JSONDecoder().decode(Segment.self, from: data), segment)
    }

    func testExportFilenameSanitisesTheLabel() {
        let name = SegmentNaming.exportFilename(label: "Col/li sion!", date: referenceDate, id: fixedID, timeZone: utc)
        XCTAssertEqual(name, "dashcam_collision_20260319_142355_AB12CD34.mp4")
    }

    func testExportFilenameFallsBackWhenTheLabelIsEmpty() {
        let name = SegmentNaming.exportFilename(label: "../", date: referenceDate, id: fixedID, timeZone: utc)
        XCTAssertEqual(name, "dashcam_clip_20260319_142355_AB12CD34.mp4")
    }

    // MARK: - ClipMetadata

    func testClipMetadataSummarisesTheSegments() throws {
        let segments = [
            makeSegment(startingAt: 120, duration: 60),
            makeSegment(startingAt: 0, duration: 60),
            makeSegment(startingAt: 60, duration: 30)
        ]
        let metadata = try XCTUnwrap(ClipMetadata.make(trigger: .collision, segments: segments, id: fixedID))
        XCTAssertEqual(metadata.startDate, referenceDate)
        XCTAssertEqual(metadata.segmentCount, 3)
        XCTAssertEqual(metadata.duration, 150, accuracy: 0.001)
        XCTAssertEqual(metadata.filename(timeZone: utc), "dashcam_collision_20260319_142355_AB12CD34.mp4")
    }

    func testClipMetadataNeedsAtLeastOneSegment() {
        XCTAssertNil(ClipMetadata.make(trigger: .manual, segments: []))
    }

    // MARK: - Speed

    func testSpeedConversion() {
        XCTAssertEqual(SpeedConversion.kilometersPerHour(metersPerSecond: 10), 36, accuracy: 1e-9)
    }

    func testInvalidSpeedReadingsBecomeZero() {
        XCTAssertEqual(SpeedConversion.kilometersPerHour(metersPerSecond: -1), 0)
        XCTAssertEqual(SpeedConversion.kilometersPerHour(metersPerSecond: .nan), 0)
        XCTAssertEqual(SpeedConversion.kilometersPerHour(metersPerSecond: .infinity), 0)
    }
}
