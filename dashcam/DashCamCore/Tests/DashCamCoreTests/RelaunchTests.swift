import XCTest
@testable import DashCamCore

/// What the next launch makes of clips, and of segments in the loop's directory, when it does not know everything.
final class RelaunchTests: FootageTestCase {
    // MARK: - Segments that were never finished

    func testWhatThereIsOfAnUnfinishedSegmentDoesNotMakeTheClipWhole() throws {
        let files = try writeSegments(2)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        // It can be played, but its writer never said that it was done with it.
        for launch in 1...3 {
            footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertNil(footage.next(now: .distantFuture), "launch \(launch)")
            XCTAssertEqual(footage.condition(of: id), .incomplete)
            XCTAssertEqual(footage.savableIncompleteClips, 1)
            XCTAssertEqual(footage.recoveredSegments, 0)
            XCTAssertEqual(try contents(of: loop), [])
            XCTAssertEqual(try reloaded(id).awaitedFiles, names([files[1]]))
        }
        footage.approveIncomplete()
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(names(clip.files), names(files))
        try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
        XCTAssertEqual(footage.incompleteClips, 0)
        XCTAssertEqual(try contents(of: protected), [])
    }

    func testAnUnfinishedSegmentThatLeftNoFileIsMissing() throws {
        let files = try writeSegments(1)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(recording("seg_never.mov"))], metadata: metadata(), location: nil, now: time(0)
        ))
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertEqual(try reloaded(id).missingFiles, ["seg_never.mov"])
        XCTAssertEqual(try reloaded(id).awaitedFiles, [])
    }

    func testPendingSegmentsOfAnEarlierVersionMayBeUnfinished() throws {
        let files = try writeSegments(2)
        faults.unmovable = [files[1].lastPathComponent]
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(files, in: &footage))
        try editManifest(of: id) { $0["awaited"] = nil }
        faults.unmovable = []
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertNil(footage.next(now: .distantFuture), "that version did not tell them apart")
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertEqual(names(try reloaded(id).files), names(files))
    }

    // MARK: - Segments whose clip is not known

    func testAClipThatCanBeReadOnlyLaterStillGetsItsSegments() throws {
        let files = try writeSegments(5)
        faults.unmovable = [files[1].lastPathComponent, files[3].lastPathComponent]
        var footage = makeFootage()
        let first = try XCTUnwrap(protect(Array(files[..<2]), in: &footage))
        let second = try XCTUnwrap(protect(Array(files[2..<4]), in: &footage, startingAt: 120))

        // The second clip can be read again just when the first one has got its segment.
        faults.unmovable = []
        let awaited = files[1].path
        faults.refusesToList = { $0 == second && FileManager.default.fileExists(atPath: awaited) }
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertFalse(footage.isInaccessible)
        XCTAssertEqual(footage.recoveredSegments, 1, "only the one that no clip waits for")
        XCTAssertEqual(footage.condition(of: first), .complete)
        XCTAssertEqual(footage.condition(of: second), .complete)
        XCTAssertEqual(names(try reloaded(second).files), names(Array(files[2..<4])))
    }

    func testNothingIsSweptUpIfTheStoreCannotBeReadAnyMore() throws {
        let files = try writeSegments(2)
        faults.unmovable = [files[1].lastPathComponent]
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(files, in: &footage))
        faults.unmovable = []

        // At first only the clip, then the whole store.
        faults.unlistable = [id]
        footage = makeFootage()
        faults.unlistable = ["protected"]
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertTrue(footage.isInaccessible)
        XCTAssertEqual(footage.recoveredSegments, 0)
        XCTAssertEqual(footage.nextRetry, time(30))
        XCTAssertEqual(try contents(of: loop), names([files[1]]))

        faults.unlistable = []
        XCTAssertEqual(footage.next(now: time(30)).map { names($0.files) }, names(files))
        XCTAssertEqual(footage.recoveredSegments, 0)
    }

    func testADecisionAboutOneClipDoesNotSweepUpTheSegmentsOfAnother() throws {
        let files = try writeSegments(3)
        var footage = makeFootage()
        footage.protect([.file(files[0]), .lost("seg_gone.mov")], metadata: metadata(), location: nil, now: time(0))
        faults.unmovable = [files[2].lastPathComponent]
        let id = try XCTUnwrap(protect(Array(files[1...]), in: &footage, startingAt: 60))
        faults.unmovable = []
        faults.unlistable = [id]
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertTrue(footage.isInaccessible)

        // Deleting the first clip is what shows that the second one can be read again.
        faults.unlistable = []
        try footage.discardIncomplete(now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 0)
        XCTAssertEqual(footage.next(now: time(30)).map { names($0.files) }, names(Array(files[1...])))
        XCTAssertEqual(footage.recoveredSegments, 0)
    }

    func testAStoreThatBecomesUnreadableIsLookedAtAgain() throws {
        let files = try writeSegments(2)
        var footage = makeFootage()
        try footage.recoverSegments(from: root, now: time(0))
        protect([files[0]], in: &footage)
        XCTAssertFalse(footage.isInaccessible)
        faults.unlistable = ["protected"]
        protect([files[1]], in: &footage, startingAt: 60)
        XCTAssertTrue(footage.isInaccessible)
        XCTAssertNotNil(footage.nextRetry)
        XCTAssertNotNil(footage.next(now: time(0)), "what is known can be saved all the same")
        XCTAssertEqual(footage.nextRetry, time(30))
        faults.unlistable = []
        XCTAssertNotNil(footage.next(now: time(30)))
        XCTAssertFalse(footage.isInaccessible)
        XCTAssertNil(footage.nextRetry)
    }

    func testSegmentsStayWhileAClipThatLostItsManifestMayBeTheirs() throws {
        for isWanted in [true, false] {
            let files = try writeSegments(3)
            faults.unmovable = [files[2].lastPathComponent]
            var footage = makeFootage()
            let id = try XCTUnwrap(protect(files, in: &footage))
            try FileManager.default.removeItem(at: manifest(of: id))
            faults.unmovable = []

            for _ in 1...2 {
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                XCTAssertEqual(footage.recoveredSegments, 0, "it might be of the clip")
                XCTAssertEqual(footage.incompleteClips, 1)
                XCTAssertEqual(try contents(of: loop), names([files[2]]))
            }

            // Only the user can settle that. Then it is footage like any other of an earlier session.
            if isWanted {
                footage.approveIncomplete()
                let clip = try XCTUnwrap(footage.next(now: time(0)))
                try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
            } else {
                try footage.discardIncomplete(now: time(0))
            }
            XCTAssertEqual(footage.incompleteClips, 0)
            XCTAssertEqual(footage.recoveredSegments, 1)
            XCTAssertEqual(try contents(of: loop), [])
            try footage.discardRecovered(now: time(0))
            XCTAssertEqual(try contents(of: protected), [])
        }
    }

    // MARK: - Order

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
        // Names in local time. Either the clock was set back between them, or the first writer was the slower one.
        for (modified, isCertain) in [([0, 60], true), ([60, 0], false), ([0, 0], false)] {
            let files = [recording("seg_20260319_142355_AB12CD34.mov"), recording("seg_20260319_142455_AB12CD35.mov")]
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

    // MARK: - Decisions while a writer is still busy

    func testDeletingAClipDeletesWhatIsBeingWrittenForIt() throws {
        let files = try writeSegments(3)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        try footage.discardIncomplete(now: time(0))
        XCTAssertEqual(try contents(of: loop), names([files[2]]))
        XCTAssertFalse(footage.add([.file(files[1])], to: id, now: time(0)), "too late")

        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 1, "the one that was never of the clip")
        XCTAssertEqual(footage.incompleteClips, 0)
    }

    func testSavingAClipOfWhichNothingIsHereDoesNotHideIt() throws {
        let files = try writeSegments(2)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        footage.approveIncomplete()
        let first = try XCTUnwrap(footage.next(now: time(0)))
        try footage.saved(first.files, of: first, unreadable: nil, now: time(0))
        footage.approveIncomplete()
        XCTAssertEqual(footage.waitingClips, 0)
        XCTAssertEqual(footage.incompleteClips, 1)
        XCTAssertEqual(footage.savableIncompleteClips, 0)

        footage.add([.file(files[1])], to: id, now: time(0))
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names([files[1]]))
        try footage.discardIncomplete(now: time(0))
        XCTAssertEqual(footage.waitingClips, 1, "that is not incomplete any more")
    }

    // MARK: - Helpers

    private func manifest(of id: String) -> URL {
        protected.appendingPathComponent(id).appendingPathComponent(ProtectedClipStore.manifestName)
    }

    private func editManifest(of id: String, _ change: (inout [String: Any]) -> Void) throws {
        let data = try Data(contentsOf: manifest(of: id))
        var fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        change(&fields)
        try JSONSerialization.data(withJSONObject: fields).write(to: manifest(of: id))
    }

    /// As if each writer had taken longer than the next one.
    private func finishInReverse(_ files: [URL]) throws {
        for (index, file) in files.enumerated() {
            try FileManager.default.setAttributes([.modificationDate: time(-Double(index))], ofItemAtPath: file.path)
        }
    }
}
