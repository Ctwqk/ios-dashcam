import XCTest
@testable import DashCamCore

/// In which order segments are saved, and whether as one video, when no manifest tells.
final class RecordingOrderTests: FootageTestCase {
    func testTheOrderSurvivesALostManifestAndSlowWriters() throws {
        for damage in ["{", nil] {
            let files = try writeSegments(3)
            try finishInReverse(files)
            var footage = makeFootage()
            let id = try XCTUnwrap(protect(files, in: &footage))
            if let damage {
                try Data(damage.utf8).write(to: manifest(of: id))
            } else {
                try FileManager.default.removeItem(at: manifest(of: id))
            }

            footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            XCTAssertEqual(names(clip.files), names(files))
            XCTAssertTrue(clip.hasKnownOrder)
            try footage.discardFailed(now: time(0))
            try FileManager.default.removeItem(at: clip.directory)
        }
    }

    func testLeftoverSegmentsKeepTheirOrder() throws {
        let files = try writeSegments(3)
        try finishInReverse(files)
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveRecovered()
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(names(clip.files), names(files))
        XCTAssertTrue(clip.hasKnownOrder)
        XCTAssertEqual(clip.startDate, referenceDate)
        XCTAssertEqual(clip.startDate(of: clip.files[2]), time(120))
    }

    func testAnUncertainOrderIsNotTakenForACertainOne() throws {
        // Names in local time never tell for sure.
        let old = ["seg_20260319_142355_AB12CD34.mov", "seg_20260319_142455_AB12CD35.mov"]
        // The first one is from an earlier version, the second one is not.
        let mixed = ["seg_20260319_142355_AB12CD34.mov", "seg_20260319_142455000Z_AB12CD35.mov"]
        // Exact names. In the last case the clock was set back while a segment was recorded.
        let new = ["seg_20260319_142355000Z_AB12CD34.mov", "seg_20260319_142455000Z_AB12CD35.mov"]
        for (names, modified, isCertain) in [
            (old, [0, 60], false), (old, [60, 0], false), (old, [0, 0], false), (mixed, [60, 120], false),
            (new, [60, 120], true), (new, [130, 120], true), (new, [0, 59.5], true), (new, [60, 0], false)
        ] {
            let files = names.map(recording)
            for (file, offset) in zip(files, modified) {
                try Data().write(to: file)
                try FileManager.default.setAttributes([.modificationDate: time(TimeInterval(offset))], ofItemAtPath: file.path)
            }
            var footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            for _ in 1...2 {
                footage.approveRecovered()
                let clip = try XCTUnwrap(footage.next(now: time(0)))
                XCTAssertEqual(clip.files.count, 2)
                XCTAssertEqual(clip.hasKnownOrder, isCertain, "\(modified)")
                XCTAssertEqual(try reloaded(clip.id).hasKnownOrder, isCertain)
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
            }
            try footage.discardRecovered(now: time(0))

            // In a clip that lost its manifest it is the same.
            for file in files { try Data().write(to: file) }
            for (file, offset) in zip(files, modified) {
                try FileManager.default.setAttributes([.modificationDate: time(TimeInterval(offset))], ofItemAtPath: file.path)
            }
            let id = try XCTUnwrap(protect(files, in: &footage))
            XCTAssertTrue(try reloaded(id).hasKnownOrder, "the recorder knows it")
            try FileManager.default.removeItem(at: manifest(of: id))
            XCTAssertEqual(try reloaded(id).hasKnownOrder, isCertain, "\(modified)")
            footage = makeFootage()
            try footage.discardIncomplete(now: time(0))
        }
    }

    /// 2026-11-01 in Los Angeles, across the end of daylight saving time, recorded by an earlier version. A starts at 01:59:30
    /// PDT, B one minute later at 01:00:30 PST, and A's writer takes longer. Both the names and the time stamps say that B
    /// was first.
    func testNamesAndTimeStampsCanBeWrongTogether() throws {
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let nineUTC = Date(timeIntervalSince1970: 1_793_523_600) // 09:00:00Z
        let segments = [
            (name: "seg_20261101_015930_AAAAAAAA.mov", start: -30.0, finished: 42.0),
            (name: "seg_20261101_010030_BBBBBBBB.mov", start: 30.0, finished: 37.0)
        ]
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.timeZone = losAngeles
        local.dateFormat = "yyyyMMdd_HHmmss"
        for segment in segments {
            let start = nineUTC + segment.start
            XCTAssertTrue(segment.name.contains(local.string(from: start)), "that is how it got its name")
        }
        let parsed = segments.compactMap { SegmentNaming.parseSegmentFilename($0.name, timeZone: losAngeles)?.startTime }
        XCTAssertGreaterThan(parsed[0], parsed[1], "the names are in the wrong order")

        func write() throws -> [URL] {
            try segments.map { segment in
                let file = recording(segment.name)
                try Data([1]).write(to: file)
                let finished = nineUTC + segment.finished
                try FileManager.default.setAttributes([.modificationDate: finished], ofItemAtPath: file.path)
                return file
            }
        }
        _ = try write()
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveRecovered()
        let recovered = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(recovered.files.count, 2)
        XCTAssertFalse(recovered.hasKnownOrder)
        try footage.saved(recovered.files, of: recovered, unreadable: nil, now: time(0))

        // The same in a clip that lost its manifest.
        let id = try XCTUnwrap(protect(try write(), in: &footage))
        XCTAssertTrue(try reloaded(id).hasKnownOrder, "the recorder knows it")
        try FileManager.default.removeItem(at: manifest(of: id))
        XCTAssertFalse(try reloaded(id).hasKnownOrder)
    }

    func testFilesSavedOneByOneAreNotOfferedAgain() throws {
        let files = try writeSegments(3)
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveRecovered()
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        try footage.saved(Array(clip.files[..<2]), of: clip, unreadable: nil, now: time(0))
        footage.failed(clip, .retryable, message: "full", now: time(0))
        XCTAssertEqual(footage.waitingReason, "full")
        XCTAssertNil(footage.next(now: time(29)))
        let rest = try XCTUnwrap(footage.next(now: time(30)))
        XCTAssertEqual(names(rest.files), names([files[2]]))
        try footage.saved(rest.files, of: rest, unreadable: nil, now: time(30))
        XCTAssertEqual(footage.waitingClips, 0)
        XCTAssertEqual(try contents(of: protected), [])
    }

    // MARK: - Helpers

    /// As if each writer had taken longer than the next one.
    private func finishInReverse(_ files: [URL]) throws {
        for (index, file) in files.enumerated() {
            try FileManager.default.setAttributes([.modificationDate: time(1000 - Double(index))], ofItemAtPath: file.path)
        }
    }
}
