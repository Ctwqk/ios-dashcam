import XCTest
@testable import DashCamCore

final class SegmentTombstonesTests: FootageTestCase {
    func testADeletedFileIsGoneAtOnceAndLeavesNoTombstone() throws {
        let files = try writeSegments(3)
        try tombstones.add(names([files[0]]))
        try tombstones.delete(names(Array(files[..<2])) + ["seg_never.mov"])
        XCTAssertEqual(try contents(of: loop), names([files[2]]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: list.path))
        XCTAssertEqual(try tombstones.purge(), [])
    }

    func testAFileThatCannotBeDeletedStaysOnTheListUntilItIsGone() throws {
        let files = try writeSegments(3)
        faults.undeletable = Set(names([files[0]]))
        XCTAssertThrowsError(try tombstones.delete(names(Array(files[..<2]))))
        XCTAssertEqual(try contents(of: loop), names([files[0], files[2]]), "the other one is deleted all the same")
        XCTAssertEqual(try tombstones.purge(), Set(names([files[0]])))
        XCTAssertEqual(try tombstones.purge(), Set(names([files[0]])))

        faults.undeletable = []
        XCTAssertEqual(try tombstones.purge(), [])
        XCTAssertEqual(try contents(of: loop), names([files[2]]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: list.path))
    }

    func testAListThatCannotBeWrittenDoesNotKeepFilesFromBeingDeleted() throws {
        let files = try writeSegments(2)
        try tombstones.add(names(files))
        faults.isDiskFull = true
        try? tombstones.delete(names([files[0]]))
        XCTAssertEqual(try contents(of: loop), names([files[1]]))
        XCTAssertEqual(try tombstones.purge(), [])
        XCTAssertEqual(try contents(of: loop), [])
    }

    func testNothingIsRecoveredWhileTheListCannotBeRead() throws {
        let files = try writeSegments(2)
        try tombstones.add(names([files[0]]))
        faults.isManifestUnreadable = true
        var footage = makeFootage()
        XCTAssertThrowsError(try footage.recoverSegments(from: loop, now: time(0)))
        XCTAssertEqual(footage.recoveredSegments, 0)
        XCTAssertEqual(try contents(of: loop), names(files))

        faults.isManifestUnreadable = false
        footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 1)
        XCTAssertEqual(try contents(of: loop), [])
    }

    func testADamagedListCostsNoFootage() throws {
        _ = try writeSegments(2)
        try Data("{".utf8).write(to: list)
        var footage = makeFootage()
        try footage.recoverSegments(from: loop, now: time(0))
        XCTAssertEqual(footage.recoveredSegments, 2)
    }

    /// Nobody would know any more that names are missing on it.
    func testADamagedListIsNeitherEmptyNorReplaced() throws {
        let files = try writeSegments(2)
        for damage in ["{", "", "{}", "[1]"] {
            try Data(damage.utf8).write(to: list)
            XCTAssertThrowsError(try tombstones.names())
            XCTAssertThrowsError(try tombstones.add(["seg_other.mov"]))
            XCTAssertThrowsError(try tombstones.withdraw(names(files)))
            XCTAssertThrowsError(try tombstones.purge())
            XCTAssertEqual(try Data(contentsOf: list), Data(damage.utf8))
        }
        XCTAssertThrowsError(try tombstones.delete(names([files[0]])))
        XCTAssertEqual(try contents(of: loop), names([files[1]]), "deleted all the same")

        try Data("[]".utf8).write(to: list)
        XCTAssertEqual(try tombstones.names(), [])
        try FileManager.default.removeItem(at: list)
        XCTAssertEqual(try tombstones.names(), [])
    }
}
