import XCTest
@testable import DashCamCore

/// Directories of clips that cannot be removed although nothing is left to save, next to a segment that belongs to none.
final class LeftoverDirectoryTests: FootageTestCase {
    // MARK: - The manifest that says that nothing is left

    /// There is just enough space to write down that the clip is saved.
    func testTheManifestOfASavedClipIsNotGivenUpForADirectoryThatStays() throws {
        for obstacle in Obstacle.allCases {
            let files = try writeSegments(2)
            var footage = makeFootage()
            let id = try XCTUnwrap(protect([files[0]], in: &footage))
            let directory = protected.appendingPathComponent(id)
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            try block(directory, obstacle)
            faults.writesUntilFull = 1
            XCTAssertNoThrow(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
            XCTAssertNil(footage.nextRetry)
            try checkIsOver(id, obstacle)
        }
    }

    /// The manifest is written at once, but the saved file can only be deleted later, when the disk is full: at the next
    /// attempt, or at the next launch if there is none before.
    func testTheManifestIsNotGivenUpWhenTheRestIsClearedAwayLater() throws {
        for (obstacle, isRetried) in Obstacle.allCases.flatMap({ [($0, false), ($0, true)] }) {
            let files = try writeSegments(2)
            var footage = makeFootage()
            let id = try XCTUnwrap(protect([files[0]], in: &footage))
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            faults.undeletable = Set(names([files[0]]))
            XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
            faults.undeletable = []
            faults.writesUntilFull = 0
            try block(protected.appendingPathComponent(id), obstacle)
            XCTAssertEqual(footage.nextRetry, time(30))
            if isRetried {
                XCTAssertNil(footage.next(now: time(30)))
                XCTAssertFalse(FileManager.default.fileExists(atPath: clip.files[0].path))
                XCTAssertNil(footage.nextRetry, "the directory is left to the next launch")
            }
            try checkIsOver(id, obstacle)
        }
    }

    /// Something gets into the directory at the last moment, so that only `rmdir` fails. Nothing can be written any more.
    func testTheManifestComesBackIfOnlyTheDirectoryCannotBeRemoved() throws {
        let clip = ProtectedClipStore(directory: protected).protect(try writeSegments(1), metadata: metadata()).clip
        let (manifest, hidden) = (manifest(of: clip.id), clip.directory.appendingPathComponent(".hidden"))
        (faults.writesUntilFull, faults.movesUntilKilled) = (1, 10)
        var fileSystem = makeFileSystem()
        let move = fileSystem.move
        fileSystem.move = { file, destination in
            try move(file, destination)
            if file == manifest { try Data().write(to: hidden) }
        }
        let store = ProtectedClipStore(directory: protected, fileSystem: fileSystem)
        try store.remove(clip.files, from: clip)
        let saved = try Data(contentsOf: manifest)
        XCTAssertEqual(try store.list().finished, [clip.id])
        XCTAssertEqual(try contents(of: protected), [clip.id])
        XCTAssertEqual(faults.movesUntilKilled, 8, "out of the directory and back")

        // Now that there is something else in the directory, the manifest is not touched.
        for _ in 1...2 {
            XCTAssertNoThrow(try store.remove(clip.files, from: clip), "it is on record already")
            store.prepare()
            XCTAssertEqual(try Data(contentsOf: manifest), saved)
        }
        XCTAssertEqual(faults.movesUntilKilled, 8)
        try FileManager.default.removeItem(at: hidden)
        _ = makeFootage()
        XCTAssertEqual(try contents(of: protected), [])
    }

    /// Nothing was recorded into the only segment, which is written down before the clip is closed.
    func testTheManifestOfAnEmptyClipIsNotGivenUpWhenItIsClosed() throws {
        for obstacle in Obstacle.allCases {
            _ = try writeSegments(2)
            var footage = makeFootage()
            let id = try XCTUnwrap(footage.protect(
                [.awaited(recording("seg_late.mov"))], metadata: metadata(), location: nil, isOpen: true, now: time(0)
            ))
            try block(protected.appendingPathComponent(id), obstacle)
            XCTAssertTrue(footage.add([.empty("seg_late.mov")], to: id, now: time(0)))
            faults.writesUntilFull = 0
            footage.release(id, now: time(0))
            try checkIsOver(id, obstacle, recovered: 2)
        }
    }

    /// Whatever the next launches find: the clip is over, so the other segments are not its.
    private func checkIsOver(_ id: String, _ obstacle: Obstacle, recovered: Int = 1, line: UInt = #line) throws {
        let directory = protected.appendingPathComponent(id)
        let manifest = try? Data(contentsOf: self.manifest(of: id))
        XCTAssertNotNil(manifest, line: line)
        for (isDiskFull, isBlocked) in [(true, true), (true, true), (false, true), (false, false)] {
            faults.writesUntilFull = isDiskFull ? 0 : .max
            if !isBlocked { try unblock(directory, obstacle) }
            var footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertNil(footage.condition(of: id), line: line)
            XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [recovered, 0], line: line)
            XCTAssertEqual(try? Data(contentsOf: self.manifest(of: id)), isBlocked ? manifest : nil, line: line)
            guard !isDiskFull, !isBlocked || obstacle == .hiddenFile else { continue }
            XCTAssertNil(footage.next(now: time(0)), line: line)
            XCTAssertNil(footage.nextRetry, "there is nothing left to do", line: line)
            XCTAssertEqual(try contents(of: loop), [], line: line)
        }
        XCTAssertEqual(try contents(of: protected).count, 1, "only the recovered ones", line: line)
        try cleanUp()
    }

    private enum Remainder: CaseIterable { case nothing, emptyDirectory, hiddenFile }

    /// The app was killed while the directory was being removed. Until that is done, the manifest is next to it.
    func testAManifestNextToItsDirectoryIsPutBack() throws {
        for remainder in Remainder.allCases {
            let files = try writeSegments(2)
            var footage = makeFootage()
            let id = try XCTUnwrap(protect([files[0]], in: &footage))
            let directory = protected.appendingPathComponent(id)
            let clip = try XCTUnwrap(footage.next(now: time(0)))
            try block(directory, .hiddenFile)
            try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
            try FileManager.default.moveItem(at: manifest(of: id), to: protected.appendingPathComponent(".\(id).clip.json"))
            if remainder != .hiddenFile { try unblock(directory, .hiddenFile) }
            if remainder == .nothing { try FileManager.default.removeItem(at: directory) }

            footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
            XCTAssertNil(footage.nextRetry)
            XCTAssertEqual(FileManager.default.fileExists(atPath: manifest(of: id).path), remainder == .hiddenFile)
            XCTAssertEqual(try contents(of: protected).count, remainder == .hiddenFile ? 2 : 1, "nothing else is left")
            try cleanUp()
        }
    }

    // MARK: - Without a manifest

    private enum Origin: CaseIterable {
        /// The directory was empty when the app was launched.
        case empty
        /// All that was in it was a deleted segment.
        case deleted
    }

    private enum End: CaseIterable { case due, requested, repaired }

    private struct Leftover {
        var id: String
        var manifest: Data
        /// What the manifest names, but is still in the loop's directory.
        var file: URL
        var deleted: URL
    }

    /// That the directory could not be removed at launch counts, although it could be right afterwards.
    func testTheFirstFailureToRemoveADirectoryStartsItsDelay() throws {
        for origin in Origin.allCases {
            for end in End.allCases {
                let leftover = try makeLeftover(origin)
                let id = leftover.id
                let directory = protected.appendingPathComponent(id)
                try block(directory, .permission)
                var footage = makeFootage()
                if origin == .deleted { try footage.recoverSegments(from: loop, now: time(0)) }
                XCTAssertEqual(try contents(of: directory), [])
                XCTAssertEqual(footage.nextRetry, time(30))

                try unblock(directory, .permission)
                if origin == .empty { try footage.recoverSegments(from: loop, now: time(1)) }
                for now in [1.0, 29] {
                    try assertNothingIsLetGo(&footage, leftover.file, deleted: [leftover.deleted], now: now)
                    footage.retryNow(now: time(now), isRequested: false)
                    try assertNothingIsLetGo(&footage, leftover.file, deleted: [leftover.deleted], now: now)
                    XCTAssertEqual(try contents(of: directory), [])
                    XCTAssertEqual(footage.nextRetry, time(30))
                }
                switch end {
                case .due: XCTAssertNil(footage.next(now: time(30)))
                case .requested: footage.retryNow(now: time(29))
                case .repaired:
                    try leftover.manifest.write(to: manifest(of: id))
                    XCTAssertNil(footage.next(now: time(29)))
                }
                XCTAssertNil(footage.nextRetry)
                XCTAssertEqual(footage.recoveredSegments, end == .repaired ? 0 : 1)
                XCTAssertEqual(footage.condition(of: id), end == .repaired ? .incomplete : nil)
                XCTAssertEqual(try contents(of: protected).contains(id), end == .repaired)
                if end == .repaired { XCTAssertEqual(names(try reloaded(id).files), names([leftover.file])) }
                try cleanUp()
            }
        }
    }

    /// It fails again when it is due.
    func testTheDelayGrowsFromTheFirstFailure() throws {
        for origin in Origin.allCases {
            let leftover = try makeLeftover(origin)
            let directory = protected.appendingPathComponent(leftover.id)
            try block(directory, .permission)
            var footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            try assertNothingIsLetGo(&footage, leftover.file, deleted: [leftover.deleted], now: 30)
            XCTAssertEqual(footage.nextRetry, time(90))
            try unblock(directory, .permission)
            try assertNothingIsLetGo(&footage, leftover.file, deleted: [leftover.deleted], now: 89)
            XCTAssertNil(footage.next(now: time(90)))
            XCTAssertEqual(footage.recoveredSegments, 1)
            try cleanUp()
        }
    }

    func testADirectoryThatCanBeRemovedKeepsNothingBack() throws {
        for origin in Origin.allCases {
            let id = try makeLeftover(origin).id
            var footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertNil(footage.condition(of: id))
            XCTAssertFalse(try contents(of: protected).contains(id))
            XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
            XCTAssertNil(footage.nextRetry)
            XCTAssertEqual(try tombstones.names(), [])
            try cleanUp()
        }
    }

    /// The directory of a clip without its manifest, which named the second (deleted) and the third segment, too.
    private func makeLeftover(_ origin: Origin) throws -> Leftover {
        let files = try writeSegments(3)
        let (id, manifest) = try makeClip(files, unmoved: Array(files[1...2]), damage: nil, deleted: [files[1]])
        let directory = protected.appendingPathComponent(id)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(files[0].lastPathComponent))
        if origin == .deleted {
            try FileManager.default.moveItem(at: files[1], to: directory.appendingPathComponent(files[1].lastPathComponent))
        } else {
            try FileManager.default.removeItem(at: files[1])
        }
        return Leftover(id: id, manifest: manifest, file: files[2], deleted: files[1])
    }
}
