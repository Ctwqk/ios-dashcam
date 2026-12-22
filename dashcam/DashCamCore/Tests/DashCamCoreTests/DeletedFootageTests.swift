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
        XCTAssertEqual(footage.next(now: time(0)).map { names($0.files) }, names(files))
    }
}
