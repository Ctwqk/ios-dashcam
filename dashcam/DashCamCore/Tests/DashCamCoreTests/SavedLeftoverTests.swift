import XCTest
@testable import DashCamCore

/// Segments that are in Photos, and that the manifest says are saved, but whose files could not be deleted then. Nothing
/// waits for them any more, but they take the space of new footage, so deleting them is tried again until it works.
final class SavedLeftoverTests: FootageTestCase {
    func testASavedSegmentThatCannotBeDeletedIsDeletedLater() throws {
        let files = try writeSegments(3)
        var footage = makeFootage()
        let saved = try saveClip(Array(files[0...1]), in: &footage, undeletable: files[1])
        XCTAssertNil(footage.next(now: time(0)), "it is in Photos, and is not saved again")
        XCTAssertEqual(footage.nextRetry, time(30))

        // The clips are read again in between: the app comes to the foreground, and another clip is saved.
        footage.retryNow(now: time(10), isRequested: false)
        protect([files[2]], in: &footage, startingAt: 120)
        let other = try XCTUnwrap(footage.next(now: time(10)))
        try footage.saved(other.files, of: other, unreadable: nil, now: time(10))
        XCTAssertEqual(try contents(of: protected), [saved.id])
        XCTAssertEqual(try contents(of: saved.directory), saved.left)
        XCTAssertEqual(footage.nextRetry, time(30))
        XCTAssertEqual([footage.waitingClips, footage.incompleteClips, footage.recoveredSegments], [0, 0, 0])

        // It still cannot be deleted when it is due, so it waits longer.
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(try contents(of: saved.directory), saved.left)
        XCTAssertEqual(footage.nextRetry, time(90))

        faults.undeletable = []
        XCTAssertNil(footage.next(now: time(89)))
        XCTAssertEqual(try contents(of: saved.directory), saved.left, "not before it is due")
        XCTAssertNil(footage.next(now: time(90)))
        XCTAssertEqual(try contents(of: protected), [], "the directory goes with the last file")
        XCTAssertNil(footage.nextRetry)
        XCTAssertNil(footage.condition(of: saved.id))
    }

    func testTheUserDoesNotHaveToWaitForIt() throws {
        var footage = makeFootage()
        let saved = try saveClip(try writeSegments(2), in: &footage, undeletable: nil)
        footage.retryNow(now: time(1))
        XCTAssertEqual(try contents(of: saved.directory), saved.left, "it still cannot be deleted")
        XCTAssertNotNil(footage.nextRetry)

        faults.undeletable = []
        footage.retryNow(now: time(2))
        XCTAssertEqual(try contents(of: protected), [])
        XCTAssertNil(footage.nextRetry)
        XCTAssertNil(footage.condition(of: saved.id))
    }

    /// Only the manifest tells the next launch that the file is no footage any more.
    func testTheNextLaunchDeletesItAsWell() throws {
        var footage = makeFootage()
        let saved = try saveClip(try writeSegments(2), in: &footage, undeletable: nil)
        faults.undeletable = []
        footage = makeFootage(now: 10)
        try footage.recoverSegments(from: loop, now: time(10))
        XCTAssertEqual(try contents(of: protected), [])
        XCTAssertNil(footage.condition(of: saved.id))
        XCTAssertEqual([footage.waitingClips, footage.incompleteClips, footage.recoveredSegments], [0, 0, 0])
        XCTAssertNil(footage.nextRetry)
    }

    /// The first part of a clip is saved, but cannot be deleted. As long as the rest is there, the clip is not over anyway.
    func testAPartThatCouldNotBeDeletedGoesWithTheRest() throws {
        let files = try writeSegments(2)
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(files, in: &footage))
        let directory = protected.appendingPathComponent(id)
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        faults.undeletable = Set(names([files[0]]))
        XCTAssertThrowsError(try footage.saved([clip.files[0]], of: clip, unreadable: nil, now: time(0)))
        let rest = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(names(rest.files), names([files[1]]), "what is saved is not offered again")

        // The rest is saved and deleted. What was saved before is still in the way.
        XCTAssertThrowsError(try footage.saved(rest.files, of: rest, unreadable: nil, now: time(0)))
        XCTAssertEqual(try contents(of: directory), [ProtectedClipStore.manifestName, files[0].lastPathComponent].sorted())
        XCTAssertNil(footage.next(now: time(0)))
        XCTAssertEqual(footage.waitingClips, 0)
        XCTAssertEqual(footage.nextRetry, time(30))

        faults.undeletable = []
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(try contents(of: protected), [])
        XCTAssertNil(footage.nextRetry)
    }

    // MARK: - While there is more of the clip

    /// The other segment cannot be played, so it stays until the user deletes it. That is no reason to keep the saved one.
    func testASavedPartIsDeletedLaterAlthoughTheRestCannotBePlayed() throws {
        let files = try writeSegments(3)
        var footage = makeFootage()
        let part = try savePart(of: Array(files[0...1]), in: &footage, unreadable: "damaged")
        XCTAssertEqual([footage.unreadableSegments, footage.waitingClips], [1, 0])
        XCTAssertNil(footage.next(now: time(0)))
        XCTAssertEqual(footage.nextRetry, time(30))

        // The clips are read again in between: the app comes to the foreground, and another clip is saved.
        footage.retryNow(now: time(10), isRequested: false)
        protect([files[2]], in: &footage, startingAt: 120)
        let other = try XCTUnwrap(footage.next(now: time(10)))
        try footage.saved(other.files, of: other, unreadable: nil, now: time(10))
        XCTAssertEqual(try contents(of: part.directory), part.left)
        XCTAssertEqual(footage.nextRetry, time(30))

        // It still cannot be deleted when it is due, so it waits longer.
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(try contents(of: part.directory), part.left)
        XCTAssertEqual(footage.nextRetry, time(90))

        faults.undeletable = []
        XCTAssertNil(footage.next(now: time(89)))
        XCTAssertEqual(try contents(of: part.directory), part.left, "not before it is due")
        XCTAssertNil(footage.next(now: time(90)))
        XCTAssertEqual(try contents(of: part.directory), part.rest, "what is not saved stays")
        XCTAssertNil(footage.nextRetry)
        XCTAssertEqual([footage.unreadableSegments, footage.waitingClips], [1, 0])

        try footage.discardUnreadable(now: time(90))
        XCTAssertEqual(try contents(of: protected), [])
    }

    func testTheUserDoesNotHaveToWaitForASavedPartEither() throws {
        var footage = makeFootage()
        let part = try savePart(of: try writeSegments(2), in: &footage, unreadable: "damaged")
        footage.retryNow(now: time(1))
        XCTAssertEqual(try contents(of: part.directory), part.left, "it still cannot be deleted")
        XCTAssertEqual(footage.nextRetry, time(30), "asking does not postpone the next attempt")

        faults.undeletable = []
        footage.retryNow(now: time(2))
        XCTAssertEqual(try contents(of: part.directory), part.rest)
        XCTAssertNil(footage.nextRetry)
        XCTAssertEqual(footage.unreadableSegments, 1)
    }

    /// The rest is still to be saved. What is saved does not have to wait for that.
    func testASavedPartIsDeletedBeforeTheRestIsSaved() throws {
        var footage = makeFootage()
        let part = try savePart(of: try writeSegments(2), in: &footage, unreadable: nil)
        XCTAssertEqual(footage.nextRetry, time(30))
        XCTAssertEqual(names(try XCTUnwrap(footage.next(now: time(29))).files), part.unsaved)
        XCTAssertEqual(try contents(of: part.directory), part.left)

        faults.undeletable = []
        let rest = try XCTUnwrap(footage.next(now: time(30)))
        XCTAssertEqual(names(rest.files), part.unsaved, "what is saved is not offered again")
        XCTAssertEqual(try contents(of: part.directory), part.rest)
        XCTAssertNil(footage.nextRetry)

        try footage.saved(rest.files, of: rest, unreadable: nil, now: time(30))
        XCTAssertEqual(try contents(of: protected), [])
        XCTAssertNil(footage.condition(of: part.id))
    }

    /// The writer of the second segment is not done, and the user wants what there is. The clip still waits for the rest.
    func testASavedPartIsDeletedWhileTheClipWaitsForASegment() throws {
        let files = try writeSegments(2)
        let late = recording(files[1].lastPathComponent)
        var footage = makeFootage()
        try FileManager.default.moveItem(at: files[1], to: root.appendingPathComponent("unfinished"))
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), .awaited(late)], metadata: metadata(), location: nil, now: time(0)
        ))
        let directory = protected.appendingPathComponent(id)
        footage.approveIncomplete()
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        XCTAssertEqual(names(clip.files), names([files[0]]))
        faults.undeletable = Set(names(clip.files))
        XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
        XCTAssertEqual(footage.nextRetry, time(30))

        faults.undeletable = []
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(try contents(of: directory), [ProtectedClipStore.manifestName])
        XCTAssertNil(footage.nextRetry)
        XCTAssertNotNil(footage.condition(of: id), "the segment may still come")

        try FileManager.default.moveItem(at: root.appendingPathComponent("unfinished"), to: late)
        XCTAssertTrue(footage.add([.file(late)], to: id, now: time(40)))
        XCTAssertEqual(try contents(of: directory), [ProtectedClipStore.manifestName, late.lastPathComponent].sorted())
        XCTAssertEqual(try manifestEntry("saved", of: id), names([files[0]]))
    }

    /// The directory of the clip cannot be looked into when the saved part is due. Nothing is forgotten for that, and nobody
    /// takes the part for deleted before the directory can be read again.
    func testASavedPartIsNotForgottenWhileItsDirectoryCannotBeRead() throws {
        var footage = makeFootage()
        let part = try savePart(of: try writeSegments(2), in: &footage, unreadable: "damaged")
        faults.unlistable = [part.id]
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertEqual(try contents(of: part.directory), part.left, "it still cannot be deleted")
        XCTAssertNotNil(footage.nextRetry)

        faults.undeletable = []
        footage.retryNow(now: time(31))
        XCTAssertEqual(try contents(of: part.directory), part.rest, "what is not saved stays")
        XCTAssertTrue(footage.isInaccessible)
        XCTAssertNotNil(footage.nextRetry)

        faults.unlistable = []
        footage.retryNow(now: time(32))
        XCTAssertEqual(try contents(of: part.directory), part.rest)
        XCTAssertFalse(footage.isInaccessible)
        XCTAssertNil(footage.nextRetry)
        XCTAssertEqual(footage.unreadableSegments, 1)
    }

    /// The manifest of the clip was lost or damaged, so a new one is written when the part is saved. Reading that one is no
    /// reason to forget the file, either.
    func testASavedPartIsDeletedLaterAlthoughItsManifestWasLost() throws {
        for damage in ["{", nil] {
            let files = try writeSegments(2)
            let (id, _) = try makeClip(files, unmoved: [], damage: damage, deleted: [])
            let directory = protected.appendingPathComponent(id)
            var footage = makeFootage()
            let clip = try approvedClip(in: &footage)
            XCTAssertEqual(names(clip.files), names(files))
            faults.undeletable = Set(names([files[0]]))
            XCTAssertThrowsError(try footage.saved([clip.files[0]], of: clip, unreadable: "damaged", now: time(0)))
            XCTAssertEqual(try manifestEntry("saved", of: id), names([files[0]]))
            let left = ([ProtectedClipStore.manifestName] + names(files)).sorted()

            // The new manifest is looked at first, at once: it might name segments elsewhere.
            XCTAssertNil(footage.next(now: time(1)))
            footage.retryNow(now: time(10), isRequested: false)
            XCTAssertEqual(try contents(of: directory), left)
            XCTAssertEqual(footage.nextRetry, time(30))
            faults.undeletable = []
            XCTAssertNil(footage.next(now: time(30)))
            XCTAssertEqual(try contents(of: directory), [ProtectedClipStore.manifestName, files[1].lastPathComponent].sorted())
            XCTAssertNil(footage.nextRetry)
            XCTAssertEqual(footage.unreadableSegments, 1)
            try cleanUp()
        }
    }

    // MARK: - Helpers

    private struct Part {
        var id: String
        var directory: URL
        /// The segment that is not saved.
        var unsaved: [String]
        /// What is in the directory while the saved segment cannot be deleted, and what should be.
        var left: [String]
        var rest: [String]
    }

    /// Saves the first of two segments of a clip, which cannot be deleted then. The second one is damaged if `unreadable` says
    /// so, or else still to be saved.
    private func savePart(of files: [URL], in footage: inout ProtectedFootage, unreadable: String?) throws -> Part {
        let id = try XCTUnwrap(protect(files, in: &footage))
        let directory = protected.appendingPathComponent(id)
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        faults.undeletable = Set(names([files[0]]))
        XCTAssertThrowsError(try footage.saved([clip.files[0]], of: clip, unreadable: unreadable, now: time(0)))
        XCTAssertEqual(try manifestEntry("saved", of: id), names([files[0]]))
        let rest = [ProtectedClipStore.manifestName, files[1].lastPathComponent].sorted()
        let left = (rest + names([files[0]])).sorted()
        XCTAssertEqual(try contents(of: directory), left)
        return Part(id: id, directory: directory, unsaved: names([files[1]]), left: left, rest: rest)
    }

    private struct Saved {
        var id: String
        var directory: URL
        /// What is in the directory afterwards.
        var left: [String]
    }

    /// Saves a clip of `files`. Its manifest says so, but the last file cannot be deleted, or `undeletable` if that is another.
    private func saveClip(_ files: [URL], in footage: inout ProtectedFootage, undeletable: URL?) throws -> Saved {
        let id = try XCTUnwrap(protect(files, in: &footage))
        let directory = protected.appendingPathComponent(id)
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        let leftover = try XCTUnwrap(undeletable ?? files.last).lastPathComponent
        faults.undeletable = [leftover]
        XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
        // The manifest comes before the files go.
        XCTAssertEqual(try manifestEntry("saved", of: id), names(clip.files))
        let left = [ProtectedClipStore.manifestName, leftover].sorted()
        XCTAssertEqual(try contents(of: directory), left)
        return Saved(id: id, directory: directory, left: left)
    }
}
