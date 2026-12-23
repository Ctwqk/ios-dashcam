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

    // MARK: - Helpers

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
