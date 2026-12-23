import XCTest
@testable import DashCamCore

/// After a relaunch, the list of deleted segments, the clips and their manifests can be read again one after the other, or
/// not any more. Nothing is saved before it is certain what belongs to a clip.
final class LateRecoveryTests: FootageTestCase {
    // MARK: - The list of deleted segments

    /// The clip could be read at launch, with the deleted segment in it, but not since. The list is back first.
    func testADeletedSegmentIsNotSavedWhenTheListIsBackBeforeTheClip() throws {
        for isAwaited in [false, true] {
            for isRequested in [false, true] {
                let files = try writeSegments(2)
                let id = try makeClipOfAnEarlierVersion(files, isAwaited: isAwaited)
                var footage = makeFootage()
                faults.unlistable = [root.lastPathComponent, id]
                XCTAssertThrowsError(try footage.recoverSegments(from: loop, now: time(0)))
                XCTAssertNil(footage.next(now: time(0)))

                faults.unlistable = [id]
                for now in [30.0, 90] {
                    if isRequested {
                        footage.approveIncomplete()
                        footage.retryNow(now: time(now))
                    }
                    XCTAssertNil(footage.next(now: time(now)), "what is known of the clip is from before the list")
                    XCTAssertTrue(footage.isInaccessible)
                    XCTAssertNotNil(footage.nextRetry)
                }

                faults.unlistable = []
                let clip = footage.next(now: time(1000))
                XCTAssertEqual(clip.map { names($0.files) }, isRequested ? names([files[0]]) : nil)
                XCTAssertFalse(footage.isInaccessible)
                XCTAssertEqual(footage.condition(of: id), .incomplete)
                XCTAssertEqual(try manifestEntry("missing", of: id), names([files[1]]))
                XCTAssertEqual(names(try reloaded(id).files), names([files[0]]))
                try footage.discardIncomplete(now: time(1000))
                try FileManager.default.removeItem(at: root)
                try FileManager.default.createDirectory(at: loop, withIntermediateDirectories: true)
            }
        }
    }

    /// The clip was in order already when Photos rejected it.
    func testAClipOfAnEarlierSessionIsNotSavedAgainWhileTheListCannotBeRead() throws {
        for isDamaged in [false, true] {
            for isRequested in [false, true] {
                var footage = makeFootage()
                let id = try XCTUnwrap(protect(try writeSegments(1), in: &footage))
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                let clip = try XCTUnwrap(footage.next(now: time(0)))
                XCTAssertEqual(clip.id, id)
                footage.failed(clip, .retryable, message: "Photos is busy", now: time(0))

                if isDamaged { try Data("{".utf8).write(to: list) } else { faults.unlistable = [root.lastPathComponent] }
                if isRequested { footage.retryNow(now: time(30)) }
                XCTAssertNil(footage.next(now: time(30)))
                XCTAssertTrue(footage.isInaccessible)
                XCTAssertEqual(footage.nextRetry, time(60))

                // What was recorded since cannot have anything in it that was deleted before.
                let new = protect(try writeSegments(1), in: &footage, startingAt: 60)
                let other = try XCTUnwrap(footage.next(now: time(31)))
                XCTAssertEqual(other.id, new)
                try footage.saved(other.files, of: other, unreadable: nil, now: time(31))
                XCTAssertNil(footage.next(now: time(31)))

                if isDamaged { try FileManager.default.removeItem(at: list) } else { faults.unlistable = [] }
                XCTAssertEqual(footage.next(now: time(60))?.id, id)
                XCTAssertFalse(footage.isInaccessible)
                try FileManager.default.removeItem(at: protected)
            }
        }
    }

    /// The list is there, but nobody can tell what was on it.
    func testNoClipOfAnEarlierSessionIsSavedWhileTheListIsDamaged() throws {
        let files = try writeSegments(4)
        let id = try makeClipOfAnEarlierVersion(Array(files[..<2]), isAwaited: false)
        try Data("{".utf8).write(to: list)
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveIncomplete()
        footage.retryNow(now: time(0))
        XCTAssertNil(footage.next(now: time(0)), "it looks complete, but the user may have deleted some of it")
        XCTAssertTrue(footage.isInaccessible)
        XCTAssertNotNil(footage.nextRetry)
        XCTAssertEqual(names(try reloaded(id).files), names(Array(files[..<2])), "nothing is lost")
        XCTAssertEqual(try contents(of: loop), names(Array(files[2...])))
        XCTAssertEqual(try Data(contentsOf: list), Data("{".utf8))

        let new = recording("seg_new.mov")
        try Data([1]).write(to: new)
        XCTAssertNotNil(protect([new], in: &footage))
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(names(clip.files), names([new]), "a clip of this session is not affected")
        try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
        XCTAssertNil(footage.next(now: time(0)))

        try JSONEncoder().encode(names([files[1], files[3]])).write(to: list)
        XCTAssertNil(footage.next(now: time(1000)))
        XCTAssertFalse(footage.isInaccessible)
        XCTAssertEqual(footage.condition(of: id), .incomplete)
        XCTAssertEqual(try manifestEntry("missing", of: id), names([files[1]]))
        XCTAssertEqual(footage.recoveredSegments, 1)
        XCTAssertEqual(try contents(of: loop), names([files[3]]), "the next launch deletes it")
        footage.approveIncomplete()
        XCTAssertEqual(footage.next(now: time(1000)).map { names($0.files) }, names([files[0]]))
    }

    /// With a damaged list, everything that is left is offered. Deleted segments go once it is known which they are.
    func testRecoveredFootageIsSavedWithoutTheDeletedSegments() throws {
        for count in [2, 1] {
            let files = try writeSegments(count)
            try Data("{".utf8).write(to: list)
            var footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertEqual(footage.recoveredSegments, count)
            footage.approveRecovered()
            XCTAssertNil(footage.next(now: time(0)))

            try JSONEncoder().encode(names([files[0]])).write(to: list)
            let clip = footage.next(now: time(1000))
            XCTAssertEqual(clip.map { names($0.files) }, count == 1 ? nil : names([files[1]]))
            XCTAssertEqual(footage.incompleteClips, 0, "nobody misses what was deleted")
            if let clip { try footage.saved(clip.files, of: clip, unreadable: nil, now: time(1000)) }
            XCTAssertEqual(try contents(of: protected), [])
            footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertEqual(try tombstones.names(), [])
        }
    }

    /// The deleted segment is in a clip whose manifest is damaged, so nothing can be written down there.
    func testADeletedSegmentStaysOnTheListAsLongAsADamagedManifestMayNameIt() throws {
        enum Way: CaseIterable { case repaired, repairedBeforeLaunch, deleted }
        for way in Way.allCases {
            for isAwaited in [false, true] {
                let files = try writeSegments(2)
                let deleted = names([files[1]])
                let id = try makeClipOfAnEarlierVersion(files, isAwaited: isAwaited)
                let manifest = try Data(contentsOf: manifest(of: id))
                try damageManifest(of: id, "{")
                var footage = makeFootage()
                for _ in 1...2 {
                    footage = makeFootage()
                    try footage.recoverSegments(from: loop, now: time(0))
                    XCTAssertFalse(try contents(of: protected.appendingPathComponent(id)).contains(deleted[0]))
                    XCTAssertEqual(try tombstones.names(), Set(deleted), "the manifest may be back one day")
                }

                if way == .deleted {
                    try footage.discardIncomplete(now: time(0))
                } else {
                    try manifest.write(to: self.manifest(of: id))
                    if way == .repairedBeforeLaunch {
                        footage = makeFootage()
                        try footage.recoverSegments(from: loop, now: time(0))
                    }
                    XCTAssertNil(footage.next(now: time(0)))
                    XCTAssertEqual(footage.condition(of: id), .incomplete)
                    XCTAssertEqual(try manifestEntry("missing", of: id), deleted)
                }

                // Now the list is not needed any more.
                for _ in 1...2 {
                    footage = makeFootage()
                    try footage.recoverSegments(from: loop, now: time(0))
                    XCTAssertEqual(try tombstones.names(), [])
                    XCTAssertEqual([footage.incompleteClips, footage.recoveredSegments], way == .deleted ? [0, 0] : [1, 0])
                    XCTAssertNil(footage.next(now: .distantFuture))
                }
                if way != .deleted { XCTAssertEqual(try reloaded(id).missingFiles, deleted) }
                try footage.discardIncomplete(now: time(0))
                XCTAssertEqual(try contents(of: protected), [])
            }
        }
    }

    // MARK: - Manifests

    /// Another clip cannot be read, and is not tried again before 30 seconds are over.
    func testAClipGetsItsSegmentsAtOnceWhileAnotherOneCannotBeRead() throws {
        for isAwaited in [false, true] {
            for isApproved in [true, false] {
                let files = try writeSegments(5)
                var footage = makeFootage()
                let other = try XCTUnwrap(protect([files[3]], in: &footage, startingAt: 180))
                let (id, manifest) = try makeClip(Array(files[..<3]), isAwaited: isAwaited)
                try damageManifest(of: id, "{")
                faults.unlistable = [other]
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                XCTAssertNil(footage.next(now: time(0)))
                XCTAssertEqual(footage.nextRetry, time(30))

                try manifest.write(to: self.manifest(of: id))
                if isApproved { footage.approveIncomplete() }
                footage.failed(try reloaded(other), .retryable, message: "", now: time(10)) // reads the clips again
                XCTAssertEqual(footage.nextRetry, .distantPast)
                let clip = footage.next(now: time(10))
                XCTAssertEqual(clip.map { names($0.files) }, isAwaited && !isApproved ? nil : names(Array(files[..<3])))
                XCTAssertEqual(footage.condition(of: id), isAwaited ? .incomplete : .complete)
                XCTAssertTrue(footage.isInaccessible)
                XCTAssertEqual(footage.nextRetry, time(30), "the other one does not have to wait longer for that")
                XCTAssertEqual(try contents(of: loop), names([files[4]]), "it may belong to the other one")
                XCTAssertEqual(footage.recoveredSegments, 0)

                faults.unlistable = []
                if let clip { try footage.saved(clip.files, of: clip, unreadable: nil, now: time(20)) }
                XCTAssertEqual(footage.next(now: time(30))?.id, other)
                XCTAssertEqual(footage.recoveredSegments, 1)
                try FileManager.default.removeItem(at: protected)
            }
        }
    }

    /// Something else has deleted the file, but it is in Photos.
    func testAFileThatIsGoneBeforeItWasSavedIsNotMissing() throws {
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(try writeSegments(1), in: &footage))
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        try FileManager.default.removeItem(at: clip.files[0])
        footage.retryNow(now: time(0))
        try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
        XCTAssertNil(footage.condition(of: id))
        XCTAssertEqual(footage.incompleteClips, 0)
        XCTAssertEqual(try contents(of: protected), [])
    }

    /// Photos takes its time. Meanwhile the manifest is back, and names a segment that was not offered.
    func testAManifestThatIsBackWhileTheClipIsSavedIsNotOverwritten() throws {
        enum Way: CaseIterable { case readable, readAlready, unreadable, listUnreadable }
        for way in Way.allCases {
            for isAwaited in [false, true] {
                let files = try writeSegments(3)
                let (id, manifest) = try makeClip(Array(files[..<2]), isAwaited: isAwaited)
                try damageManifest(of: id, "{")
                var footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                footage.approveIncomplete()
                let clip = try XCTUnwrap(footage.next(now: time(0)))
                XCTAssertEqual(names(clip.files), names([files[0]]))

                try manifest.write(to: self.manifest(of: id))
                switch way {
                case .readable: break
                case .readAlready: footage.retryNow(now: time(0))
                case .unreadable: faults.unlistable = [id]
                case .listUnreadable:
                    faults.unlistable = [root.lastPathComponent]
                    footage.retryNow(now: time(0))
                }
                let saving = Result { try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)) }
                if way == .unreadable {
                    XCTAssertThrowsError(try saving.get())
                    XCTAssertEqual(try Data(contentsOf: self.manifest(of: id)), manifest, "it may be back")
                } else {
                    try saving.get()
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: clip.files[0].path))
                if way == .unreadable || way == .listUnreadable {
                    XCTAssertEqual(footage.recoveredSegments, 0)
                    XCTAssertEqual(try contents(of: loop), names(Array(files[1...])))
                    XCTAssertNil(footage.next(now: time(0)))
                }

                faults.unlistable = []
                var rest = footage.next(now: time(100))
                if isAwaited {
                    XCTAssertNil(rest, "what the user said was about the first one")
                    XCTAssertEqual(footage.incompleteClips, 1)
                    footage.approveIncomplete()
                    rest = footage.next(now: time(100))
                }
                XCTAssertEqual(rest?.id, id)
                XCTAssertEqual(rest.map { names($0.files) }, names([files[1]]))
                XCTAssertEqual(footage.recoveredSegments, 1, "only the one that belongs to nobody")
                XCTAssertEqual(try reloaded(id).savedFiles, names([files[0]]))
                try footage.saved(try XCTUnwrap(rest).files, of: try XCTUnwrap(rest), unreadable: nil, now: time(100))
                try footage.discardRecovered(now: time(100))
                XCTAssertEqual(try contents(of: protected), [])
                XCTAssertEqual(try contents(of: loop), [])
            }
        }
    }
}
