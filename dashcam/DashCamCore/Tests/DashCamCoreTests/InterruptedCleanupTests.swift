import XCTest
@testable import DashCamCore

/// What is left of a clip can be neither cleared away nor looked at for a while, next to a segment in the loop's directory.
final class InterruptedCleanupTests: FootageTestCase {
    private final class Clock: @unchecked Sendable {
        var now = referenceDate
        /// How long it takes to list the protected directory the next time.
        var delay: TimeInterval = 0
        /// How long it takes to find out the next time that the disk is full.
        var writing: TimeInterval = 0
    }

    // MARK: - A manifest that cannot be read

    /// Its only segment was empty, and that is on record before the clip is closed. Then nobody can read or write anything.
    func testAManifestThatCannotBeReadIsNotGivenUpWhenAnEmptyClipIsClosed() throws {
        for obstacle in Obstacle.allCases {
            for isRelaunched in [true, false] {
                var (footage, id) = try makeEmptyClip(obstacle)
                let directory = protected.appendingPathComponent(id)
                let recorded = try Data(contentsOf: manifest(of: id))
                (faults.isManifestUnreadable, faults.isDiskFull) = (true, true)
                footage.release(id, now: time(0))
                XCTAssertEqual(try? Data(contentsOf: manifest(of: id)), recorded)

                (faults.isManifestUnreadable, faults.isDiskFull) = (false, false)
                if isRelaunched {
                    if obstacle == .permission { try unblock(directory, obstacle) }
                    footage = makeFootage()
                }
                try footage.recoverSegments(from: loop, now: time(1))
                XCTAssertNil(footage.condition(of: id))
                XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips, footage.waitingClips], [1, 0, 0])
                if !isRelaunched, obstacle == .permission { try unblock(directory, obstacle) }
                XCTAssertNil(footage.next(now: time(31)))
                XCTAssertNil(footage.nextRetry)
                XCTAssertEqual(try contents(of: loop), [])
                try cleanUp()
            }
        }
    }

    /// Only an unreadable manifest is in the way: either a new one takes its place, or it goes together with the directory.
    func testAManifestThatCannotBeReadIsReplacedOrGoesWithItsDirectory() throws {
        for (obstacle, isDiskFull) in [(Obstacle.hiddenFile, false), (.permission, false), (nil, true), (nil, false)] {
            var (footage, id) = try makeEmptyClip(obstacle ?? .hiddenFile)
            let directory = protected.appendingPathComponent(id)
            if obstacle == nil { try unblock(directory, .hiddenFile) }
            try damageManifest(of: id, "{")
            (faults.isManifestUnreadable, faults.isDiskFull) = (true, isDiskFull)
            footage.release(id, now: time(0))
            (faults.isManifestUnreadable, faults.isDiskFull) = (false, false)
            XCTAssertEqual(try ProtectedClipStore(directory: protected).list().finished, obstacle == nil ? [] : [id])
            XCTAssertEqual(try contents(of: protected), obstacle == nil ? [] : [id])
            if obstacle == .permission { try unblock(directory, .permission) }
            try cleanUp()
        }
    }

    /// It still says that the segment is awaited. That is put right when it can be read again.
    func testAnOldManifestThatCannotBeReadIsClearedAwayLater() throws {
        _ = try writeSegments(1)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.awaited(recording("seg_late.mov"))], metadata: metadata(), location: nil, now: time(0)
        ))
        let directory = protected.appendingPathComponent(id)
        try block(directory, .hiddenFile)
        (faults.isManifestUnreadable, faults.isDiskFull) = (true, true)
        XCTAssertTrue(footage.add([.empty("seg_late.mov")], to: id, now: time(0)))
        XCTAssertEqual(try manifestEntry("awaited", of: id), ["seg_late.mov"])
        (faults.isManifestUnreadable, faults.isDiskFull) = (false, false)
        XCTAssertNil(footage.next(now: time(30)))
        XCTAssertNil(footage.condition(of: id))
        XCTAssertNil(footage.nextRetry)
        XCTAssertEqual(try ProtectedClipStore(directory: protected).list().finished, [id])
    }

    /// An open clip of which nothing is left but its manifest, whose directory cannot be removed.
    private func makeEmptyClip(_ obstacle: Obstacle) throws -> (ProtectedFootage, String) {
        _ = try writeSegments(1)
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.awaited(recording("seg_late.mov"))], metadata: metadata(), location: nil, isOpen: true, now: time(0)
        ))
        try block(protected.appendingPathComponent(id), obstacle)
        XCTAssertTrue(footage.add([.empty("seg_late.mov")], to: id, now: time(0)))
        XCTAssertEqual(try ProtectedClipStore(directory: protected).list().finished, [id])
        return (footage, id)
    }

    // MARK: - A manifest next to its directory

    private enum Retry: CaseIterable { case due, requested }

    /// The app was killed while the manifest was next to the directory, and at the next launch it cannot be moved back.
    func testAManifestThatCannotBePutBackAtLaunchIsPutBackLater() throws {
        for (retry, isHidden) in Retry.allCases.flatMap({ [($0, true), ($0, false)] }) {
            let (id, saved) = try makeSavedClip()
            let directory = protected.appendingPathComponent(id)
            try FileManager.default.moveItem(at: manifest(of: id), to: aside(id))
            if !isHidden { try unblock(directory, .hiddenFile) }
            try block(directory, .permission)
            faults.isDiskFull = true
            var footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(0))
            XCTAssertNil(footage.next(now: time(0)))
            XCTAssertEqual(footage.incompleteClips, 0, "it is known that nothing is left of the clip")
            XCTAssertEqual(try Data(contentsOf: aside(id)), saved)
            XCTAssertEqual(try contents(of: loop).count, 1)

            try unblock(directory, .permission)
            faults.isDiskFull = false
            if retry == .requested { footage.retryNow(now: time(1)) }
            XCTAssertNil(footage.next(now: time(retry == .requested ? 1 : 30)))
            XCTAssertNil(footage.nextRetry)
            XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])
            XCTAssertEqual(try contents(of: loop), [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: aside(id).path))
            XCTAssertEqual(try Data(contentsOf: manifest(of: id)), saved)

            _ = makeFootage()
            XCTAssertEqual(FileManager.default.fileExists(atPath: directory.path), isHidden)
            try cleanUp()
        }
    }

    /// Neither can the directory be removed at the last moment, nor the manifest be moved back.
    func testAManifestThatCannotBePutBackAtOnceStillCounts() throws {
        let files = try writeSegments(2)
        let clip = ProtectedClipStore(directory: protected).protect([files[0]], metadata: metadata()).clip
        let (manifest, aside) = (manifest(of: clip.id), aside(clip.id))
        let hidden = clip.directory.appendingPathComponent(".hidden")
        let faults = faults
        faults.unmovable = [aside.lastPathComponent]
        var fileSystem = makeFileSystem()
        let move = fileSystem.move
        fileSystem.move = { file, destination in
            try move(file, destination)
            if file == manifest { try Data().write(to: hidden) }
        }
        var footage = ProtectedFootage(
            store: ProtectedClipStore(directory: protected, fileSystem: fileSystem),
            backoff: RetryBackoff(base: 30, cap: 1800), incompleteMessage: "incomplete", now: time(0)
        )
        try footage.recoverSegments(from: loop, now: time(0))
        let offered = try XCTUnwrap(footage.next(now: time(0)))
        try footage.saved(offered.files, of: offered, unreadable: nil, now: time(0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifest.path))
        XCTAssertNil(footage.condition(of: clip.id))
        XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0])

        faults.unmovable = []
        footage.retryNow(now: time(1))
        XCTAssertNil(footage.nextRetry)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifest.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
    }

    /// An open clip goes on after its manifest could not be moved back: the new one counts, and the other one is deleted.
    func testANewManifestReplacesTheOneNextToTheDirectory() throws {
        var (footage, id) = try makeEmptyClip(.hiddenFile)
        try FileManager.default.moveItem(at: manifest(of: id), to: aside(id))
        XCTAssertTrue(footage.add([.awaited(recording("seg_next.mov"))], to: id, now: time(0)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside(id).path))
        XCTAssertEqual(try reloaded(id).awaitedFiles, ["seg_next.mov"])
    }

    private func aside(_ id: String) -> URL { protected.appendingPathComponent(".\(id).clip.json") }

    /// A clip that is over, but whose directory has a hidden file in it, its manifest, and another segment.
    private func makeSavedClip() throws -> (id: String, manifest: Data) {
        let files = try writeSegments(2)
        var footage = makeFootage()
        let id = try XCTUnwrap(protect([files[0]], in: &footage))
        let clip = try XCTUnwrap(footage.next(now: time(0)))
        try block(clip.directory, .hiddenFile)
        try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0))
        return (id, try Data(contentsOf: manifest(of: id)))
    }

    // MARK: - One attempt at a time

    /// The clip is due just when the last deleted segment in it can be deleted. Its directory cannot be removed at first, but
    /// could be a moment later, when the clip is to be written down.
    func testADirectoryIsNotTriedTwiceAtTheSameTime() throws {
        let files = try writeSegments(3)
        let (id, manifest) = try makeClip(files, unmoved: [files[2]], damage: nil, deleted: [files[1]])
        let directory = protected.appendingPathComponent(id)
        let (removals, path) = (Removals(), protected.path)
        var footage = try makeUnfinishedClip(files, id, removals)
        removals.onFailure = { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
        try block(directory, .permission)
        try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]], now: 29)
        XCTAssertEqual(try contents(of: directory), names([files[1]]))
        try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]], now: 30)
        XCTAssertEqual(try contents(of: directory), [], "the deleted one is gone")
        XCTAssertEqual(removals.count, 1)
        XCTAssertEqual(footage.nextRetry, time(90))

        try unblock(directory, .permission)
        faults.isDiskFull = false
        try manifest.write(to: self.manifest(of: id))
        XCTAssertNil(footage.next(now: time(31)))
        XCTAssertEqual(names(try reloaded(id).files), names([files[2]]))
        XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [0, 1])
    }

    /// The disk has space again, but the directory still cannot be removed. One attempt is enough to write down what was saved.
    func testASavedClipIsWrittenDownAtTheFirstAttemptWithSpace() throws {
        for retry in Retry.allCases {
            let files = try writeSegments(3)
            let (id, _) = try makeClip(files, unmoved: [files[2]], damage: nil, deleted: [files[1]])
            let directory = protected.appendingPathComponent(id)
            let removals = Removals()
            var footage = try makeUnfinishedClip(files, id, removals)
            faults.isDiskFull = false
            try block(directory, .permission)
            try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]], now: 29)
            XCTAssertEqual(try contents(of: directory), names([files[1]]))
            XCTAssertEqual(removals.count, 0)

            if retry == .requested { footage.retryNow(now: time(29)) } else { XCTAssertNil(footage.next(now: time(30))) }
            XCTAssertEqual(try contents(of: directory), [ProtectedClipStore.manifestName])
            XCTAssertEqual(try manifestEntry("saved", of: id), names([files[0]]))
            XCTAssertEqual(try ProtectedClipStore(directory: protected).list().finished, [id])
            XCTAssertLessThanOrEqual(removals.count, 1)
            XCTAssertNil(footage.condition(of: id))
            XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips], [1, 0], "the other one is nobody's")

            try unblock(directory, .permission)
            XCTAssertNil(footage.next(now: time(60)))
            XCTAssertNil(footage.nextRetry)
            XCTAssertEqual(try contents(of: loop), [])
            _ = makeFootage()
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            try cleanUp()
        }
    }

    /// Attempts to remove the directory of a clip, or to move its manifest out of it for that.
    private final class Removals: @unchecked Sendable {
        var count = 0
        var onFailure: () throws -> Void = {}
    }

    /// The first of `files` is saved, but that could not be written down. The second is deleted, and can be removed only now.
    private func makeUnfinishedClip(_ files: [URL], _ id: String, _ removals: Removals) throws -> ProtectedFootage {
        faults.undeletable = Set(names([files[1]]))
        var fileSystem = makeFileSystem()
        let (move, manifest) = (fileSystem.move, manifest(of: id))
        fileSystem.move = { file, destination in
            if file == manifest { removals.count += 1 }
            try move(file, destination)
        }
        fileSystem.removeDirectory = { directory in
            guard directory.lastPathComponent == id else { return try ClipFileSystem.live.removeDirectory(directory) }
            removals.count += 1
            do { try ClipFileSystem.live.removeDirectory(directory) } catch {
                try removals.onFailure()
                throw error
            }
        }
        var footage = ProtectedFootage(
            store: ProtectedClipStore(directory: protected, fileSystem: fileSystem),
            backoff: RetryBackoff(base: 30, cap: 1800), incompleteMessage: "incomplete", now: time(0)
        )
        let clip = try approvedClip(in: &footage)
        faults.isDiskFull = true
        XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: time(0)))
        XCTAssertEqual(try contents(of: protected.appendingPathComponent(id)), names([files[1]]))
        XCTAssertEqual(footage.nextRetry, time(30))
        (faults.undeletable, removals.count) = ([], 0)
        return footage
    }

    // MARK: - When a delay begins

    private enum Attempt: CaseIterable {
        /// An empty directory at launch, or one with nothing but a deleted segment in it.
        case launch, deletion
        /// The clip has just been saved, or was due once more, and that attempt itself takes a while.
        case save, retry
    }

    /// It takes two seconds until the directory cannot be removed.
    func testTheDelayBeginsWithTheFailure() throws {
        for attempt in Attempt.allCases {
            let clock = Clock()
            let files = try writeSegments(3)
            let (id, _) = try makeClip(files, unmoved: [files[2]], damage: nil, deleted: [files[1]])
            let directory = protected.appendingPathComponent(id)
            for file in files[0...1] where attempt == .launch || attempt == .deletion && file == files[0] {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(file.lastPathComponent))
            }
            if attempt == .launch || attempt == .deletion { try block(directory, .permission) }
            if attempt == .launch { clock.delay = 2 }
            var footage = makeFootage(clock)
            if attempt == .deletion { clock.delay = 2 }
            try footage.recoverSegments(from: loop, now: clock.now)
            var due: TimeInterval = 32
            if attempt == .save || attempt == .retry {
                footage.approveIncomplete()
                let clip = try XCTUnwrap(footage.next(now: clock.now))
                try block(directory, .permission)
                faults.isDiskFull = true
                clock.delay = attempt == .save ? 2 : 0
                XCTAssertThrowsError(try footage.saved(clip.files, of: clip, unreadable: nil, now: clock.now))
            }
            if attempt == .retry {
                clock.now = time(30)
                clock.writing = 2
                XCTAssertNil(footage.next(now: clock.now))
                due = 32 + 60
            }
            XCTAssertEqual(clock.now, time(due == 32 ? 2 : 32))
            XCTAssertEqual(footage.nextRetry, time(due))

            try unblock(directory, .permission)
            for now in [due - 2, due - 0.5] {
                clock.now = time(now)
                try assertNothingIsLetGo(&footage, files[2], deleted: [files[1]], now: now)
                XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
            }
            clock.now = time(due)
            XCTAssertNil(footage.next(now: clock.now))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            XCTAssertNil(footage.condition(of: id))
            try cleanUp()
        }
    }

    /// The same goes for a segment that cannot be moved, and for a clip that cannot be read.
    func testTheDelayOfOtherFailuresBeginsWithThem() throws {
        let clock = Clock()
        let files = try writeSegments(1)
        var footage = makeFootage(clock)
        faults.unmovable = Set(names(files))
        clock.delay = 2
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0])], metadata: metadata(), location: nil, now: clock.now
        ))
        XCTAssertEqual(footage.condition(of: id), .retrying)
        XCTAssertEqual(footage.nextRetry, time(32))

        faults.unmovable = []
        faults.unlistable = [id]
        clock.delay = 2
        footage = makeFootage(clock)
        clock.delay = 2
        try footage.recoverSegments(from: loop, now: clock.now)
        XCTAssertEqual(clock.now, time(6))
        XCTAssertEqual(footage.nextRetry, time(36))
        faults.unlistable = []
        clock.now = time(36)
        XCTAssertEqual(footage.next(now: clock.now)?.files.count, 1)
    }

    private func makeFootage(_ clock: Clock) -> ProtectedFootage {
        var fileSystem = makeFileSystem()
        let (contents, write, name) = (fileSystem.contents, fileSystem.write, protected.lastPathComponent)
        fileSystem.write = { data, file in
            (clock.now, clock.writing) = (clock.now + clock.writing, 0)
            try write(data, file)
        }
        fileSystem.contents = { url in
            if url.lastPathComponent == name {
                clock.now += clock.delay
                clock.delay = 0
            }
            return try contents(url)
        }
        return ProtectedFootage(
            store: ProtectedClipStore(directory: protected, fileSystem: fileSystem),
            backoff: RetryBackoff(base: 30, cap: 1800), incompleteMessage: "incomplete", now: clock.now
        )
    }
}

// MARK: - A manifest that is out of date

extension InterruptedCleanupTests {
    /// The clip is closed before its only segment turns out to be empty, while nobody can read or write anything. Its manifest
    /// can be read again a while before there is space. It still says that the segment is awaited, and may be deletable or not.
    func testAnOldManifestIsNotGivenUpBeforeANewOneCanBeWritten() throws {
        for (isDeletable, retry) in Retry.allCases.flatMap({ [(true, $0), (false, $0)] }) {
            _ = try writeSegments(1)
            var footage = makeFootage()
            let id = try XCTUnwrap(footage.protect(
                [.awaited(recording("seg_late.mov"))], metadata: metadata(), location: nil, now: time(0)
            ))
            try block(protected.appendingPathComponent(id), .hiddenFile)
            let recorded = try Data(contentsOf: manifest(of: id))
            if !isDeletable { faults.undeletable = [ProtectedClipStore.manifestName] }
            (faults.isManifestUnreadable, faults.isDiskFull) = (true, true)
            XCTAssertTrue(footage.add([.empty("seg_late.mov")], to: id, now: time(0)))
            XCTAssertEqual(footage.condition(of: id), .retrying)

            // Twice: neither the first attempt may give it up, nor a later one that finds it as it was.
            faults.isManifestUnreadable = false
            for now in [30.0, 90] {
                if retry == .requested { footage.retryNow(now: time(now - 1)) }
                XCTAssertNil(footage.next(now: time(now)))
                XCTAssertEqual(try? Data(contentsOf: manifest(of: id)), recorded, "nothing else tells what the clip was")
                XCTAssertEqual(footage.condition(of: id), .retrying)
                XCTAssertEqual(footage.nextRetry, time(now == 30 ? 90 : 210))
            }

            faults.isDiskFull = false
            if retry == .requested { footage.retryNow(now: time(100)) }
            XCTAssertNil(footage.next(now: time(retry == .requested ? 100 : 210)))
            XCTAssertNil(footage.condition(of: id))
            XCTAssertNil(footage.nextRetry)
            XCTAssertEqual(try ProtectedClipStore(directory: protected).list().finished, [id])

            footage = makeFootage()
            try footage.recoverSegments(from: loop, now: time(300))
            XCTAssertEqual([footage.recoveredSegments, footage.incompleteClips, footage.waitingClips], [1, 0, 0])
            XCTAssertNil(footage.nextRetry)
            XCTAssertEqual(try contents(of: loop), [])
            try cleanUp()
        }
    }
}

// MARK: - A directory without a manifest

extension InterruptedCleanupTests {
    /// What is done to get rid of the directory of a clip while `isBlocked` keeps anything from leaving or entering its parent.
    private final class Attempts: @unchecked Sendable {
        var made: [String] = []
        var isBlocked = true
        var isRestoredAtOnce = false
    }

    /// The directory of a closed clip has no manifest: it is gone (`isLost`), or could not be written in the first place. Then
    /// the only segment turns out to be empty while the directory cannot be removed. That is tried once, even if it would work
    /// right after that: the directory gets a manifest that says that nothing is left, and stays for the time being.
    func testADirectoryWithoutAManifestIsNotRemovedTwiceAtOnce() throws {
        for (isLost, isRestoredAtOnce) in [(true, true), (true, false), (false, true), (false, false)] {
            let attempts = Attempts()
            var footage = makeFootage(attempts)
            faults.isDiskFull = !isLost
            let id = try XCTUnwrap(footage.protect(
                [.awaited(recording("seg_late.mov"))], metadata: metadata(), location: nil, now: time(0)
            ))
            let directory = protected.appendingPathComponent(id)
            if isLost { try damageManifest(of: id, nil) }
            XCTAssertEqual(try contents(of: directory), [])

            (faults.isDiskFull, attempts.made, attempts.isRestoredAtOnce) = (false, [], isRestoredAtOnce)
            XCTAssertTrue(footage.add([.empty("seg_late.mov")], to: id, now: time(0)))
            XCTAssertEqual(attempts.made, ["rmdir"], "one attempt, and nothing else that takes the same permission")
            XCTAssertEqual(attempts.isBlocked, !isRestoredAtOnce)
            XCTAssertEqual(try contents(of: directory), [ProtectedClipStore.manifestName])
            XCTAssertEqual(try ProtectedClipStore(directory: protected).list().finished, [id])
            XCTAssertNil(footage.condition(of: id), "it is on record that nothing is left")
            XCTAssertNil(footage.nextRetry)
            try cleanUp()
        }
    }

    private func makeFootage(_ attempts: Attempts) -> ProtectedFootage {
        var fileSystem = makeFileSystem()
        let move = fileSystem.move
        fileSystem.move = { file, destination in
            guard file.lastPathComponent == ProtectedClipStore.manifestName else { return try move(file, destination) }
            attempts.made.append("move")
            if attempts.isBlocked { throw POSIXError(.EACCES) }
            try move(file, destination)
        }
        fileSystem.removeDirectory = { directory in
            attempts.made.append("rmdir")
            guard attempts.isBlocked else { return try ClipFileSystem.live.removeDirectory(directory) }
            attempts.isBlocked = !attempts.isRestoredAtOnce
            throw POSIXError(.EACCES)
        }
        return ProtectedFootage(
            store: ProtectedClipStore(directory: protected, fileSystem: fileSystem),
            backoff: RetryBackoff(base: 30, cap: 1800), incompleteMessage: "incomplete", now: time(0)
        )
    }
}
