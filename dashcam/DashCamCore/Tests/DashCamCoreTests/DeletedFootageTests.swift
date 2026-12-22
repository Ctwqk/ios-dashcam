import XCTest
@testable import DashCamCore

/// Footage the user has deleted, while its files, or the list of them, cannot be changed.
final class DeletedFootageTests: FootageTestCase {
    private var tombstones: SegmentTombstones { SegmentTombstones(loopDirectory: loop, fileSystem: makeFileSystem()) }

    /// Manifests may name a segment that was deleted: earlier versions let the next clip wait for it.
    func testADeletedSegmentNeverJoinsAClipThatAsksForIt() throws {
        for isDeletable in [true, false] {
            for isPending in [true, false] {
                let files = try writeSegments(3)
                if isPending { faults.unmovable = Set(names([files[1]])) }
                var footage = makeFootage()
                let id = try XCTUnwrap(footage.protect(
                    [.file(files[0]), isPending ? .file(files[1]) : .awaited(files[1])],
                    metadata: metadata(), location: nil, now: time(0)
                ))
                faults.unmovable = []
                try tombstones.add(names([files[1]]))
                faults.undeletable = isDeletable ? [] : Set(names([files[1]]))

                for _ in 1...3 {
                    footage = makeFootage()
                    try footage.recoverSegments(from: loop, now: time(0))
                    footage.retryNow(now: time(0))
                    XCTAssertNil(footage.next(now: .distantFuture), "it lacks something")
                    XCTAssertEqual(footage.condition(of: id), .incomplete)
                    XCTAssertEqual(names(try reloaded(id).files), names([files[0]]))
                    XCTAssertEqual(try reloaded(id).missingFiles, names([files[1]]))
                    XCTAssertEqual(footage.recoveredSegments, 1, "the one that nobody has deleted")
                    XCTAssertEqual(try contents(of: loop), isDeletable ? [] : names([files[1]]))
                }
                footage.approveIncomplete()
                let clip = try XCTUnwrap(footage.next(now: time(0)))
                XCTAssertEqual(names(clip.files), names([files[0]]))
                try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
                try footage.discardRecovered(now: time(0))
                faults.undeletable = []
                XCTAssertEqual(try tombstones.purge(), [])
                XCTAssertEqual(try contents(of: loop), [])
                XCTAssertEqual(try contents(of: protected), [])
            }
        }
    }

    func testNoSegmentJoinsAClipWhileItIsUnknownWhichAreDeleted() throws {
        let files = try writeSegments(2)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        try tombstones.add(names([files[1]]))
        footage = makeFootage()
        // The clips can be read, only the list next to them cannot.
        faults.unlistable = [root.lastPathComponent]
        XCTAssertThrowsError(try footage.recoverSegments(from: loop, now: time(0)))
        XCTAssertTrue(footage.isInaccessible)
        XCTAssertEqual(names(try reloaded(id).files), names([files[0]]))
        XCTAssertEqual(footage.nextRetry, time(30))
        XCTAssertEqual(try contents(of: loop), names([files[1]]))

        faults.unlistable = []
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertFalse(footage.isInaccessible)
        XCTAssertEqual(names(try reloaded(id).files), names([files[0]]))
        XCTAssertEqual(try contents(of: loop), names([files[1]]), "the next launch deletes it")
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(try contents(of: loop), [])
    }

    /// The disk is full when the user deletes a clip whose writer is still busy, and the app is closed before that is done.
    func testAClipStaysUntilItIsOnDiskThatItsSegmentsAreDeleted() throws {
        for isRepeatedAfterRelaunch in [false, true] {
            let files = try writeSegments(2)
            var footage = makeFootage()
            let id = try XCTUnwrap(footage.protect(
                [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
            ))
            let clip = try reloaded(id)
            faults.isDiskFull = true
            XCTAssertThrowsError(try footage.discardIncomplete(now: time(0)))
            XCTAssertTrue(footage.hasUndeletedClips)
            XCTAssertEqual(footage.incompleteClips, 1, "it can be deleted another time")
            XCTAssertEqual(try reloaded(id), clip, "nothing of it is gone")
            XCTAssertEqual(try contents(of: loop), names([files[1]]))
            var other = footage
            other.approveIncomplete()
            XCTAssertFalse(other.hasUndeletedClips, "the user wants it after all")
            faults.isDiskFull = false

            if isRepeatedAfterRelaunch {
                try Data([1]).write(to: files[1])
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                XCTAssertEqual(footage.recoveredSegments, 0, "whose it is is not forgotten")
                XCTAssertEqual(names(try reloaded(id).files), names(files))
            }
            try footage.discardIncomplete(now: time(0))
            XCTAssertFalse(footage.hasUndeletedClips)
            XCTAssertNil(footage.condition(of: id))
            XCTAssertEqual(try contents(of: loop), [])
            XCTAssertEqual(try contents(of: protected), [])

            if !isRepeatedAfterRelaunch { try Data([1]).write(to: files[1]) }
            footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertEqual(footage.recoveredSegments, 0)
            XCTAssertEqual(footage.incompleteClips, 0)
            XCTAssertEqual(try contents(of: loop), [])
        }
    }

    func testAClipThatCannotBeDeletedStillGetsItsLateSegment() throws {
        let files = try writeSegments(2)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        // A directory without permission to change it: nothing in it can be deleted.
        let directory = protected.appendingPathComponent(id).path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
        try XCTSkipIf(FileManager.default.isWritableFile(atPath: directory), "root may do anything")
        XCTAssertThrowsError(try footage.discardIncomplete(now: time(0)))
        XCTAssertEqual(try tombstones.names(), [], "the clip still waits for it")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)

        try Data([1]).write(to: files[1])
        XCTAssertTrue(footage.add([.file(files[1])], to: id, now: time(0)))
        XCTAssertEqual(footage.condition(of: id), .complete)
        XCTAssertNil(footage.next(now: .distantFuture), "the user wanted to delete it")
        footage.approveUndeleted()
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names(files))
    }

    // MARK: - Clips that could not be deleted

    /// The disk was full when the user deleted the clip. When its last segment comes, there is space again.
    func testAClipThatCouldNotBeDeletedIsNotSavedByItself() throws {
        enum Way: CaseIterable { case deleted, saved, savedOnAFullDisk }
        for way in Way.allCases {
            for isRelaunched in [false, true] {
                let files = try writeSegments(2)
                var footage = makeFootage()
                let id = try XCTUnwrap(footage.protect(
                    [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
                ))
                faults.isDiskFull = true
                XCTAssertThrowsError(try footage.discardIncomplete(now: time(0)))
                faults.isDiskFull = false
                XCTAssertTrue(footage.add([.file(files[1])], to: id, now: time(0)), "it is still its segment")
                if isRelaunched {
                    footage = makeFootage()
                    try footage.recoverSegments(from: loop, now: time(0))
                }
                footage.retryNow(now: time(0))
                XCTAssertNil(footage.next(now: .distantFuture))
                XCTAssertNil(footage.nextRetry)
                XCTAssertEqual(footage.condition(of: id), .complete)
                XCTAssertTrue(footage.hasUndeletedClips)
                XCTAssertEqual([footage.undeletedClips, footage.incompleteClips, footage.waitingClips], [1, 0, 0])

                if way == .deleted {
                    try footage.discardUndeleted(now: time(0))
                } else {
                    faults.isDiskFull = way == .savedOnAFullDisk
                    footage.approveUndeleted()
                    XCTAssertFalse(footage.hasUndeletedClips, "the user wants it after all")
                    let clip = try XCTUnwrap(footage.next(now: time(0)))
                    XCTAssertEqual(names(clip.files), names(files))
                    faults.isDiskFull = false
                    try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
                }
                XCTAssertNil(footage.condition(of: id))
                XCTAssertFalse(footage.hasUndeletedClips)
                XCTAssertEqual(try contents(of: loop), [])
                XCTAssertEqual(try contents(of: protected), [])
            }
        }
    }

    /// What the user said before trying to delete the clips does not count any more.
    func testAClipThatWasToBeSavedIsNotAfterTheUserTriedToDeleteIt() throws {
        for isComplete in [true, false] {
            let files = try writeSegments(1)
            var footage = makeFootage()
            let id = try XCTUnwrap(footage.protect(
                [.file(files[0])] + (isComplete ? [] : [.lost("seg_gone.mov")]), metadata: metadata(), location: nil, now: time(0)
            ))
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            footage.failed(clip, .retryable, message: "Photos is busy", now: time(0))
            let directory = protected.appendingPathComponent(id).path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
            try XCTSkipIf(FileManager.default.isWritableFile(atPath: directory), "root may do anything")
            XCTAssertThrowsError(try footage.discardFailed(now: time(0)))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)

            footage.retryNow(now: time(0))
            XCTAssertNil(footage.next(now: .distantFuture))
            XCTAssertEqual([footage.undeletedClips, footage.incompleteClips], isComplete ? [1, 0] : [0, 1])
            // By now that is on disk, too.
            footage = makeFootage()
            XCTAssertNil(footage.next(now: .distantFuture))
            XCTAssertTrue(footage.hasUndeletedClips)
            try footage.discardUndeleted(now: time(0))
            try footage.discardIncomplete(now: time(0))
            XCTAssertEqual(try contents(of: protected), [])
        }
    }

    /// The clip cannot be deleted, and the list of deleted segments cannot be changed back at that moment.
    func testASegmentOfAClipThatCouldNotBeDeletedDoesNotStayOnTheList() throws {
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        let files = try writeSegments(2)
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        let directory = protected.appendingPathComponent(id).path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
        try XCTSkipIf(FileManager.default.isWritableFile(atPath: directory), "root may do anything")
        faults.undeletable = [SegmentTombstones.filename]
        XCTAssertThrowsError(try footage.discardIncomplete(now: time(0)))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
        XCTAssertEqual(try tombstones.names(), Set(names([files[1]])))
        footage.retryNow(now: time(0))
        faults.undeletable = []

        try Data([1]).write(to: files[1])
        XCTAssertTrue(footage.add([.file(files[1])], to: id, now: time(0)))
        XCTAssertEqual(footage.condition(of: id), .complete)
        XCTAssertNil(footage.next(now: time(0)))
        XCTAssertEqual(try tombstones.names(), [])
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveUndeleted()
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names(files))
    }

    // MARK: - Deleted segments that are in a clip already

    /// An earlier version could not delete the segment at launch, but moved it into the clip that was waiting for it.
    func testADeletedSegmentThatAnEarlierVersionMovedIntoAClipIsNotSaved() throws {
        for (isDeletable, isAwaited) in [(true, true), (true, false), (false, true), (false, false)] {
            let files = try writeSegments(2)
            let id = try makeClipOfAnEarlierVersion(files, isAwaited: isAwaited)
            let deleted = names([files[1]])
            faults.undeletable = isDeletable ? [] : Set(deleted)

            var footage = makeFootage()
            for _ in 1...2 {
                footage = makeFootage()
                try footage.recoverSegments(from: loop, now: time(0))
                footage.retryNow(now: time(0))
                XCTAssertNil(footage.next(now: .distantFuture), "it lacks something")
                XCTAssertEqual(footage.condition(of: id), .incomplete)
                XCTAssertEqual(try manifestEntry("missing", of: id), deleted)
                XCTAssertEqual(try contents(of: protected.appendingPathComponent(id)).contains(deleted[0]), !isDeletable)
                XCTAssertEqual(try tombstones.names(), isDeletable ? [] : Set(deleted), "needed as long as there is a file")
            }
            footage.approveIncomplete()
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            XCTAssertEqual(names(clip.files), names([files[0]]))
            XCTAssertEqual(clip.missingFiles, deleted)
            try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
            XCTAssertNil(footage.next(now: .distantFuture))

            faults.undeletable = []
            footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertEqual([footage.incompleteClips, footage.recoveredSegments, footage.waitingClips], [0, 0, 0])
            XCTAssertEqual(try contents(of: protected), [])
            XCTAssertEqual(try tombstones.names(), [])
        }
    }

    /// Without the list, a later launch would only know what the manifest says.
    func testADeletedSegmentStaysOnTheListUntilTheManifestSaysThatItIsMissing() throws {
        let files = try writeSegments(2)
        let id = try makeClipOfAnEarlierVersion(files, isAwaited: false)
        let deleted = names([files[1]])
        faults.isDiskFull = true
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveIncomplete()
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names([files[0]]))
        XCTAssertEqual(try manifestEntry("missing", of: id), [])
        XCTAssertEqual(try tombstones.names(), Set(deleted))

        faults.isDiskFull = false
        faults.unlistable = [id]
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(try tombstones.names(), Set(deleted), "nobody can tell what the clip has")
        faults.unlistable = []
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(try manifestEntry("missing", of: id), deleted)
        XCTAssertEqual(try tombstones.names(), [])
    }

    func testAClipIsNotSavedWhileItIsUnknownWhichSegmentsAreDeleted() throws {
        let files = try writeSegments(2)
        _ = try makeClipOfAnEarlierVersion(files, isAwaited: false)
        faults.unlistable = [root.lastPathComponent]
        var footage = makeFootage()
        XCTAssertThrowsError(try footage.recoverSegments(from: loop, now: time(0)))
        XCTAssertNil(footage.next(now: time(0)), "it looks complete, but the user may have deleted some of it")
        XCTAssertTrue(footage.isInaccessible)
        XCTAssertEqual(footage.nextRetry, time(30))
        faults.unlistable = []
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(footage.incompleteClips, 1)
        footage.approveIncomplete()
        XCTAssertEqual(footage.next(now: time(30)).map { names($0.files) }, names([files[0]]))
    }

    /// Nothing but the deleted segment is in the clip, and its manifest is lost.
    func testNothingIsLeftOfAClipWithOnlyADeletedSegment() throws {
        let files = try writeSegments(2)
        var footage = makeFootage()
        let id = try XCTUnwrap(protect([files[0]], in: &footage))
        try FileManager.default.removeItem(at: manifest(of: id))
        try tombstones.add(names([files[0]]))
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(footage.incompleteClips, 0)
        XCTAssertEqual(footage.recoveredSegments, 1, "the other one keeps nobody waiting")
        XCTAssertFalse(try contents(of: protected).contains(id))
        XCTAssertEqual(try tombstones.names(), [])
    }

    /// A clip with both files, of which the second is on the list of deleted ones.
    private func makeClipOfAnEarlierVersion(_ files: [URL], isAwaited: Bool) throws -> String {
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), isAwaited ? .awaited(files[1]) : .file(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        if isAwaited {
            let directory = protected.appendingPathComponent(id)
            try FileManager.default.moveItem(at: files[1], to: directory.appendingPathComponent(files[1].lastPathComponent))
        }
        try tombstones.add(names([files[1]]))
        return id
    }

    private func manifestEntry(_ key: String, of id: String) throws -> [String] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest(of: id))) as? [String: Any]
        return try XCTUnwrap(json?[key] as? [String])
    }
}
