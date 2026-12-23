import XCTest
@testable import DashCamCore

/// Clips of which something is missing, may be missing, or comes late.
final class IncompleteFootageTests: FootageTestCase {
    // MARK: - Manifests that cannot be written or are lost

    func testNothingIsMovedOrSavedWhileTheManifestCannotBeWritten() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        faults.isDiskFull = true
        let id = try XCTUnwrap(protect(files, in: &footage))
        XCTAssertEqual(footage.condition(of: id), .retrying)
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(footage.waitingReason, "incomplete")
        XCTAssertEqual(try contents(of: loop), names(files))

        faults.isDiskFull = false
        footage.retryNow(now: time(30))
        XCTAssertEqual(footage.next(now: time(30)).map { names($0.files) }, names(files))
    }

    func testAClipThatCannotBeSealedIsNotSavedYet() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        let id = try XCTUnwrap(protect(files, in: &footage, isOpen: true))
        faults.isDiskFull = true
        footage.release(id, now: time(0))
        XCTAssertEqual(footage.condition(of: id), .retrying)
        XCTAssertNil(footage.next(now: time(0)))

        faults.isDiskFull = false
        XCTAssertEqual(footage.next(now: time(30)).map { names($0.files) }, names(files))
        XCTAssertEqual(makeFootage().waitingClips, 1, "now the next launch knows that it is complete")
    }

    func testAFailureToRecordAMissingSegmentIsNotIgnored() throws {
        var footage = makeFootage()
        let files = try writeSegments(1)
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(recording("seg_impact.mov"))], metadata: metadata(), location: nil, now: time(0)
        ))
        faults.isDiskFull = true
        footage.add([.lost("seg_impact.mov")], to: id, now: time(0))
        XCTAssertEqual(footage.condition(of: id), .retrying)
        faults.isDiskFull = false
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(footage.condition(of: id), .incomplete)
    }

    func testASegmentFoundMissingWhileTheDiskIsFullIsRecordedLater() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        try FileManager.default.removeItem(at: files[1])
        faults.writesUntilFull = 1
        let id = try XCTUnwrap(protect(files, in: &footage))
        XCTAssertEqual(try reloaded(id).pendingFiles, names([files[1]]), "all that is on disk so far")
        XCTAssertEqual(footage.condition(of: id), .retrying)

        faults.writesUntilFull = .max
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertEqual(try reloaded(id).missingFiles, names([files[1]]))
    }

    func testAnAppKilledBetweenTwoMovesFindsTheRestOfTheClip() throws {
        let files = try writeSegments(3)
        for moves in 0...2 {
            faults.movesUntilKilled = moves
            var footage = makeFootage()
            protect(files, in: &footage)

            faults.movesUntilKilled = .max
            footage = makeFootage()
            XCTAssertNil(footage.next(now: time(0)), "not before its segments were looked for (\(moves))")
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertEqual(footage.recoveredSegments, 0)
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            XCTAssertEqual(clip.trigger, .collision)
            XCTAssertEqual(names(clip.files), names(files), "killed after \(moves) moves")

            for file in clip.files {
                try FileManager.default.moveItem(at: file, to: loop.appendingPathComponent(file.lastPathComponent))
            }
            try FileManager.default.removeItem(at: clip.directory)
        }
    }

    func testAnAppKilledBeforeTheImpactSegmentCameDoesNotSaveTheRestAsTheWhole() throws {
        let files = try writeSegments(3)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .file(files[1]), .awaited(files[2])],
            metadata: metadata(), location: nil, isOpen: true, now: time(0)
        ))

        // What was written of it is found, but nobody knows whether more was to come.
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertNil(footage.next(now: .distantFuture))
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertEqual(footage.incompleteClips, 1)
        XCTAssertEqual(footage.recoveredSegments, 0)
        footage.approveIncomplete()
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names(files))
    }

    func testTheLastSegmentStaysTheLastWhenTheManifestIsLost() throws {
        for damage in ["{", nil] {
            let files = try writeSegments(3)
            // By time stamp, the order would be another one.
            for (index, file) in files.enumerated() {
                try FileManager.default.setAttributes([.modificationDate: time(-Double(index))], ofItemAtPath: file.path)
            }
            var footage = makeFootage()
            let id = try XCTUnwrap(protect(Array(files[..<2]), in: &footage, isOpen: true))
            let manifest = protected.appendingPathComponent(id).appendingPathComponent(ProtectedClipStore.manifestName)
            if let damage {
                try Data(damage.utf8).write(to: manifest)
            } else {
                try FileManager.default.removeItem(at: manifest)
            }
            footage.add([.file(files[2])], to: id, now: time(0))
            footage.release(id, now: time(0))

            let clip = try XCTUnwrap(footage.next(now: time(0)))
            XCTAssertEqual(names(clip.files), names(files))
            XCTAssertEqual(try reloaded(id).files, clip.files, "the new manifest has the right order, too")
            try FileManager.default.removeItem(at: clip.directory)
        }
    }

    func testAClipWithALostManifestIsRecordedAgainBeforeItIsSaved() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        let id = try XCTUnwrap(protect(files, in: &footage))
        try FileManager.default.removeItem(
            at: protected.appendingPathComponent(id).appendingPathComponent(ProtectedClipStore.manifestName)
        )
        faults.isDiskFull = true
        footage.retryNow(now: time(0))
        XCTAssertNil(footage.next(now: time(0)))
        faults.isDiskFull = false
        XCTAssertNotNil(footage.next(now: time(30)))
        XCTAssertTrue(try reloaded(id).isComplete)
    }

    func testAClipThatLostItsManifestAcrossALaunchNeedsADecision() throws {
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(try writeSegments(2), in: &footage))
        try FileManager.default.removeItem(
            at: protected.appendingPathComponent(id).appendingPathComponent(ProtectedClipStore.manifestName)
        )
        footage = makeFootage()
        XCTAssertNil(footage.next(now: .distantFuture))
        XCTAssertEqual(footage.incompleteClips, 1)
        try footage.discardIncomplete(now: time(0))
        XCTAssertEqual(try contents(of: protected), [])
    }

    // MARK: - Clips that cannot be read at launch

    func testNothingIsSweptUpWhileAClipCannotBeRead() throws {
        let files = try writeSegments(4)
        faults.unmovable = [files[2].lastPathComponent]
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(Array(files[..<3]), in: &footage))

        // One clip cannot be read: the segment it waits for is still there, next to one that nobody knows.
        faults.unmovable = []
        faults.unlistable = [id]
        footage = makeFootage()
        XCTAssertEqual(try footage.recoverSegments(from: loop, now: time(0)), 0)
        XCTAssertEqual(footage.recoveredSegments, 0)
        XCTAssertTrue(footage.isInaccessible)
        XCTAssertEqual(footage.nextRetry, time(30))
        XCTAssertEqual(try contents(of: loop), names(Array(files[2...])))
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(footage.nextRetry, time(90))

        // Meanwhile the next session records.
        let new = loop.appendingPathComponent("seg_new.mov")
        try Data().write(to: new)
        faults.unlistable = []
        let clip = try XCTUnwrap(footage.next(now: time(90)))
        XCTAssertEqual(clip.id, id)
        XCTAssertEqual(names(clip.files), names(Array(files[..<3])))
        XCTAssertFalse(footage.isInaccessible)
        XCTAssertEqual(footage.recoveredSegments, 1)
        XCTAssertEqual(try contents(of: loop), ["seg_new.mov"], "that is the loop's")
    }

    func testAManifestThatCannotBeReadRightNowIsNotADamagedOne() throws {
        var footage = makeFootage()
        let id = protect(try writeSegments(2), in: &footage)
        faults.isManifestUnreadable = true
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertTrue(footage.isInaccessible)
        XCTAssertEqual(footage.incompleteClips, 0)
        faults.isManifestUnreadable = false
        XCTAssertEqual(footage.next(now: time(30))?.id, id)
    }

    func testNothingIsSweptUpWhileTheStoreCannotBeRead() throws {
        let files = try writeSegments(2)
        faults.unlistable = ["protected"]
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertTrue(footage.isInaccessible)
        XCTAssertEqual(try contents(of: loop), names(files))
        faults.unlistable = []
        footage.retryNow(now: time(1))
        XCTAssertFalse(footage.isInaccessible)
        XCTAssertEqual(footage.recoveredSegments, 2)
    }

    // MARK: - Segments whose writer is late or fails

    func testALateSegmentStillJoinsItsClip() throws {
        var footage = makeFootage()
        let files = try writeSegments(4)
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1]), .awaited(files[2])],
            metadata: metadata(), location: nil, isOpen: true, now: time(0)
        ))
        XCTAssertEqual(footage.incompleteClips, 0, "still being recorded")
        footage.release(id, now: time(0))
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertNil(footage.next(now: .distantFuture))

        footage.add([.file(files[2])], to: id, now: time(0))
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        footage.add([.file(files[1])], to: id, now: time(0))
        XCTAssertEqual(footage.condition(of: id), .complete)
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names(Array(files[..<3])))
    }

    func testALateSegmentThatComesWhileTheRestIsBeingSavedIsSavedAfterwards() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        let late = files[1].lastPathComponent
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        footage.approveIncomplete()
        let first = try XCTUnwrap(footage.next(now: time(0)))
        footage.add([.file(files[1])], to: id, now: time(0))
        try footage.saved(first.files, of: first, unreadable: nil, now: time(0))

        let second = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(second.id, id)
        XCTAssertEqual(names(second.files), [late], "and not the first one again")
        try footage.saved(second.files, of: second, unreadable: nil, now: time(0))
        XCTAssertEqual(try contents(of: protected), [])
    }

    func testALateSegmentIsNotHeldBackByADamagedOne() throws {
        var footage = makeFootage()
        let files = try writeSegments(3)
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .file(files[1]), .awaited(files[2])], metadata: metadata(), location: nil, now: time(0)
        ))
        footage.approveIncomplete()
        let first = try XCTUnwrap(footage.next(now: time(0)))
        footage.add([.file(files[2])], to: id, now: time(0))
        try footage.saved([first.files[0]], of: first, unreadable: "damaged", now: time(0))
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names(Array(files[1...])))
    }

    func testAClipSavedWithoutALateSegmentKeepsWaitingForIt() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        footage.approveIncomplete()
        let first = try XCTUnwrap(footage.next(now: time(0)))
        try footage.saved(first.files, of: first, unreadable: nil, now: time(0))
        XCTAssertNil(footage.next(now: .distantFuture), "there is nothing in it")
        XCTAssertEqual(footage.incompleteClips, 1)

        XCTAssertTrue(footage.add([.file(files[1])], to: id, now: time(0)))
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names([files[1]]))
    }

    func testAFailedWriterLeavesAnIncompleteClip() throws {
        var footage = makeFootage()
        let files = try writeSegments(2)
        let id = try XCTUnwrap(footage.protect(
            [.awaited(recording("seg_impact.mov"))], metadata: metadata(), location: nil, isOpen: true, now: time(0)
        ))
        // Nothing is in the clip now, but it must remember what it lost.
        footage.add([.lost("seg_impact.mov")], to: id, now: time(0))
        footage.add([.file(files[0]), .awaited(recording("seg_empty.mov"))], to: id, now: time(0))
        footage.add([.empty("seg_empty.mov")], to: id, now: time(0))
        footage.release(id, now: time(0))
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertEqual(try reloaded(id).missingFiles, ["seg_impact.mov"])

        let empty = try XCTUnwrap(footage.protect(
            [.file(files[1]), .awaited(recording("seg_empty.mov"))],
            metadata: metadata(startingAt: 60), location: nil, now: time(0)
        ))
        footage.add([.empty("seg_empty.mov")], to: empty, now: time(0))
        XCTAssertEqual(footage.condition(of: empty), .complete, "nothing was recorded, so nothing is missing")
    }

    func testAClipOfWhichNothingCameIsDropped() throws {
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.awaited(recording("seg_a.mov"))], metadata: metadata(), location: nil, isOpen: true, now: time(0)
        ))
        footage.add([.empty("seg_a.mov")], to: id, now: time(0))
        footage.release(id, now: time(0))
        XCTAssertNil(footage.condition(of: id))
        XCTAssertFalse(footage.add([.empty("seg_a.mov")], to: id, now: time(0)))
        XCTAssertEqual(try contents(of: protected), [])
    }

    /// The only segment was recorded, but its file is gone when the writer reports it; or the writer failed.
    func testAClipWhoseOnlySegmentIsLostIsKept() throws {
        let name = "seg_a.mov"
        for (part, comesAfterRelease) in [
            (ClipPart.file(recording(name)), false), (.file(recording(name)), true), (.lost(name), false), (.lost(name), true)
        ] {
            var footage = makeFootage()
            let id = try XCTUnwrap(footage.protect(
                [.awaited(recording(name))], metadata: metadata(), location: nil, isOpen: true, now: time(0)
            ))
            if comesAfterRelease { footage.release(id, now: time(0)) }
            footage.add([part], to: id, now: time(0))
            if !comesAfterRelease { footage.release(id, now: time(0)) }

            for _ in 1...3 {
                XCTAssertEqual(footage.condition(of: id), .incomplete)
                XCTAssertEqual(footage.incompleteClips, 1)
                XCTAssertEqual(footage.savableIncompleteClips, 0)
                XCTAssertEqual(footage.waitingClips, 0)
                XCTAssertEqual(try reloaded(id).missingFiles, [name])
                footage.approveIncomplete()
                XCTAssertNil(footage.next(now: .distantFuture), "there is nothing to save")
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
            }
            try footage.discardIncomplete(now: time(0))
            XCTAssertNil(footage.condition(of: id))
            XCTAssertEqual(try contents(of: protected), [])
        }
    }

    func testASegmentThatGoesMissingAfterTheRestWasSavedIsStillReported() throws {
        for isExporting in [true, false] {
            var footage = makeFootage()
            let files = try writeSegments(2)
            let id = try XCTUnwrap(footage.protect(
                [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
            ))
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            try FileManager.default.removeItem(at: files[1])
            if isExporting { footage.add([.file(files[1])], to: id, now: time(0)) }
            try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
            if !isExporting { footage.add([.file(files[1])], to: id, now: time(0)) }
            for _ in 1...2 {
                XCTAssertEqual(footage.incompleteClips, 1)
                XCTAssertEqual(try reloaded(id).missingFiles, names([files[1]]))
                footage = makeFootage()
            }
            try footage.discardIncomplete(now: time(0))
        }
    }

    func testAClipIsDoneWhenAllThatIsLeftOfItIsSaved() throws {
        var footage = makeFootage()
        let files = try writeSegments(1)
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .lost("seg_gone.mov")], metadata: metadata(), location: nil, now: time(0)
        ))
        footage.approveIncomplete()
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
        XCTAssertNil(footage.condition(of: id), "the user knew what was missing")
        XCTAssertEqual(try contents(of: protected), [])
    }
}
