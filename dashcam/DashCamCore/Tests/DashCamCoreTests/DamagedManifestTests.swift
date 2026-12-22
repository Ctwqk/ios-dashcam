import XCTest
@testable import DashCamCore

/// Manifests that could be read at launch, and are damaged or gone when they are read again, or cannot be written then.
final class DamagedManifestTests: FootageTestCase {
    func testSegmentsStayUntilTheManifestOfAKnownClipIsWrittenAgain() throws {
        for damage in ["{", nil] {
            let files = try writeSegments(3)
            var footage = makeFootage()
            let id = try XCTUnwrap(protect(Array(files[..<2]), in: &footage))
            footage = makeFootage()
            XCTAssertEqual(footage.condition(of: id), .complete)
            try damageManifest(of: id, damage)

            XCTAssertEqual(try footage.recoverSegments(from: loop, now: time(0)), 0)
            faults.isDiskFull = true
            for _ in 1...2 {
                footage.retryNow(now: time(0))
                XCTAssertNil(footage.next(now: time(0)))
                XCTAssertEqual(footage.recoveredSegments, 0)
                XCTAssertEqual(try contents(of: loop), names([files[2]]))
            }

            // What belongs to the clip is known, so nobody has to be asked.
            faults.isDiskFull = false
            let clip = try XCTUnwrap(footage.next(now: time(300)))
            XCTAssertEqual(names(clip.files), names(Array(files[..<2])))
            XCTAssertTrue(try reloaded(id).isComplete)
            XCTAssertEqual(footage.recoveredSegments, 1)
            XCTAssertEqual(try contents(of: loop), [])
            try footage.saved(clip.files, of: clip, unreadable: nil, now: time(300))
            try footage.discardRecovered(now: time(300))
            XCTAssertEqual(try contents(of: protected), [])
        }
    }

    /// The app was killed while the clip was being put together, so nobody knows its end.
    func testSegmentsStayUntilTheManifestIsBackOrTheUserHasDecided() throws {
        enum Way { case repaired, saved, deleted }
        for way in [Way.repaired, .saved, .deleted] {
            let files = try writeSegments(3)
            var footage = makeFootage()
            let id = try XCTUnwrap(protect(Array(files[..<2]), in: &footage, isOpen: true))
            footage = makeFootage()
            let manifest = try Data(contentsOf: manifest(of: id))
            try damageManifest(of: id, "{")
            XCTAssertEqual(try footage.recoverSegments(from: loop, now: time(0)), 0)
            for _ in 1...2 {
                footage.retryNow(now: time(0))
                XCTAssertNil(footage.next(now: .distantFuture))
                XCTAssertEqual(footage.incompleteClips, 1)
                XCTAssertEqual(footage.recoveredSegments, 0)
                XCTAssertEqual(try contents(of: loop), names([files[2]]))
            }

            switch way {
            case .repaired:
                try manifest.write(to: self.manifest(of: id))
                footage.retryNow(now: time(0))
            case .saved:
                footage.approveIncomplete()
                let clip = try XCTUnwrap(footage.next(now: time(0)))
                XCTAssertEqual(footage.recoveredSegments, 0, "it is not in Photos yet")
                try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
            case .deleted:
                try footage.discardIncomplete(now: time(0))
            }
            XCTAssertEqual(footage.recoveredSegments, 1)
            XCTAssertEqual(try contents(of: loop), [])
            try footage.discardRecovered(now: time(0))
            try footage.discardIncomplete(now: time(0))
            XCTAssertEqual(try contents(of: protected), [])
        }
    }

    /// The clip had lost everything, and now its directory is gone as well. That proves nothing about other segments.
    func testAClipThatVanishesAfterItsManifestWasDamagedKeepsSegmentsBack() throws {
        let files = try writeSegments(1)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.lost("seg_gone.mov")], metadata: metadata(), location: nil, isOpen: true, now: time(0)
        ))
        footage = makeFootage()
        try damageManifest(of: id, "{")
        try footage.recoverSegments(from: loop, now: time(0))
        try FileManager.default.removeItem(at: protected.appendingPathComponent(id))
        footage.retryNow(now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 0)
        XCTAssertEqual(footage.incompleteClips, 1)
        XCTAssertEqual(try contents(of: loop), names(files))
        try footage.discardIncomplete(now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 1)
    }

    /// What is left of the clip cannot be played, and its manifest could not be written again.
    func testSegmentsAreFreeOnceTheClipWasSavedEvenIfItsManifestStaysDamaged() throws {
        let files = try writeSegments(3)
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(Array(files[..<2]), in: &footage))
        try damageManifest(of: id, "{")
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 0)
        footage.approveIncomplete()
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        faults.isDiskFull = true
        XCTAssertThrowsError(try footage.saved([clip.files[0]], of: clip, unreadable: "damaged", now: time(0)))
        XCTAssertEqual(try Data(contentsOf: manifest(of: id)), Data("{".utf8))
        XCTAssertEqual(footage.unreadableSegments, 1)
        XCTAssertEqual(footage.recoveredSegments, 1)
    }

    /// Segments that were kept back because of one clip are not let go when another one is damaged meanwhile.
    func testAManifestDamagedBetweenTwoAttemptsKeepsSegmentsBack() throws {
        let files = try writeSegments(3)
        var footage = makeFootage()
        let first = try XCTUnwrap(protect([files[0]], in: &footage, isOpen: true))
        let second = try XCTUnwrap(protect([files[1]], in: &footage, startingAt: 60))
        footage = makeFootage()
        faults.unlistable = [second]
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertTrue(footage.isInaccessible)

        try damageManifest(of: first, "{")
        faults.unlistable = []
        XCTAssertEqual(footage.next(now: time(30))?.id, second)
        XCTAssertFalse(footage.isInaccessible)
        XCTAssertEqual(footage.recoveredSegments, 0)
        XCTAssertEqual(try contents(of: loop), names([files[2]]))
        try footage.discardIncomplete(now: time(30))
        XCTAssertEqual(footage.recoveredSegments, 1)
    }

    /// The only segment of recovered footage could not be moved, and is gone at the next launch, when the disk is full.
    func testRecoveredFootageOfWhichNothingIsLeftCannotBeSaved() throws {
        let files = try writeSegments(1)
        faults.unmovable = Set(names(files))
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 1)
        let id = try XCTUnwrap(try contents(of: protected).first)
        try FileManager.default.removeItem(at: files[0])
        faults.unmovable = []

        faults.writesUntilFull = 1
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(footage.condition(of: id), .retrying)
        XCTAssertEqual(try reloaded(id).pendingFiles, names(files), "all that is on disk so far")
        for _ in 1...2 {
            XCTAssertEqual(footage.recoveredSegments, 0)
            XCTAssertEqual(footage.incompleteClips, 1)
            XCTAssertEqual(footage.savableIncompleteClips, 0, "there is nothing to save")
            footage.approveIncomplete()
            footage.approveRecovered()
            XCTAssertNil(footage.next(now: time(0)))
        }

        // The manifest is still written, without anybody asking for it.
        XCTAssertEqual(footage.nextRetry, time(30))
        faults.writesUntilFull = .max
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertEqual(try reloaded(id).missingFiles, names(files))
        XCTAssertEqual(footage.savableIncompleteClips, 0)
        XCTAssertNil(footage.nextRetry)
        try footage.discardIncomplete(now: time(30))
        XCTAssertEqual(try contents(of: protected), [])
    }

    private func damageManifest(of id: String, _ content: String?) throws {
        if let content {
            try Data(content.utf8).write(to: manifest(of: id))
        } else {
            try FileManager.default.removeItem(at: manifest(of: id))
        }
    }
}
