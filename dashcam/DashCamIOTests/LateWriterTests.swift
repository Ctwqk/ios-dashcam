import DashCamCore
import XCTest

/// Writers that are done only after nobody wants their segment any more, or after the user has tried to delete it.
/// The files here are not real videos.
final class LateWriterTests: XCTestCase {
    /// How the loop gets past a segment whose writer is stuck.
    private enum Loop: CaseIterable {
        /// 15 segments, the default.
        case full
        /// 2 segments, because the disk is nearly full.
        case shrunk

        var size: Int { self == .full ? 15 : 2 }

        /// Storage is checked again and again while recording.
        @MainActor
        func checkStorage(of loop: LoopBufferManager) {
            guard self == .shrunk, loop.segments.count > 1 else { return }
            loop.enforceQuota(freeBytes: 0, bufferBytes: Int64(loop.segments.count) * StoragePolicy.gibibyte)
        }
    }

    /// Where the loops here delete what falls off them.
    private let ioQueue = DispatchQueue(label: "late-writer-tests.io")

    /// Waits until every file that has fallen off a loop so far is deleted.
    private func drain() { ioQueue.sync {} }

    @MainActor
    private func makeLoop(in directories: FootageDirectories) -> LoopBufferManager {
        LoopBufferManager(config: DashcamConfig(), directory: directories.segments, ioQueue: ioQueue)
    }

    /// Records until the loop is past `stuck`, whose writer was given up.
    @MainActor
    private func recordPast(_ stuck: Segment, _ kind: Loop, in directories: FootageDirectories) throws -> LoopBufferManager {
        let loop = makeLoop(in: directories)
        loop.handle(.started(stuck))
        for _ in 0..<(kind.size + 1) {
            _ = try addSegments(1, to: loop, in: directories)
            kind.checkStorage(of: loop)
        }
        XCTAssertEqual(loop.segments.count, kind.size, "the oldest one has fallen off")
        drain()
        XCTAssertEqual(Set(videoFiles(in: directories.root)), Set(loop.segments.map(\.filename)))
        return loop
    }

    @MainActor
    func testADiscardedSegmentTheLoopWasPastNeverGetsIntoTheNextClip() async throws {
        let error = CocoaError(.fileWriteOutOfSpace)
        let outcomes: [(Segment) -> SegmentEvent] = [{ .finished($0) }, { .lost($0, error) }, { .empty($0) }]
        for kind in Loop.allCases {
            for outcome in outcomes {
                let directories = try FootageDirectories()
                defer { directories.remove() }
                let protection = makeProtection(directories) { _ in }
                let stuck = Segment()
                let loop = try recordPast(stuck, kind, in: directories)

                loop.discardAllSegments()
                XCTAssertEqual(try tombstones(directories), [stuck.filename], "it may still come")
                let next = try addSegments(1, to: loop, in: directories)
                try Data([1]).write(to: directories.segments.appendingPathComponent(stuck.filename))
                loop.handle(outcome(stuck))
                XCTAssertEqual(loop.segments.map(\.filename), next)
                XCTAssertFalse(videoFiles(in: directories.root).contains(stuck.filename), "deleted at once")
                XCTAssertEqual(try tombstones(directories), [])

                loop.beginClip(.manual, location: nil, in: protection)
                let clip = try XCTUnwrap(loop.endClip(.manual))
                XCTAssertEqual(protection.condition(of: clip), .complete, "nothing is missing")
                XCTAssertEqual(try protectedClips(directories).flatMap(\.expectedFiles), next)
                XCTAssertEqual(try protectedNames(directories), next)
            }
        }
    }

    /// The app is closed before the writer is done, or its segment comes only after the next clip was saved.
    @MainActor
    func testADiscardedSegmentTheLoopWasPastIsNotRecovered() async throws {
        for kind in Loop.allCases {
            for isClipSaved in [true, false] {
                let directories = try FootageDirectories()
                defer { directories.remove() }
                let stuck = Segment()
                let loop = try recordPast(stuck, kind, in: directories)
                loop.discardAllSegments()
                if isClipSaved {
                    let next = try addSegments(1, to: loop, in: directories)
                    loop.beginClip(.collision, location: nil, in: makeProtection(directories) { _ in })
                    XCTAssertNotNil(loop.endClip(.collision))
                    XCTAssertEqual(try protectedClips(directories).flatMap(\.expectedFiles), next)
                }
                try Data([1]).write(to: directories.segments.appendingPathComponent(stuck.filename))

                let protection = makeProtection(directories) { _ in }
                protection.recoverSegments(from: directories.segments)
                XCTAssertEqual(protection.status, FootageStatus(waitingClips: isClipSaved ? 1 : 0))
                XCTAssertFalse(videoFiles(in: directories.root).contains(stuck.filename))
                XCTAssertEqual(try tombstones(directories), [])
            }
        }
    }

    /// Nobody has deleted anything, but the loop is longer again when the writer is done. What was before a gap stays out.
    @MainActor
    func testASegmentTheLoopIsPastDoesNotComeBackIntoIt() async throws {
        for kind in Loop.allCases {
            for isLost in [true, false] {
                let directories = try FootageDirectories()
                defer { directories.remove() }
                let stuck = Segment()
                let loop = try recordPast(stuck, kind, in: directories)
                loop.updateMaxSegments(20)
                loop.enforceQuota(freeBytes: .max, bufferBytes: 1)
                let kept = loop.segments.map(\.filename)
                try Data([1]).write(to: directories.segments.appendingPathComponent(stuck.filename))
                loop.handle(isLost ? .lost(stuck, CocoaError(.fileWriteOutOfSpace)) : .finished(stuck))
                XCTAssertEqual(loop.segments.map(\.filename), kept)
                XCTAssertFalse(videoFiles(in: directories.root).contains(stuck.filename))

                let protection = makeProtection(directories) { _ in }
                loop.beginClip(.manual, location: nil, in: protection)
                let clip = try XCTUnwrap(loop.endClip(.manual))
                XCTAssertEqual(protection.condition(of: clip), .complete)
                XCTAssertEqual(try protectedNames(directories), kept)
            }
        }
    }

    /// A clip is still waiting for its segment, however far the loop is, but nobody for the other one.
    @MainActor
    func testOnlyAClipThatWaitsForASegmentTheLoopIsPastStillGetsIt() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let protection = makeProtection(directories) { _ in }
        let loop = makeLoop(in: directories)
        let awaited = Segment()
        loop.handle(.started(awaited))
        loop.beginClip(.collision, location: nil, in: protection)
        let clip = try XCTUnwrap(loop.endClip(.collision))
        let stuck = Segment()
        loop.handle(.started(stuck))
        _ = try addSegments(16, to: loop, in: directories)
        drain()
        loop.discardAllSegments()
        XCTAssertEqual(try tombstones(directories), [stuck.filename])
        try finish(stuck, in: loop, directories)
        try finish(awaited, in: loop, directories)
        XCTAssertEqual(protection.condition(of: clip), .complete)
        XCTAssertEqual(try protectedNames(directories), [awaited.filename])
        XCTAssertEqual(videoFiles(in: directories.root), [awaited.filename])
        XCTAssertEqual(try tombstones(directories), [])
    }

    /// The disk was full when the user deleted the clip. When its last segment comes, there is space again.
    @MainActor
    func testAClipTheUserTriedToDeleteIsNotSavedWhenItsLastSegmentComes() async throws {
        for trigger in [ClipMetadata.Trigger.manual, .collision] {
            for isDeleted in [true, false] {
                let directories = try FootageDirectories()
                defer { directories.remove() }
                let disk = Disk()
                var saved = 0
                let protection = FileProtectionManager(
                    directory: directories.protected, exportDirectory: directories.exports,
                    backoff: RetryBackoff(base: 0.02, cap: 0.1),
                    fileSystem: ClipFileSystem(write: { data, file in
                        if disk.isFull { throw CocoaError(.fileWriteOutOfSpace) }
                        try ClipFileSystem.live.write(data, file)
                    }),
                    inspect: { _ in true }, saveToPhotos: { _, _, _ in saved += 1 }
                )
                let loop = makeLoop(in: directories)
                let stuck = Segment()
                loop.handle(.started(stuck))
                loop.beginClip(trigger, location: nil, in: protection)
                let clip = try XCTUnwrap(loop.endClip(trigger))
                disk.isFull = true
                protection.discardIncomplete()
                XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1, hasUndeletedFootage: true))

                disk.isFull = false
                try finish(stuck, in: loop, directories)
                protection.exportPending()
                protection.retryExports()
                drain()
                XCTAssertTrue(protection.isIdle, "nothing is on its way to Photos, now or later")
                XCTAssertEqual(saved, 0, "the user has not asked for that")
                XCTAssertEqual(protection.status, FootageStatus(hasUndeletedFootage: true, undeletedClips: 1))
                XCTAssertEqual(protection.condition(of: clip), .complete)
                XCTAssertEqual(try protectedNames(directories), [stuck.filename])

                if isDeleted {
                    protection.discardUndeleted()
                } else {
                    protection.saveUndeleted()
                }
                await waitUntil { protection.status == FootageStatus() }
                XCTAssertEqual(saved, isDeleted ? 0 : 1)
                XCTAssertEqual(videoFiles(in: directories.root), [])
                XCTAssertEqual(try tombstones(directories), [])
            }
        }
    }

    // MARK: - Helpers

    private final class Disk: @unchecked Sendable {
        var isFull = false
    }

    /// The names on the list of deleted segments.
    private func tombstones(_ directories: FootageDirectories) throws -> Set<String> {
        let list = directories.root.appendingPathComponent("deleted-segments.json")
        guard FileManager.default.fileExists(atPath: list.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: list))
    }
}

// MARK: - Saved clips that cannot be cleared away

/// What there was of a clip is in Photos, but that could be neither written down nor cleared away. Its original manifest names
/// another segment, which is still in the loop's directory, and a deleted one.
extension LateWriterTests {
    private final class Faults: @unchecked Sendable {
        var isDiskFull = false
        /// The disk is full after this many manifests.
        var writesUntilFull = Int.max
        /// The clips whose manifests cannot be deleted at the moment.
        var stuck: Set<String> = []
        /// What time it is.
        var now = Date(timeIntervalSince1970: 1_773_930_235)
    }

    private struct Clip {
        let manifest: URL
        let content: Data
        /// To be saved, deleted, still in the loop's directory.
        let names: [String]
        var directory: URL { manifest.deletingLastPathComponent() }
    }

    /// The clip that begins first is saved first.
    @MainActor
    private func makeClip(_ number: Int = 0, in directories: FootageDirectories, isManifestLost: Bool = false) throws -> Clip {
        let files = (0..<3).map {
            let segment = Segment(startTime: Date(timeIntervalSince1970: 1_773_930_235 + Double(number * 3 + $0) * 60))
            return directories.segments.appendingPathComponent(segment.filename)
        }
        for file in files { try Data([1]).write(to: file) }
        let (manifest, content) = try makeClip(of: files, lastIs: "pending", directories)
        if isManifestLost { try FileManager.default.removeItem(at: manifest) }
        let names = files.map(\.lastPathComponent)
        try SegmentTombstones(loopDirectory: directories.segments).add([names[1]])
        return Clip(manifest: manifest, content: content, names: names)
    }

    @MainActor
    private func launch(
        _ directories: FootageDirectories, _ faults: Faults, isRecovering: Bool = true,
        save: @escaping (String) throws -> Void = { _ in }
    ) -> FileProtectionManager {
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports,
            fileSystem: ClipFileSystem(
                write: { data, file in
                    if faults.isDiskFull || faults.writesUntilFull == 0 { throw CocoaError(.fileWriteOutOfSpace) }
                    faults.writesUntilFull -= 1
                    try ClipFileSystem.live.write(data, file)
                },
                remove: { file in
                    let isManifest = file.pathExtension == "json"
                    if isManifest, faults.stuck.contains(file.deletingLastPathComponent().lastPathComponent) {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    try ClipFileSystem.live.remove(file)
                }
            ),
            now: { faults.now }, inspect: { _ in true }, saveToPhotos: { file, _, _ in try save(file.lastPathComponent) }
        )
        if isRecovering { protection.recoverSegments(from: directories.segments) }
        return protection
    }

    @MainActor
    private func assertNothingIsLetGo(
        _ protection: FileProtectionManager, _ clip: Clip, _ directories: FootageDirectories, line: UInt = #line
    ) async throws {
        await waitUntil { !protection.status.isExporting }
        protection.exportPending()
        XCTAssertEqual(protection.status.recoveredSegments, 0, line: line)
        protection.discardRecovered()
        XCTAssertTrue(videoFiles(in: directories.segments).contains(clip.names[2]), "it may belong to the clip", line: line)
        XCTAssertTrue(try tombstones(directories).contains(clip.names[1]), "the manifest may name it", line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clip.directory.path), line: line)
        XCTAssertFalse(protection.isIdle, "it is tried again", line: line)
        await waitUntil { !protection.status.isExporting }
    }

    @MainActor
    func testNothingIsLetGoAfterARelaunchWhileADirectoryCannotBeRemoved() async throws {
        for (isManifestLost, isHidden) in [(false, true), (true, true), (false, false), (true, false)] {
            for isRepaired in [false, true] {
                let directories = try FootageDirectories()
                defer { directories.remove() }
                let clip = try makeClip(in: directories, isManifestLost: isManifestLost)
                let faults = Faults()
                let hidden = clip.directory.appendingPathComponent(".hidden")
                let path = directories.protected.path
                var protection = launch(directories, faults) { _ in
                    faults.isDiskFull = true
                    if isHidden {
                        try Data().write(to: hidden)
                    } else {
                        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path)
                    }
                }
                protection.saveIncomplete()
                await waitUntil { protection.savedCount == 1 && !protection.status.isExporting }
                try await assertNothingIsLetGo(protection, clip, directories)
                XCTAssertFalse(FileManager.default.fileExists(atPath: clip.manifest.path))

                for _ in 1...2 {
                    protection = launch(directories, faults)
                    XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1))
                    try await assertNothingIsLetGo(protection, clip, directories)
                }
                faults.isDiskFull = false
                if isHidden {
                    try FileManager.default.removeItem(at: hidden)
                } else {
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
                }
                if isRepaired {
                    try clip.content.write(to: clip.manifest)
                    protection.exportPending()
                    XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1))
                    XCTAssertEqual(try protectedNames(directories), [clip.names[2]])
                } else {
                    faults.now += 29
                    try await assertNothingIsLetGo(protection, clip, directories)
                    faults.now += 1
                    protection.exportPending()
                    XCTAssertEqual(protection.status, FootageStatus(recoveredSegments: 1))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: clip.directory.path))
                    protection.discardRecovered()
                    XCTAssertEqual(videoFiles(in: directories.root), [])
                }
                XCTAssertTrue(protection.isIdle)
            }
        }
    }

    private func setPermissions(_ permissions: Int, _ directories: FootageDirectories) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: directories.protected.path)
    }

    /// There is just enough space to write down that a whole clip is saved, and its directory cannot be removed.
    @MainActor
    func testASavedClipIsOverAfterARelaunchWhateverBecomesOfItsDirectory() async throws {
        for isHidden in [true, false] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let faults = Faults()
            let files = ["a.mov", "b.mov"].map(directories.segments.appendingPathComponent)
            for file in files { try Data([1]).write(to: file) }
            let metadata = ClipMetadata(trigger: .collision, startDate: faults.now, segmentCount: 1, duration: 1)
            let directory = directories.protected.appendingPathComponent(metadata.directoryName())
            var protection = launch(directories, faults, isRecovering: false) { _ in
                faults.writesUntilFull = 1
                if isHidden { try Data().write(to: directory.appendingPathComponent(".hidden")) }
                if !isHidden { try self.setPermissions(0o555, directories) }
            }
            XCTAssertNotNil(protection.protect([.file(files[0])], metadata: metadata, location: nil, isOpen: false))
            protection.exportPending()
            await waitUntil { protection.savedCount == 1 && !protection.status.isExporting }
            for isFull in [true, false] {
                faults.writesUntilFull = isFull ? 0 : .max
                if !isFull { try setPermissions(0o755, directories) }
                protection = launch(directories, faults)
                XCTAssertEqual([protection.status.recoveredSegments, protection.status.incompleteClips], [1, 0])
                XCTAssertEqual(FileManager.default.fileExists(atPath: directory.path), isFull || isHidden)
            }
            XCTAssertEqual(protection.status, FootageStatus(recoveredSegments: 1))
            XCTAssertTrue(protection.isIdle)
        }
    }

    /// Nothing but an empty directory is left when the app is launched, or only a deleted segment in it.
    @MainActor
    func testADirectoryThatCannotBeRemovedAtLaunchHasToWaitLikeAnyOther() async throws {
        for (isEmpty, end) in [true, false].flatMap({ isEmpty in ([nil] + End.allCases).map { (isEmpty, $0) } }) {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let clip = try makeClip(in: directories, isManifestLost: true)
            let faults = Faults()
            for name in clip.names.prefix(isEmpty ? 2 : 1) {
                try FileManager.default.removeItem(at: clip.directory.appendingPathComponent(name))
            }
            XCTAssertEqual(try protectedNames(directories), isEmpty ? [] : [clip.names[1]])
            if end != nil { try setPermissions(0o555, directories) }
            let protection = launch(directories, faults, isRecovering: !isEmpty)
            try setPermissions(0o755, directories)
            faults.now += end == nil ? 0 : 1
            if isEmpty { protection.recoverSegments(from: directories.segments) }
            if let end {
                try await assertNothingIsLetGo(protection, clip, directories)
                try await check(end, protection, clip, directories, faults)
            }
            XCTAssertEqual(protection.status.recoveredSegments, end == .repaired ? 0 : 1)
            XCTAssertTrue(protection.isIdle)
        }
    }

    /// What else happens before the clip is due.
    private enum Event { case deletion, otherManifest, otherIsDue }
    private enum End: CaseIterable { case due, repaired, requested }

    @MainActor
    func testDeletingTheLoopDoesNotMakeASavedClipDueSooner() async throws { try await saveAPart(.deletion) }

    @MainActor
    func testTheManifestOfAnotherClipDoesNotMakeASavedClipDueSooner() async throws { try await saveAPart(.otherManifest) }

    @MainActor
    func testAnotherClipThatIsDueDoesNotMakeASavedClipDueSooner() async throws { try await saveAPart(.otherIsDue) }

    /// The directory can be cleared again right after the first attempt.
    @MainActor
    private func saveAPart(_ event: Event) async throws {
        for end in End.allCases {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let faults = Faults()
            let loop = makeLoop(in: directories)
            let stuck = Segment()
            loop.handle(.started(stuck))
            let other = event == .otherIsDue ? try makeClip(0, in: directories) : nil
            let clip = try makeClip(1, in: directories)
            let last = event == .otherManifest ? try makeClip(2, in: directories) : nil

            let ids = [clip, other].compactMap { $0?.directory.lastPathComponent }
            var saved: [String] = []
            let protection = launch(directories, faults) { name in
                saved.append(name)
                // Photos does not get to the last one.
                if name == last?.names[0] { throw FileProtectionManager.SaveError.photosAccessDenied }
                if name == clip.names[0], event == .otherIsDue { faults.now += 29 }
                if name == clip.names[0], event == .deletion { loop.discardAllSegments() }
                (faults.isDiskFull, faults.stuck) = (true, Set(ids))
            }
            protection.onExportFinished = { _ in (faults.isDiskFull, faults.stuck) = (false, []) }
            protection.saveIncomplete()
            let count = event == .deletion ? 1 : 2
            await waitUntil { saved.count == count && !protection.status.isExporting }
            if event == .deletion { XCTAssertTrue(try tombstones(directories).contains(stuck.filename)) }
            XCTAssertEqual(try Data(contentsOf: clip.manifest), Data("{".utf8))
            try await assertNothingIsLetGo(protection, clip, directories)

            faults.now += 1
            if let last { try last.content.write(to: last.manifest) }
            try await assertNothingIsLetGo(protection, clip, directories)
            protection.retryExports(isRequested: false)
            try await assertNothingIsLetGo(protection, clip, directories)
            XCTAssertEqual(try Data(contentsOf: clip.manifest), Data("{".utf8), "not replaced by a guess")
            if let other { XCTAssertFalse(FileManager.default.fileExists(atPath: other.directory.path), "that one was due") }

            try await check(end, protection, clip, directories, faults)
        }
    }

    @MainActor
    private func check(
        _ end: End, _ protection: FileProtectionManager, _ clip: Clip, _ directories: FootageDirectories, _ faults: Faults
    ) async throws {
        switch end {
        case .due:
            faults.now += 28
            try await assertNothingIsLetGo(protection, clip, directories)
            faults.now += 1
            protection.exportPending()
            XCTAssertFalse(FileManager.default.fileExists(atPath: clip.directory.path))
        case .requested:
            protection.retryExports()
            XCTAssertFalse(FileManager.default.fileExists(atPath: clip.directory.path))
        case .repaired:
            try clip.content.write(to: clip.manifest)
            protection.exportPending()
            XCTAssertTrue(try protectedNames(directories).contains(clip.names[2]))
            XCTAssertFalse(videoFiles(in: directories.segments).contains(clip.names[2]))
        }
        await waitUntil { !protection.status.isExporting }
    }
}
