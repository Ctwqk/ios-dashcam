import DashCamCore
import XCTest

/// Clips the user decides about while a writer is still busy, and footage of which nobody knows the order.
/// The files here are not real videos.
final class UncertainFootageTests: XCTestCase {
    // MARK: - Writers that are late

    @MainActor
    func testNothingOfADeletedClipComesBackWhenItsWriterIsDone() async throws {
        let error = CocoaError(.fileWriteOutOfSpace)
        let outcomes: [(Segment) -> SegmentEvent] = [{ .finished($0) }, { .lost($0, error) }, { .empty($0) }]
        for outcome in outcomes {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let protection = makeProtection(directories) { _ in XCTFail("nothing here can be played") }
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
            _ = try addSegments(1, to: loop, in: directories)
            let stuck = Segment()
            let file = directories.segments.appendingPathComponent(stuck.filename)
            try Data([1]).write(to: file)
            loop.handle(.started(stuck))
            loop.beginClip(.collision, location: nil, in: protection)
            XCTAssertNotNil(loop.endClip(.collision))

            protection.discardIncomplete()
            XCTAssertEqual(protection.status, FootageStatus())
            XCTAssertEqual(videoFiles(in: directories.root), [], "what the writer has written so far is deleted, too")

            // The writer is done after all, and leaves a file. It is gone as soon as the writer has been heard.
            try Data([1]).write(to: file)
            loop.handle(outcome(stuck))
            XCTAssertEqual(videoFiles(in: directories.root), [])
            XCTAssertTrue(loop.segments.isEmpty)
            XCTAssertEqual(try tombstones(directories), [])

            // The next clip has nothing to do with it.
            let next = try addSegments(1, to: loop, in: directories)
            loop.beginClip(.manual, location: nil, in: protection)
            let clip = try XCTUnwrap(loop.endClip(.manual))
            XCTAssertEqual(protection.condition(of: clip), .complete)
            XCTAssertEqual(try protectedNames(directories), next)
        }
    }

    /// The late segment of a deleted clip or loop cannot be deleted, or the app is closed before its writer is done.
    @MainActor
    func testDeletedFootageDoesNotComeBackAtTheNextLaunch() async throws {
        for (isClip, isDelivered) in [(true, true), (true, false), (false, true), (false, false)] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let faults = Faults()
            let fileSystem = makeFileSystem(faults)
            func launch() -> FileProtectionManager {
                FileProtectionManager(
                    directory: directories.protected, exportDirectory: directories.exports, fileSystem: fileSystem,
                    saveToPhotos: { _, _, _ in XCTFail("the user has deleted it") }
                )
            }
            var protection = launch()
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments, fileSystem: fileSystem)
            let finished = try addSegments(1, to: loop, in: directories)
            let stuck = Segment()
            loop.handle(.started(stuck))
            if isClip {
                loop.beginClip(.collision, location: nil, in: protection)
                XCTAssertNotNil(loop.endClip(.collision))
                protection.discardIncomplete()
                XCTAssertEqual(videoFiles(in: directories.root), [])
                faults.undeletable = [stuck.filename]
            } else {
                faults.undeletable = [stuck.filename, finished[0]]
                loop.discardAllSegments()
            }
            try Data([1]).write(to: directories.segments.appendingPathComponent(stuck.filename))
            if isDelivered { loop.handle(.finished(stuck)) }
            XCTAssertTrue(loop.segments.isEmpty)
            let left = Set(isClip ? [stuck.filename] : [stuck.filename, finished[0]])
            XCTAssertEqual(try tombstones(directories), left)

            for _ in 1...2 {
                protection = launch()
                protection.recoverSegments(from: directories.segments)
                XCTAssertEqual(protection.status, FootageStatus())
                XCTAssertEqual(Set(videoFiles(in: directories.segments)), left, "it still cannot be deleted")
                XCTAssertEqual(videoFiles(in: directories.protected), [])
            }
            faults.undeletable = []
            protection = launch()
            protection.recoverSegments(from: directories.segments)
            XCTAssertEqual(protection.status, FootageStatus())
            XCTAssertEqual(videoFiles(in: directories.root), [])
            XCTAssertEqual(try tombstones(directories), [])
        }
    }

    /// The writer of a loop the user has discarded is done only after the next clip was saved, and its file cannot be deleted.
    @MainActor
    func testTheNextClipDoesNotWaitForADiscardedSegment() async throws {
        for (trigger, isDelivered) in [(ClipMetadata.Trigger.manual, true), (.manual, false), (.collision, true)] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let faults = Faults()
            var saved: [String] = []
            func launch() -> FileProtectionManager {
                FileProtectionManager(
                    directory: directories.protected, exportDirectory: directories.exports,
                    fileSystem: makeFileSystem(faults), inspect: { _ in true },
                    saveToPhotos: { file, _, _ in saved.append(file.lastPathComponent) }
                )
            }
            var protection = launch()
            let loop = LoopBufferManager(
                config: DashcamConfig(), directory: directories.segments, fileSystem: makeFileSystem(faults)
            )
            let discarded = Segment()
            loop.handle(.started(discarded))
            loop.discardAllSegments()

            let next = Segment()
            loop.handle(.started(next))
            try Data([1]).write(to: directories.segments.appendingPathComponent(next.filename))
            loop.handle(.finished(next))
            loop.beginClip(trigger, location: nil, in: protection)
            let clip = try XCTUnwrap(loop.endClip(trigger))
            XCTAssertEqual(protection.condition(of: clip), .complete, "nothing is missing")
            XCTAssertEqual(try protectedClips(directories).flatMap(\.expectedFiles), [next.filename])

            faults.undeletable = [discarded.filename]
            try Data([1]).write(to: directories.segments.appendingPathComponent(discarded.filename))
            if isDelivered { loop.handle(.finished(discarded)) }
            XCTAssertEqual(try tombstones(directories), [discarded.filename])

            protection = launch()
            protection.recoverSegments(from: directories.segments)
            XCTAssertEqual(protection.status, FootageStatus(waitingClips: 1))
            XCTAssertEqual(try protectedNames(directories), [next.filename])
            protection.exportPending()
            await waitUntil { protection.status == FootageStatus() }
            XCTAssertEqual(saved, [next.filename])
            XCTAssertEqual(videoFiles(in: directories.root), [discarded.filename], "it still cannot be deleted")
            faults.undeletable = []
            protection = launch()
            protection.recoverSegments(from: directories.segments)
            XCTAssertEqual(videoFiles(in: directories.root), [])
        }
    }

    /// The disk is full, so the next launch could not be told that the segment is deleted.
    @MainActor
    func testAClipThatCannotBeDeletedIsStillThereAndSaysSo() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let faults = Faults()
        func launch() -> FileProtectionManager {
            FileProtectionManager(
                directory: directories.protected, exportDirectory: directories.exports, fileSystem: makeFileSystem(faults),
                saveToPhotos: { _, _, _ in XCTFail("the user has deleted it") }
            )
        }
        var protection = launch()
        let loop = LoopBufferManager(
            config: DashcamConfig(), directory: directories.segments, fileSystem: makeFileSystem(faults)
        )
        let finished = try addSegments(1, to: loop, in: directories)
        let stuck = Segment()
        let file = directories.segments.appendingPathComponent(stuck.filename)
        loop.handle(.started(stuck))
        loop.beginClip(.collision, location: nil, in: protection)
        XCTAssertNotNil(loop.endClip(.collision))
        try Data([1]).write(to: file)
        faults.isDiskFull = true
        protection.discardIncomplete()
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, hasUndeletedFootage: true))
        XCTAssertEqual(try protectedNames(directories), finished)
        XCTAssertEqual(videoFiles(in: directories.segments), [stuck.filename])

        // The app is closed before the writer is done.
        faults.isDiskFull = false
        protection = launch()
        protection.recoverSegments(from: directories.segments)
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1), "not recovered as if it were nobody's")
        protection.discardIncomplete()
        XCTAssertEqual(protection.status, FootageStatus())
        XCTAssertEqual(videoFiles(in: directories.root), [])
        protection = launch()
        protection.recoverSegments(from: directories.segments)
        XCTAssertEqual(protection.status, FootageStatus())
    }

    /// The only segment of recovered footage is gone, and the disk is full when that is to be written down.
    @MainActor
    func testRecoveredFootageThatIsGoneIsNotOfferedForSaving() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let faults = Faults()
        func launch() -> FileProtectionManager {
            FileProtectionManager(
                directory: directories.protected, exportDirectory: directories.exports, fileSystem: makeFileSystem(faults),
                saveToPhotos: { _, _, _ in XCTFail("there is nothing to save") }
            )
        }
        let file = directories.segments.appendingPathComponent(Segment().filename)
        try Data([1]).write(to: file)
        faults.isMovingBlocked = true
        launch().recoverSegments(from: directories.segments)
        try FileManager.default.removeItem(at: file)
        faults.isMovingBlocked = false

        faults.writesUntilFull = 1
        let protection = launch()
        protection.recoverSegments(from: directories.segments)
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1))
        protection.saveIncomplete()
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1))
        faults.writesUntilFull = .max
        protection.retryExports()
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1))
        XCTAssertEqual(try protectedClips(directories).map(\.missingFiles), [[file.lastPathComponent]])
        protection.discardIncomplete()
        XCTAssertEqual(protection.status, FootageStatus())
    }

    @MainActor
    func testAClipOfWhichNothingIsHereCanOnlyBeDeleted() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let protection = makeProtection(directories) { _ in XCTFail("there is nothing to save") }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        loop.handle(.started(Segment()))
        loop.beginClip(.manual, location: nil, in: protection)
        XCTAssertNotNil(loop.endClip(.manual))
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1))
        protection.saveIncomplete()
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1, emptyClips: 1), "not waiting to be saved forever")
        protection.discardIncomplete()
        XCTAssertEqual(protection.status, FootageStatus())
    }

    // MARK: - Manifests

    /// Its manifest was damaged at launch, and is back while Photos is busy with what there was of the clip.
    @MainActor
    func testAClipKeepsWhatItsManifestNamesIfThatIsBackDuringASave() async throws {
        for key in ["pending", "awaited"] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let files = [Segment(), Segment()].map { directories.segments.appendingPathComponent($0.filename) }
            for file in files { try Data([1]).write(to: file) }
            let (manifest, content) = try makeClip(of: files, lastIs: key, directories)

            let photos = SlowPhotos()
            let protection = FileProtectionManager(
                directory: directories.protected, exportDirectory: directories.exports, inspect: { _ in true },
                saveToPhotos: { file, _, _ in await photos.save(file) }
            )
            protection.recoverSegments(from: directories.segments)
            protection.saveIncomplete()
            await waitUntil { photos.isBusy }
            try content.write(to: manifest)
            photos.finish()
            if key == "awaited" {
                await waitUntil { protection.status == FootageStatus(incompleteClips: 1) }
                XCTAssertEqual(photos.saved, [files[0].lastPathComponent])
                let id = manifest.deletingLastPathComponent().lastPathComponent
                XCTAssertEqual(try protectedClips(directories).map(\.id), [id])
                XCTAssertEqual(try protectedNames(directories), [files[1].lastPathComponent])
                protection.saveIncomplete()
            }
            await waitUntil { protection.status == FootageStatus() }
            XCTAssertEqual(photos.saved, files.map(\.lastPathComponent))
            XCTAssertEqual(videoFiles(in: directories.root), [])
        }
    }

    // MARK: - Order

    /// Two segments of an earlier version: either the clock was set back an hour between them, or the first writer was slow.
    @MainActor
    func testSegmentsInAnUncertainOrderAreNotMerged() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let files = ["seg_20260319_142355_AB12CD34.mov", "seg_20260319_132455_AB12CD35.mov"]
        for (index, name) in files.enumerated() {
            let file = directories.segments.appendingPathComponent(name)
            try Data([1]).write(to: file)
            let date = Date(timeIntervalSince1970: 1_773_930_235 + Double(index) * 60)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        var saved: [String] = []
        var dates: [Date] = []
        var isFull = true
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports,
            backoff: RetryBackoff(base: 3600, cap: 3600), inspect: { _ in true },
            saveToPhotos: { file, date, _ in
                if isFull, !saved.isEmpty { throw FileProtectionManager.SaveError.photosSaveFailed }
                saved.append(file.lastPathComponent)
                dates.append(date)
            }
        )
        var reports: [ExportReport] = []
        protection.onExportFinished = { reports.append($0) }
        protection.recoverSegments(from: directories.segments)
        protection.saveRecovered()

        // What is saved is not saved again, and the rest is not forgotten.
        await waitUntil { protection.status.waitingReason != nil && !protection.status.isExporting }
        XCTAssertEqual(saved, [files[0]])
        XCTAssertEqual(reports.map(\.isPartial), [true])
        XCTAssertEqual(protection.status.waitingClips, 1)
        XCTAssertEqual(protection.savedCount, 0)
        XCTAssertEqual(videoFiles(in: directories.protected), [files[1]])
        isFull = false
        protection.retryExports()
        await waitUntil { protection.status == FootageStatus() }
        XCTAssertEqual(saved, files)
        XCTAssertEqual(protection.savedCount, 1)
        XCTAssertEqual(dates, files.compactMap { SegmentNaming.parseSegmentFilename($0)?.startTime }, "each has its own")
        XCTAssertEqual(videoFiles(in: directories.root), [])
    }

    /// Los Angeles, 2026-11-01: recorded at 01:59:30 PDT, and at 01:00:30 PST by a writer that was done sooner. Names and time
    /// stamps agree on the wrong order.
    @MainActor
    func testSegmentsOfAnEarlierVersionAreNeverMergedWithoutAManifest() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let files = [("seg_20261101_015930_AAAAAAAA.mov", 42.0), ("seg_20261101_010030_BBBBBBBB.mov", 37.0)]
        for (name, finished) in files {
            let file = directories.segments.appendingPathComponent(name)
            try Data([1]).write(to: file)
            let date = Date(timeIntervalSince1970: 1_793_523_600 + finished) // 09:00:00Z
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        var saved: Set<String> = []
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports, inspect: { _ in true },
            saveToPhotos: { file, _, _ in saved.insert(file.lastPathComponent) }
        )
        protection.recoverSegments(from: directories.segments)
        XCTAssertEqual(protection.status, FootageStatus(recoveredSegments: 2))
        protection.saveRecovered()
        await waitUntil { protection.status == FootageStatus() }
        XCTAssertEqual(saved, Set(files.map(\.0)), "one video for each")
    }

    // MARK: - Helpers

    private final class Faults: @unchecked Sendable {
        /// Which files cannot be deleted at the moment.
        var undeletable: Set<String> = []
        var isMovingBlocked = false
        /// The disk is full after this many lists and manifests.
        var writesUntilFull = Int.max
        var isDiskFull: Bool {
            get { writesUntilFull == 0 }
            set { writesUntilFull = newValue ? 0 : .max }
        }
    }

    private func makeFileSystem(_ faults: Faults) -> ClipFileSystem {
        ClipFileSystem(
            move: { file, destination in
                if faults.isMovingBlocked { throw CocoaError(.fileWriteUnknown) }
                try ClipFileSystem.live.move(file, destination)
            },
            write: { data, file in
                if faults.isDiskFull { throw CocoaError(.fileWriteOutOfSpace) }
                faults.writesUntilFull -= 1
                try ClipFileSystem.live.write(data, file)
            },
            remove: { file in
                if faults.undeletable.contains(file.lastPathComponent) { throw CocoaError(.fileWriteUnknown) }
                try ClipFileSystem.live.remove(file)
            }
        )
    }

    /// The names on the list of deleted segments.
    private func tombstones(_ directories: FootageDirectories) throws -> Set<String> {
        let list = directories.root.appendingPathComponent("deleted-segments.json")
        guard FileManager.default.fileExists(atPath: list.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: list))
    }
}

// MARK: - Clips of which only a part is saved

extension UncertainFootageTests {
    /// While Photos is busy with the first segment, the manifest is back and names the third one, which cannot be moved right
    /// now. The second one cannot be played.
    @MainActor
    func testASegmentThatWasNotLookedAtIsNotDeletedWithADamagedOne() async throws {
        for key in ["pending", "awaited"] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let files = [Segment(), Segment(), Segment()].map { directories.segments.appendingPathComponent($0.filename) }
            for file in files { try Data([1]).write(to: file) }
            let names = files.map(\.lastPathComponent)
            let (manifest, content) = try makeClip(of: files, lastIs: key, directories)

            let photos = SlowPhotos()
            let faults = Faults()
            let protection = FileProtectionManager(
                directory: directories.protected, exportDirectory: directories.exports,
                backoff: RetryBackoff(base: 3600, cap: 3600), fileSystem: makeFileSystem(faults),
                inspect: { $0.lastPathComponent != names[1] }, saveToPhotos: { file, _, _ in await photos.save(file) }
            )
            protection.recoverSegments(from: directories.segments)
            protection.saveIncomplete()
            await waitUntil { photos.isBusy }
            faults.isMovingBlocked = true
            try content.write(to: manifest)
            photos.finish()
            await waitUntil { photos.saved == [names[0]] && !protection.status.isExporting }
            XCTAssertEqual(protection.status.waitingClips, 1)
            XCTAssertNotNil(protection.status.waitingReason)
            XCTAssertEqual(protection.status.unreadableSegments, 0)
            protection.discardUnreadable()
            XCTAssertEqual(videoFiles(in: directories.segments), [names[2]])
            XCTAssertEqual(try protectedNames(directories), [names[1]])

            faults.isMovingBlocked = false
            protection.retryExports()
            if key == "awaited" {
                XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1))
                protection.saveIncomplete()
            }
            await waitUntil { protection.status == FootageStatus(unreadableSegments: 1) }
            XCTAssertEqual(photos.saved, [names[0], names[2]])
            XCTAssertEqual(try protectedNames(directories), [names[1]])
            protection.discardUnreadable()
            XCTAssertEqual(protection.status, FootageStatus())
            XCTAssertEqual(videoFiles(in: directories.root), [])
        }
    }

    /// Without a manifest, the segments of an earlier version are saved one by one. The user has said so once.
    @MainActor
    func testTheRestOfAClipWithoutAManifestNeedsNoSecondDecision() async throws {
        for (damage, isPlayable) in [("{", true), ("{", false), (nil, true), (nil, false)] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let names = ["seg_20260319_142355_AB12CD34.mov", "seg_20260319_142455_AB12CD35.mov"]
            let clip = directories.protected.appendingPathComponent("dashcam_collision_20260319_142355")
            try FileManager.default.createDirectory(at: clip, withIntermediateDirectories: true)
            for name in names { try Data([1]).write(to: clip.appendingPathComponent(name)) }
            if let damage { try Data(damage.utf8).write(to: clip.appendingPathComponent("clip.json")) }
            var attempts: [String] = []
            let protection = FileProtectionManager(
                directory: directories.protected, exportDirectory: directories.exports,
                backoff: RetryBackoff(base: 0.1, cap: 0.1), inspect: { isPlayable || $0.lastPathComponent != names[1] },
                saveToPhotos: { file, _, _ in
                    attempts.append(file.lastPathComponent)
                    if attempts.count == 2 { throw FileProtectionManager.SaveError.photosSaveFailed }
                }
            )
            protection.recoverSegments(from: directories.segments)
            XCTAssertEqual(protection.status.incompleteClips + protection.status.recoveredSegments, 1)
            protection.saveIncomplete()
            await waitUntil { protection.status == FootageStatus(unreadableSegments: isPlayable ? 0 : 1) }
            XCTAssertEqual(attempts, isPlayable ? [names[0], names[1], names[1]] : [names[0]])
            XCTAssertEqual(videoFiles(in: directories.root), isPlayable ? [] : [names[1]])
        }
    }

    /// A clip with a damaged manifest, and the content that names the last file, which is not in the clip, under `key`.
    @MainActor
    private func makeClip(of files: [URL], lastIs key: String, _ directories: FootageDirectories) throws -> (URL, Data) {
        let metadata = ClipMetadata(trigger: .collision, startDate: Date(), segmentCount: files.count, duration: 1)
        let id = try XCTUnwrap(makeProtection(directories) { _ in }.protect(
            files.dropLast().map(ClipPart.file) + files.suffix(1).map(ClipPart.awaited),
            metadata: metadata, location: nil, isOpen: false
        ))
        let manifest = directories.protected.appendingPathComponent(id).appendingPathComponent("clip.json")
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        for other in ["pending", "awaited"] { json[other] = other == key ? files.suffix(1).map(\.lastPathComponent) : [] }
        try Data("{".utf8).write(to: manifest)
        return (manifest, try JSONSerialization.data(withJSONObject: json))
    }
}

/// The first video is not saved before `finish()`.
@MainActor
private final class SlowPhotos {
    private(set) var saved: [String] = []
    private var first: CheckedContinuation<Void, Never>?
    var isBusy: Bool { first != nil }

    func save(_ file: URL) async {
        if saved.isEmpty { await withCheckedContinuation { first = $0 } }
        saved.append(file.lastPathComponent)
    }

    func finish() {
        first?.resume()
        first = nil
    }
}
