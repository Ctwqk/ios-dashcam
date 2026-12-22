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

    /// The manifest is damaged at launch already. When it is back, it names a segment that is still in the loop's directory.
    func testAClipGetsItsSegmentsOnceItsManifestIsBack() throws {
        for (damage, isAwaited) in [("{", true), ("{", false), (nil, true), (nil, false)] {
            for isApproved in [false, true] {
                let files = try writeSegments(4)
                let (id, manifest) = try makeClip(Array(files[..<3]), isAwaited: isAwaited)
                try damageManifest(of: id, damage)
                var footage = makeFootage()
                XCTAssertEqual(try footage.recoverSegments(from: loop, now: time(0)), 0)
                XCTAssertNil(footage.next(now: .distantFuture))
                XCTAssertEqual(footage.recoveredSegments, 0)

                try manifest.write(to: self.manifest(of: id))
                if isApproved {
                    footage.approveIncomplete()
                } else {
                    footage.retryNow(now: time(0))
                }
                let clip = footage.next(now: time(0))
                XCTAssertEqual(clip.map { names($0.files) }, isAwaited && !isApproved ? nil : names(Array(files[..<3])))
                XCTAssertEqual(footage.condition(of: id), isAwaited ? .incomplete : .complete)
                XCTAssertEqual(names(try reloaded(id).files), names(Array(files[..<3])))
                XCTAssertEqual(try reloaded(id).awaitedFiles, isAwaited ? names([files[1]]) : [])
                XCTAssertEqual(try reloaded(id).pendingFiles, [])
                XCTAssertEqual(footage.recoveredSegments, 1, "only the one that belongs to nobody")
                XCTAssertEqual(try contents(of: loop), [])
                try footage.discardRecovered(now: time(0))
                XCTAssertEqual(try contents(of: protected), [id], "there is no other clip")
                try FileManager.default.removeItem(at: protected.appendingPathComponent(id))
            }
        }
    }

    /// The manifest comes back without the user or a retry asking for it: something else reads the clips again.
    func testNoSegmentIsTakenFromAClipWhoseManifestIsBackBeforeItIsLookedFor() throws {
        let files = try writeSegments(4)
        let (id, manifest) = try makeClip(Array(files[..<3]), isAwaited: false)
        var footage = makeFootage()
        let other = try XCTUnwrap(footage.protect([.lost("seg_gone.mov")], metadata: metadata(), location: nil, now: time(0)))
        try damageManifest(of: id, "{")
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        try manifest.write(to: self.manifest(of: id))
        footage.failed(try reloaded(other), .retryable, message: "", now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 0)
        try footage.saved([], of: try reloaded(other), unreadable: nil, now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 0)
        XCTAssertEqual(footage.nextRetry, .distantPast)
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names(Array(files[..<3])))
        XCTAssertEqual(footage.recoveredSegments, 1)
    }

    /// The manifest is from before one of the files was saved.
    func testAManifestThatIsBackDoesNotUndoWhatHappenedMeanwhile() throws {
        let files = try writeSegments(3)
        let (id, manifest) = try makeClip(files, isAwaited: false)
        try damageManifest(of: id, "{")
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveIncomplete()
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(names(clip.files), names([files[0], files[2]]))
        faults.isDiskFull = true
        XCTAssertThrowsError(try footage.saved([clip.files[0]], of: clip, unreadable: "damaged", now: time(0)))
        try Data("0".utf8).write(to: clip.files[0]) // as if it could not be deleted
        faults.isDiskFull = false

        try manifest.write(to: self.manifest(of: id))
        footage.retryNow(now: time(0))
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names([files[1], files[2]]))
        XCTAssertEqual(try reloaded(id).savedFiles, names([files[0]]))
        XCTAssertEqual(names(try reloaded(id).files), names([files[1], files[2]]), "deleted, or at least not saved again")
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
    func testSegmentsStayWhileAPartlySavedClipHasNoUsableManifest() throws {
        for (damage, isDiscarded) in [("{", false), ("{", true), (nil, false), (nil, true)] {
            let files = try writeSegments(3)
            var footage = makeFootage()
            let id = try XCTUnwrap(protect(Array(files[..<2]), in: &footage))
            try damageManifest(of: id, damage)
            footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            faults.isDiskFull = true
            XCTAssertThrowsError(try footage.saved([clip.files[0]], of: clip, unreadable: "damaged", now: time(0)))
            try Data("0".utf8).write(to: clip.files[0]) // as if it could not be deleted
            for now in [0.0, 29, 30] {
                XCTAssertNil(footage.next(now: time(now)))
                XCTAssertEqual(FileManager.default.fileExists(atPath: clip.files[0].path), now < 30, "tried again when it is due")
                XCTAssertEqual(try? Data(contentsOf: manifest(of: id)), damage.map { Data($0.utf8) })
                XCTAssertEqual([footage.unreadableSegments, footage.recoveredSegments], [1, 0])
                try footage.discardRecovered(now: time(now))
                XCTAssertEqual(try contents(of: loop), names([files[2]]), "it may belong to the clip")
            }

            faults.isDiskFull = false
            if isDiscarded {
                try footage.discardUnreadable(now: time(30))
                XCTAssertNil(footage.condition(of: id))
            } else {
                XCTAssertEqual(footage.nextRetry, time(90), "the delay grows")
                XCTAssertNil(footage.next(now: time(90)))
                XCTAssertEqual(try reloaded(id).savedFiles, names([files[0]]))
                XCTAssertEqual(footage.unreadableSegments, 1)
                XCTAssertNil(footage.nextRetry)
            }
            XCTAssertEqual(footage.recoveredSegments, 1)
            XCTAssertEqual(try contents(of: loop), [])
            try FileManager.default.removeItem(at: protected)
        }
    }

    /// The clip's directory is gone when the first of two files is saved, so no manifest can come back.
    func testSegmentsAreFreeOnceTheDirectoryOfASavedClipIsGone() throws {
        let files = try writeSegments(3)
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(Array(files[..<2]), in: &footage))
        try damageManifest(of: id, "{")
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveIncomplete()
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        try FileManager.default.removeItem(at: clip.directory)
        try footage.saved([clip.files[0]], of: clip, unreadable: nil, now: time(0))
        XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 1], "the user is told that one is missing")
        XCTAssertNil(footage.nextRetry)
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
}

// MARK: - Clips of which nobody can tell whether anything is left

/// Of each clip one segment is saved while it has no usable manifest. Its manifest also names one that is still in the loop's
/// directory, and a deleted one. Neither may be let go before there is a manifest again, or the clip's directory is gone.
extension DamagedManifestTests {
    private enum Way: CaseIterable { case repaired, writable, relaunched }

    /// The store cannot be entered while the saved segment is to be deleted, but right afterwards it can.
    func testADirectoryThatCannotBeLookedAtIsNotGone() throws {
        for way in Way.allCases {
            for (damage, hasStuck) in [("{", false), ("{", true), (nil, false), (nil, true)] {
                let files = try writeSegments(hasStuck ? 4 : 3)
                let stuck = hasStuck ? [files[3]] : []
                let deleted = [files[1]] + stuck
                let clipOnDisk = try makeClip(files, unmoved: Array(files[1...2]), damage: damage, deleted: deleted)
                faults.undeletable = Set(names(stuck))
                var footage = makeFootage()
                let clip = try approvedClip(in: &footage)
                XCTAssertEqual(names(clip.files), names([files[0]]))

                let path = protected.path
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
                var listings = 0
                faults.refusesToList = { name in
                    if name == "protected" { listings += 1 }
                    // The first time, it is looked at before the segment is deleted.
                    if listings == 2 { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
                    return false
                }
                XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
                faults.refusesToList = { _ in false }
                XCTAssertFalse(footage.isInaccessible)
                XCTAssertEqual(footage.nextRetry, time(30), "nobody has to ask for it")
                try assertNothingIsLetGo(&footage, files[2], deleted: deleted)
                try check(way, &footage, clipOnDisk, files[2], deleted: deleted)
            }
        }
    }

    /// The saved segment is deleted, but what else is in the directory is not, and the disk is full.
    func testADirectoryThatCannotBeClearedIsNotGone() throws {
        for way in Way.allCases {
            for (damage, isManifestStuck) in [("{", true), ("{", false), (nil, false)] {
                let files = try writeSegments(3)
                let clipOnDisk = try makeClip(files, unmoved: Array(files[1...2]), damage: damage, deleted: [files[1]])
                let directory = protected.appendingPathComponent(clipOnDisk.id)
                if isManifestStuck {
                    faults.undeletable = [ProtectedClipStore.manifestName]
                } else {
                    try Data().write(to: directory.appendingPathComponent(".hidden"))
                }
                var footage = makeFootage()
                let clip = try approvedClip(in: &footage)
                faults.isDiskFull = true
                XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
                XCTAssertEqual(try contents(of: directory), [isManifestStuck ? ProtectedClipStore.manifestName : ".hidden"])
                XCTAssertEqual(footage.nextRetry, time(30))
                for now in [0.0, 29, 30] { try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]], now: now) }
                XCTAssertEqual(footage.nextRetry, time(90), "the delay grows")
                // Without a manifest, nothing would tell the next launch of a clip.
                if way != .relaunched || isManifestStuck {
                    try check(way, &footage, clipOnDisk, files[2], deleted: [files[1]])
                }
                try cleanUp()
            }
        }
    }

    /// The disk stays full, but the directory can be removed after all, or somebody else has done that.
    func testSegmentsAreFreeOnceTheDirectoryIsGoneAfterAll() throws {
        for isGone in [false, true] {
            let files = try writeSegments(3)
            let (id, _) = try makeClip(files, unmoved: Array(files[1...2]), damage: "{", deleted: [files[1]])
            faults.undeletable = [ProtectedClipStore.manifestName]
            var footage = makeFootage()
            let clip = try approvedClip(in: &footage)
            faults.isDiskFull = true
            XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
            try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]])
            if isGone { try FileManager.default.removeItem(at: clip.directory) } else { faults.undeletable = [] }
            XCTAssertNil(footage.next(now: time(30)))
            XCTAssertNil(footage.condition(of: id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: clip.directory.path))
            XCTAssertEqual(footage.recoveredSegments, 1)
            try cleanUp()
        }
    }

    /// The saved segment cannot be deleted, but there is a manifest that says so. That proves enough.
    func testASavedSegmentThatCannotBeDeletedKeepsNothingBack() throws {
        for damage in ["{", nil] {
            let files = try writeSegments(2)
            let (id, _) = try makeClip(files, unmoved: [files[1]], damage: damage, deleted: [])
            faults.undeletable = Set(names([files[0]]))
            var footage = makeFootage()
            let clip = try approvedClip(in: &footage)
            try? footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
            XCTAssertNil(footage.condition(of: id))
            XCTAssertNil(footage.nextRetry)
            XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
            try cleanUp()
        }
    }

    private func check(
        _ way: Way, _ footage: inout ProtectedFootage, _ clip: (id: String, manifest: Data), _ file: URL, deleted: [URL]
    ) throws {
        let id = clip.id
        switch way {
        case .repaired:
            faults.isDiskFull = false
            try clip.manifest.write(to: manifest(of: id))
            XCTAssertNil(footage.next(now: time(31)))
            XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [0, 1], "it lacks deleted ones")
            XCTAssertEqual(try manifestEntry("missing", of: id).sorted(), names(deleted))
            footage.approveIncomplete()
            let rest = try XCTUnwrap(footage.next(now: time(31)))
            XCTAssertEqual([rest.id] + names(rest.files), [id] + names([file]), "and nothing is saved twice")
        case .writable:
            faults.isDiskFull = false
            XCTAssertNil(footage.next(now: time(300)))
            XCTAssertNil(footage.condition(of: id))
            XCTAssertNil(footage.nextRetry)
            XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
        case .relaunched:
            footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(300))
            try assertNothingIsLetGo(&footage, file, deleted: deleted, now: 300)
        }
        try cleanUp()
    }

    /// For the next round.
    private func cleanUp() throws {
        (faults.isDiskFull, faults.undeletable) = (false, [])
        for name in try contents(of: root) { try FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: loop, withIntermediateDirectories: true)
    }

    private func assertNothingIsLetGo(
        _ footage: inout ProtectedFootage, _ file: URL, deleted: [URL], now: TimeInterval = 0, line: UInt = #line
    ) throws {
        XCTAssertNil(footage.next(now: time(now)), line: line)
        XCTAssertEqual(footage.recoveredSegments, 0, line: line)
        try footage.discardRecovered(now: time(now))
        XCTAssertEqual(try contents(of: loop), names([file]), "it may belong to the clip", line: line)
        XCTAssertEqual(try tombstones.names(), Set(names(deleted)), "the manifest may name them", line: line)
    }

    private func approvedClip(in footage: inout ProtectedFootage) throws -> ProtectedClip {
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveIncomplete()
        return try XCTUnwrap(footage.next(now: time(0)))
    }

    private func makeClip(
        _ files: [URL], unmoved: [URL], damage: String?, deleted: [URL]
    ) throws -> (id: String, manifest: Data) {
        faults.unmovable = Set(names(unmoved))
        defer { faults.unmovable = [] }
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(files, in: &footage))
        let manifest = try Data(contentsOf: manifest(of: id))
        try damageManifest(of: id, damage)
        try tombstones.add(names(deleted))
        return (id, manifest)
    }
}
