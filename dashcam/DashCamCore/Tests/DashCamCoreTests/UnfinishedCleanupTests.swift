import XCTest
@testable import DashCamCore

/// Clips of which something is saved, but that could be neither cleared away nor written down. Their lost manifests also name a
/// segment that is still in the loop's directory, and a deleted one.
final class UnfinishedCleanupTests: FootageTestCase {
    // MARK: - After a relaunch

    /// What keeps the directory from being removed.
    private enum Obstacle: CaseIterable { case hiddenFile, permission }
    private enum End: CaseIterable { case repaired, removed, retried, discarded }

    /// Nothing is left of the clip but its directory.
    func testADirectoryThatCannotBeRemovedIsStillAClipAfterARelaunch() throws {
        for (damage, obstacle) in [("{", Obstacle.hiddenFile), (nil, .hiddenFile), ("{", .permission), (nil, .permission)] {
            for (end, isDiskFull) in End.allCases.flatMap({ [($0, true), ($0, false)] }) {
                let files = try writeSegments(3)
                let (id, manifest) = try makeClip(files, unmoved: Array(files[1...2]), damage: damage, deleted: [files[1]])
                let directory = protected.appendingPathComponent(id)
                var footage = makeFootage()
                let clip = try approvedClip(in: &footage)
                try block(directory, obstacle)
                faults.isDiskFull = true
                XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
                XCTAssertEqual(try contents(of: directory), obstacle == .hiddenFile ? [".hidden"] : [])

                faults.isDiskFull = isDiskFull
                for now in [10.0, 20] {
                    footage = makeFootage()
                    try footage.recoverSegments(from: loop, now: time(now))
                    try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]], now: now)
                    XCTAssertEqual([footage.incompleteClips, footage.savableIncompleteClips], [1, 0], "the user can delete it")
                    XCTAssertEqual(footage.nextRetry, time(now + 30))
                }
                try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]], now: 50)
                XCTAssertEqual(footage.nextRetry, time(110), "the delay grows")

                try unblock(directory, obstacle)
                if end == .repaired {
                    try manifest.write(to: self.manifest(of: id))
                    try checkRepaired(&footage, id, files)
                } else {
                    try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]], now: 109)
                    switch end {
                    case .retried: footage.retryNow(now: time(109))
                    case .discarded: try footage.discardIncomplete(now: time(109))
                    default: XCTAssertNil(footage.next(now: time(110)))
                    }
                    try checkReleased(&footage, id)
                }
                try cleanUp()
            }
        }
    }

    /// The manifest is back at once, long before the next attempt to remove the directory.
    private func checkRepaired(_ footage: inout ProtectedFootage, _ id: String, _ files: [URL]) throws {
        faults.isDiskFull = false
        XCTAssertNil(footage.next(now: time(51)))
        XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [0, 1])
        XCTAssertEqual(names(try reloaded(id).files), names([files[2]]))
        XCTAssertEqual(try contents(of: loop), [])
        XCTAssertNil(footage.nextRetry)
        footage.approveIncomplete()
        XCTAssertEqual(footage.next(now: time(51)).map { names($0.files) }, names([files[2]]))
    }

    private func checkReleased(_ footage: inout ProtectedFootage, _ id: String) throws {
        XCTAssertNil(footage.condition(of: id))
        XCTAssertFalse(try contents(of: protected).contains(id))
        XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
        faults.isDiskFull = false
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(200))
        XCTAssertEqual(footage.recoveredSegments, 1)
        XCTAssertEqual(try tombstones.names(), [], "no manifest can name it any more")
    }

    private func block(_ directory: URL, _ obstacle: Obstacle) throws {
        switch obstacle {
        case .hiddenFile: try Data().write(to: directory.appendingPathComponent(".hidden"))
        case .permission: try setPermissions(0o555)
        }
    }

    private func unblock(_ directory: URL, _ obstacle: Obstacle) throws {
        switch obstacle {
        case .hiddenFile: try FileManager.default.removeItem(at: directory.appendingPathComponent(".hidden"))
        case .permission: try setPermissions(0o755)
        }
    }

    private func setPermissions(_ permissions: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: protected.path)
    }

    /// There is something in the directory after all, so it is a clip like any other without a manifest.
    func testFootageThatTurnsUpInAnEmptyDirectoryIsForTheUserToDecideAbout() throws {
        let files = try writeSegments(2)
        let directory = protected.appendingPathComponent("dashcam_collision_20260319_142355")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try block(directory, .hiddenFile)
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips, footage.savableIncompleteClips], [0, 1, 0])

        try FileManager.default.moveItem(at: files[0], to: directory.appendingPathComponent(files[0].lastPathComponent))
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual([footage.recoveredSegments, footage.savableIncompleteClips], [0, 1])
        XCTAssertNil(footage.nextRetry, "there is no guess about what else belongs to it")
        XCTAssertEqual(try contents(of: directory), [".hidden"] + names([files[0]]))
        footage.approveIncomplete()
        let clip = try XCTUnwrap(footage.next(now: time(30)))
        try footage.saved(clip.files, of: clip, unreadable: nil, now: time(30))
        XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
    }

    /// What a manifest says is not lost just because the directory cannot be removed.
    func testAClipThatIsOverStaysOverAlthoughItsDirectoryCannotBeRemoved() throws {
        for (obstacle, isDiskFull) in [(Obstacle.hiddenFile, false), (.hiddenFile, true), (.permission, false)] {
            let files = try writeSegments(2)
            var footage = makeFootage()
            let id = try XCTUnwrap(protect([files[0]], in: &footage))
            let directory = protected.appendingPathComponent(id)
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            try block(directory, obstacle)
            try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
            XCTAssertNil(footage.nextRetry)

            faults.isDiskFull = isDiskFull
            for _ in 1...2 {
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                XCTAssertNil(footage.condition(of: id))
                XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
                XCTAssertTrue(FileManager.default.fileExists(atPath: manifest(of: id).path))
            }
            try unblock(directory, obstacle)
            makeFileSystemStore().prepare()
            XCTAssertFalse(try contents(of: protected).contains(id))
            try cleanUp()
        }
    }

    /// A whole clip is saved while the disk is full. It lacked nothing, so nothing waits for it, but the next launch has to know.
    func testAWholeClipIsWrittenDownAsSavedOnceThatIsPossible() throws {
        let files = try writeSegments(2)
        var footage = makeFootage()
        let id = try XCTUnwrap(protect([files[0]], in: &footage))
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        try block(protected.appendingPathComponent(id), .hiddenFile)
        faults.isDiskFull = true
        XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
        XCTAssertEqual([footage.waitingClips, footage.incompleteClips], [0, 0])
        XCTAssertEqual(footage.nextRetry, time(30))
        faults.isDiskFull = false
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertNil(footage.nextRetry)
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(40))
        XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
    }

    /// Its only segment was never recorded, so nothing is missing. The next launch has to know that, too.
    func testAClipThatTurnsOutToBeEmptyIsOver() throws {
        let files = try writeSegments(1)
        var footage = makeFootage()
        let awaited = recording("seg_late.mov")
        let id = try XCTUnwrap(footage.protect([.awaited(awaited)], metadata: metadata(), location: nil, now: time(0)))
        try block(protected.appendingPathComponent(id), .hiddenFile)
        XCTAssertTrue(footage.add([.empty("seg_late.mov")], to: id, now: time(0)))
        for _ in 1...2 {
            XCTAssertNil(footage.condition(of: id))
            XCTAssertNil(footage.nextRetry)
            footage = makeFootage()
        }
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [files.count, 0])
    }

    func testAClipThatCannotBeWrittenDownLeavesNoDirectoryBehind() throws {
        faults.isDiskFull = true
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(try writeSegments(2), in: &footage))
        XCTAssertEqual(footage.condition(of: id), .retrying)
        XCTAssertEqual(try contents(of: protected), [])
        faults.isDiskFull = false
        XCTAssertEqual(footage.next(now: time(30))?.files.count, 2)
    }

    private func makeFileSystemStore() -> ProtectedClipStore {
        ProtectedClipStore(directory: protected, fileSystem: makeFileSystem())
    }
}

// MARK: - The delay before the next attempt

extension UnfinishedCleanupTests {
    /// What else happens before the clip is due.
    private enum Event: CaseIterable { case deletion, otherManifest, otherIsDue }

    func testADeletionDoesNotMakeAClipDueSooner() throws { try waitForTheFirstClip(.deletion) }
    func testTheManifestOfAnotherClipDoesNotMakeAClipDueSooner() throws { try waitForTheFirstClip(.otherManifest) }
    func testAnotherClipThatIsDueDoesNotMakeAClipDueSooner() throws { try waitForTheFirstClip(.otherIsDue) }

    /// The clip could have been cleared away right after the first attempt. Its manifest may come back until it is due.
    private func waitForTheFirstClip(_ event: Event) throws {
        for damage in ["{", nil] {
            let start = event == .otherIsDue ? 29.0 : 0
            var clips = try saveTwo(damage: damage, event, at: start)
            switch event {
            case .deletion:
                clips.deleted.append(recording("seg_late.mov"))
                try tombstones.add(["seg_late.mov"])
            case .otherManifest: try clips.other.manifest.write(to: manifest(of: clips.other.id))
            case .otherIsDue: XCTAssertEqual(clips.footage.nextRetry, time(30))
            }

            for now in [start + 1, start + 29] {
                try assertIsUntouched(&clips, damage, now: now)
                clips.footage.retryNow(now: time(now), isRequested: false)
                try assertIsUntouched(&clips, damage, now: now)
            }
            if event == .otherIsDue {
                XCTAssertNil(clips.footage.condition(of: clips.other.id), "that one was due")
                XCTAssertEqual(clips.footage.nextRetry, time(59))
            }
            _ = clips.footage.next(now: time(start + 30))
            XCTAssertNil(clips.footage.condition(of: clips.id))
            XCTAssertFalse(try contents(of: protected).contains(clips.id))
            if event == .otherIsDue { XCTAssertEqual(clips.footage.recoveredSegments, 1) }
            try cleanUp()
        }
    }

    /// The first clip fails again when it is due. That does not postpone the second one.
    func testEachClipHasItsOwnDelay() throws {
        let clips = try saveTwo(damage: "{", .otherIsDue, at: 29)
        var footage = clips.footage
        faults.isDiskFull = true
        faults.undeletable = [ProtectedClipStore.manifestName]
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(footage.nextRetry, time(59))
        XCTAssertNil(footage.next(now: time(59)))
        XCTAssertEqual(footage.nextRetry, time(90))
        (faults.isDiskFull, faults.undeletable) = (false, [])
        XCTAssertNil(footage.next(now: time(90)))
        XCTAssertNil(footage.condition(of: clips.other.id))
        XCTAssertEqual(footage.recoveredSegments, 0)
        XCTAssertEqual(footage.nextRetry, time(119))
        XCTAssertNil(footage.next(now: time(119)))
        XCTAssertEqual(footage.recoveredSegments, 1)
        XCTAssertNil(footage.nextRetry)
    }

    func testAManifestThatIsBackAndTheUserDoNotHaveToWait() throws {
        for event in Event.allCases {
            for isRequested in [false, true] {
                let start = event == .otherIsDue ? 29.0 : 0
                let clips = try saveTwo(damage: "{", event, at: start)
                var footage = clips.footage
                if isRequested {
                    footage.retryNow(now: time(start + 0.5))
                    XCTAssertNil(footage.condition(of: clips.id))
                    XCTAssertFalse(try contents(of: protected).contains(clips.id))
                } else {
                    try clips.manifest.write(to: manifest(of: clips.id))
                    _ = footage.next(now: time(start + 0.5))
                    XCTAssertEqual(footage.condition(of: clips.id), .incomplete, "it lacks the deleted one")
                    XCTAssertEqual(names(try reloaded(clips.id).files), names([clips.file]))
                    XCTAssertFalse(try contents(of: loop).contains(clips.file.lastPathComponent))
                    XCTAssertEqual(footage.recoveredSegments, 0)
                }
                try cleanUp()
            }
        }
    }

    /// The user asks in vain. Nothing is postponed by that.
    func testAnAttemptOfTheUserDoesNotPostponeTheNextOne() throws {
        var footage = try saveTwo(damage: "{", .deletion, at: 0).footage
        faults.isDiskFull = true
        faults.undeletable = [ProtectedClipStore.manifestName]
        footage.retryNow(now: time(10))
        XCTAssertEqual(footage.nextRetry, time(30))
    }

    /// All that keeps the directory there is a deleted segment, which can be deleted when the list changes.
    func testDeletingWhatIsLeftDoesNotClearAwayAClipSooner() throws {
        let files = try writeSegments(4)
        let deleted = [files[1], files[3]]
        let (id, _) = try makeClip(files, unmoved: Array(files[1...2]), damage: nil, deleted: deleted)
        faults.undeletable = Set(names([files[3]]))
        var footage = makeFootage()
        let clip = try approvedClip(in: &footage)
        faults.isDiskFull = true
        XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
        (faults.isDiskFull, faults.undeletable) = (false, [])
        try tombstones.add(["seg_late.mov"])
        for now in [1.0, 29] {
            try assertNothingIsLetGo(&footage, files[2], deleted: deleted + [recording("seg_late.mov")], now: now)
            XCTAssertTrue(try contents(of: protected).contains(id))
        }
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertFalse(try contents(of: protected).contains(id))
        XCTAssertEqual(footage.recoveredSegments, 1)
    }

    /// The rest of the clip is saved before what was saved first could be written down.
    func testSavingTheRestDoesNotMakeAClipDueSooner() throws {
        for damage in ["{", nil] {
            let files = try writeSegments(4)
            let (id, _) = try makeClip(files, unmoved: Array(files[1...2]), damage: damage, deleted: [files[1]])
            var footage = makeFootage()
            let clip = try approvedClip(in: &footage)
            XCTAssertEqual(names(clip.files), names([files[0], files[3]]))
            faults.isDiskFull = true
            XCTAssertThrowsError(try footage.saved([clip.files[0]], of: clip, unreadable: nil, now: time(0)))
            faults.isDiskFull = false
            let rest = try XCTUnwrap(footage.next(now: time(1)))
            XCTAssertEqual(names(rest.files), names([files[3]]))
            XCTAssertThrowsError(try footage.saved(rest.files, of: rest, unreadable: nil, now: time(1)))
            XCTAssertFalse(FileManager.default.fileExists(atPath: rest.files[0].path), "it is in Photos")
            XCTAssertEqual(try? Data(contentsOf: self.manifest(of: id)), damage.map { Data($0.utf8) })
            try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]], now: 29)
            XCTAssertTrue(try contents(of: protected).contains(id))
            XCTAssertEqual(footage.nextRetry, time(30))
            XCTAssertNil(footage.next(now: time(30)))
            XCTAssertEqual(footage.recoveredSegments, 1)
            try cleanUp()
        }
    }

    // MARK: - Helpers

    private struct Saved {
        var footage: ProtectedFootage
        /// The clip to look at, its manifest, the segment it names, and what is deleted.
        var id: String
        var manifest: Data
        var file: URL
        var deleted: [URL]
        /// Another one. It is saved at 0 as well if it is to be due sooner.
        var other: (id: String, manifest: Data)
    }

    /// Saves what there is of a clip, which cannot be written down or cleared away just then, but could be right afterwards.
    private func saveTwo(damage: String?, _ event: Event, at now: TimeInterval) throws -> Saved {
        let files = try writeSegments(5)
        // The one that begins first is offered first.
        let isLast = event == .otherIsDue
        let own = isLast ? Array(files[2...4]) : Array(files[0...2])
        let others = isLast ? Array(files[0...1]) : Array(files[3...4])
        let (id, manifest) = try makeClip(own, unmoved: Array(own[1...2]), damage: damage, deleted: [own[1]])
        let other = try makeClip(others, unmoved: [], damage: "{", deleted: [])
        var footage = makeFootage()
        let first = try approvedClip(in: &footage)
        if isLast { try save(first, in: &footage, now: 0) }
        let clip = isLast ? try XCTUnwrap(footage.next(now: time(now))) : first
        XCTAssertEqual([clip.id] + names(clip.files), [id] + names([own[0]]))
        try save(clip, in: &footage, now: now)
        return Saved(footage: footage, id: id, manifest: manifest, file: own[2], deleted: [own[1]], other: other)
    }

    private func save(_ clip: ProtectedClip, in footage: inout ProtectedFootage, now: TimeInterval) throws {
        let hidden = clip.directory.appendingPathComponent(".hidden")
        (faults.isDiskFull, faults.undeletable) = (true, [ProtectedClipStore.manifestName])
        try Data().write(to: hidden)
        XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(now)))
        try FileManager.default.removeItem(at: hidden)
        (faults.isDiskFull, faults.undeletable) = (false, [])
    }

    private func assertIsUntouched(_ clips: inout Saved, _ damage: String?, now: TimeInterval, line: UInt = #line) throws {
        _ = clips.footage.next(now: time(now))
        try clips.footage.discardRecovered(now: time(now))
        XCTAssertNotNil(clips.footage.condition(of: clips.id), line: line)
        XCTAssertTrue(try contents(of: protected).contains(clips.id), line: line)
        XCTAssertEqual(try? Data(contentsOf: manifest(of: clips.id)), damage.map { Data($0.utf8) }, line: line)
        XCTAssertEqual(clips.footage.recoveredSegments, 0, line: line)
        XCTAssertTrue(try contents(of: loop).contains(clips.file.lastPathComponent), "it may belong to the clip", line: line)
        XCTAssertEqual(try tombstones.names(), Set(names(clips.deleted)), line: line)
    }
}
