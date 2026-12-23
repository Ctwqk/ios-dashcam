import AVFoundation
import DashCamCore
import XCTest

/// Protecting footage and deciding what may be saved. The files here are not real videos.
final class FootageProtectionTests: XCTestCase {
    @MainActor
    func testProtectingTakesTheFootageOutOfTheLoop() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        let protection = makeProtection(directories) { _ in XCTFail("nothing was exported yet") }
        let before = try addSegments(2, to: loop, in: directories)

        loop.beginClip(.collision, location: nil, in: protection)

        XCTAssertTrue(loop.segments.isEmpty)
        XCTAssertEqual(protection.status.waitingClips, 1)
        // The segment with the impact joins the same clip; whatever the loop does later concerns neither.
        let impact = try addSegments(1, to: loop, in: directories)
        protection.retryExports()
        XCTAssertFalse(protection.status.isExporting, "the clip is still open")
        let clip = try XCTUnwrap(loop.endClip(.collision))
        loop.updateMaxSegments(1)
        loop.discardAllSegments()
        XCTAssertEqual(protection.condition(of: clip), .complete)
        XCTAssertEqual(try protectedClips(directories).map(\.id), [clip])
        XCTAssertEqual(try protectedNames(directories), before + impact)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directories.segments.path), [])
    }

    @MainActor
    func testSavingAFullLoopKeepsTheOldestSegment() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        let protection = makeProtection(directories) { _ in }
        loop.updateMaxSegments(15)
        let full = try addSegments(15, to: loop, in: directories)

        loop.beginClip(.manual, location: nil, in: protection)
        let last = try addSegments(1, to: loop, in: directories)
        XCTAssertNotNil(loop.endClip(.manual))

        XCTAssertEqual(try protectedNames(directories), full + last)
        // The next session starts with an ordinary loop.
        XCTAssertNil(loop.endClip(.manual))
        _ = try addSegments(1, to: loop, in: directories)
        XCTAssertEqual(loop.segments.count, 1)
    }

    @MainActor
    func testAShrinkingLoopTakesNothingFromASave() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        let protection = makeProtection(directories) { _ in }
        loop.updateMaxSegments(15)
        let full = try addSegments(15, to: loop, in: directories)

        loop.beginClip(.manual, location: nil, in: protection)
        loop.enforceQuota(freeBytes: 0, bufferBytes: 1_000_000_000)
        loop.updateMaxSegments(1)
        // One that was still being finished when recording stopped, and the last one.
        let last = try addSegments(2, to: loop, in: directories)
        loop.endClip(.manual)

        XCTAssertEqual(try protectedNames(directories), full + last)
    }

    @MainActor
    func testClipsEndOnlyForTheirOwnTrigger() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        let protection = makeProtection(directories) { _ in }
        loop.beginClip(.collision, location: nil, in: protection)
        // The user stops and saves while the collision is being handled.
        loop.beginClip(.manual, location: nil, in: protection)
        XCTAssertNil(loop.endClip(.manual))
        _ = try addSegments(1, to: loop, in: directories)
        XCTAssertNotNil(loop.endClip(.collision))
        XCTAssertEqual(try protectedClips(directories).map(\.trigger), [.collision])
        loop.beginClip(.manual, location: nil, in: protection)
        XCTAssertNil(loop.endClip(.manual), "there was no footage for it")
    }

    @MainActor
    func testACollisionWithoutItsImpactSegmentIsSavedOnlyAfterThatWasMoved() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let faults = Faults()
        var inspected: [String] = []
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports,
            backoff: RetryBackoff(base: 3600, cap: 3600),
            fileSystem: ClipFileSystem(contents: ClipFileSystem.live.contents, move: { file, destination in
                if faults.unmovable.contains(file.lastPathComponent) { throw CocoaError(.fileWriteUnknown) }
                try ClipFileSystem.live.move(file, destination)
            }),
            inspect: { file in
                inspected.append(file.lastPathComponent)
                return false
            },
            saveToPhotos: { _, _, _ in XCTFail("nothing here can be played") }
        )
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        let before = try addSegments(1, to: loop, in: directories)
        loop.beginClip(.collision, location: nil, in: protection)
        let impact = Segment()
        faults.unmovable = [impact.filename]
        try Data([1]).write(to: directories.segments.appendingPathComponent(impact.filename))
        loop.handle(.finished(impact))
        let clip = try XCTUnwrap(loop.endClip(.collision))

        XCTAssertEqual(protection.condition(of: clip), .retrying)
        protection.exportPending()
        protection.retryExports()
        XCTAssertFalse(protection.status.isExporting)
        XCTAssertEqual(protection.status.waitingClips, 1)
        XCTAssertNotNil(protection.status.waitingReason)
        // The loop goes on, but the segment is not its business any more.
        loop.updateMaxSegments(1)
        _ = try addSegments(2, to: loop, in: directories)
        loop.discardAllSegments()
        XCTAssertEqual(videoFiles(in: directories.segments).filter { $0 == impact.filename }.count, 1)

        faults.unmovable = []
        protection.retryExports()
        await waitUntil { protection.status == FootageStatus(unreadableSegments: 2) }
        XCTAssertEqual(inspected, before + [impact.filename])
    }

    // MARK: - Writers that fail or get stuck

    /// The segment with the impact, or the last one before a manual save, is lost: what there is stays protected, and is
    /// neither saved nor reported as if it were everything.
    @MainActor
    func testAClipWhoseWriterFailedIsKeptAndSaysThatItIsIncomplete() async throws {
        for trigger in [ClipMetadata.Trigger.collision, .manual] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            var saved = 0
            let protection = FileProtectionManager(
                directory: directories.protected, exportDirectory: directories.exports,
                inspect: { _ in true }, saveToPhotos: { _, _, _ in saved += 1 }
            )
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
            let before = try addSegments(1, to: loop, in: directories)
            let last = Segment()
            loop.handle(.started(last))
            loop.beginClip(trigger, location: nil, in: protection)
            loop.handle(.lost(last, CocoaError(.fileWriteOutOfSpace)))
            let clip = try XCTUnwrap(loop.endClip(trigger))

            XCTAssertEqual(protection.condition(of: clip), .incomplete)
            protection.retryExports()
            XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1))
            XCTAssertEqual(try protectedNames(directories), before)
            XCTAssertEqual(saved, 0)

            var reports: [ExportReport] = []
            protection.onExportFinished = { reports.append($0) }
            protection.saveIncomplete()
            await waitUntil { protection.status == FootageStatus() }
            XCTAssertEqual(saved, 1)
            XCTAssertEqual(reports.map(\.savedSegments), [1])
            XCTAssertEqual(reports.map(\.isPartial), [true])
        }
    }

    @MainActor
    func testASegmentThatIsFinishedAfterTheTimeoutStillJoinsItsClip() async throws {
        for trigger in [ClipMetadata.Trigger.collision, .manual] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let protection = makeProtection(directories) { _ in XCTFail("nothing here can be played") }
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
            let before = try addSegments(1, to: loop, in: directories)
            let stuck = Segment()
            loop.handle(.started(stuck))
            loop.beginClip(trigger, location: nil, in: protection)
            let next = Segment()
            loop.handle(.started(next))
            let clip = try XCTUnwrap(loop.endClip(trigger, through: stuck.startTime))
            XCTAssertEqual(protection.condition(of: clip), .incomplete)
            protection.exportPending()
            XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1))

            // Recording goes on, and there is another event before the stuck segment comes.
            try finish(next, in: loop, directories)
            loop.beginClip(.collision, location: nil, in: protection)
            let other = try XCTUnwrap(loop.endClip(.collision))
            XCTAssertNotEqual(other, clip)
            XCTAssertEqual(protection.condition(of: other), .complete)
            try finish(stuck, in: loop, directories)
            XCTAssertEqual(protection.condition(of: clip), .complete)
            XCTAssertEqual(try protectedClips(directories).first { $0.id == clip }?.files.map(\.lastPathComponent),
                           before + [stuck.filename])
            XCTAssertTrue(loop.segments.isEmpty)
            // Both were tried without asking anybody.
            await waitUntil { protection.status == FootageStatus(unreadableSegments: 3) }
        }
    }

    @MainActor
    func testAGapInTheLoopMakesAClipIncompleteUntilItLeavesTheLoop() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let protection = makeProtection(directories) { _ in }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        loop.updateMaxSegments(2)
        let error = CocoaError(.fileWriteOutOfSpace)
        _ = try addSegments(1, to: loop, in: directories)
        for _ in 0..<3 { loop.handle(.lost(Segment(), error)) }
        _ = try addSegments(1, to: loop, in: directories)
        loop.beginClip(.collision, location: nil, in: protection)
        let clip = try XCTUnwrap(loop.endClip(.collision))
        XCTAssertEqual(protection.condition(of: clip), .incomplete)
        XCTAssertEqual(try protectedClips(directories).first?.missingFiles.count, 1, "one gap")

        loop.handle(.lost(Segment(), error))
        loop.handle(.started(Segment()))
        _ = try addSegments(3, to: loop, in: directories)
        loop.beginClip(.manual, location: nil, in: protection)
        XCTAssertEqual(protection.condition(of: try XCTUnwrap(loop.endClip(.manual))), .complete, "older than the loop")
        // A writer fails, and none can be started before the impact, nor before the one after that.
        _ = try addSegments(1, to: loop, in: directories)
        loop.handle(.lost(Segment(), error))
        loop.beginClip(.collision, location: nil, in: protection)
        XCTAssertEqual(protection.condition(of: try XCTUnwrap(loop.endClip(.collision))), .incomplete)
        loop.beginClip(.collision, location: nil, in: protection)
        let working = Segment()
        loop.handle(.started(working))
        try finish(working, in: loop, directories)
        XCTAssertEqual(protection.condition(of: try XCTUnwrap(loop.endClip(.collision))), .incomplete)
        // This one fails when the next is recording already, so the next collision lacks nothing.
        let failing = Segment()
        loop.handle(.started(failing))
        loop.beginClip(.collision, location: nil, in: protection)
        let next = Segment()
        loop.handle(.started(next))
        loop.handle(.lost(failing, error))
        let lost = try XCTUnwrap(loop.endClip(.collision, through: failing.startTime))
        XCTAssertEqual(protection.condition(of: lost), .incomplete, "nothing came of it, and that is not forgotten")
        loop.beginClip(.collision, location: nil, in: protection)
        try finish(next, in: loop, directories)
        XCTAssertEqual(protection.condition(of: try XCTUnwrap(loop.endClip(.collision))), .complete)
    }

    @MainActor
    func testAnEmptySegmentIsNotMissing() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let protection = makeProtection(directories) { _ in }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        _ = try addSegments(1, to: loop, in: directories)
        let last = Segment()
        loop.handle(.started(last))
        loop.beginClip(.manual, location: nil, in: protection)
        loop.handle(.empty(last))
        XCTAssertEqual(protection.condition(of: try XCTUnwrap(loop.endClip(.manual))), .complete)
    }

    @MainActor
    func testADiscardedSegmentIsDeletedEvenIfItComesLate() throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        let stuck = Segment()
        loop.handle(.started(stuck))
        loop.discardAllSegments()
        try finish(stuck, in: loop, directories)
        XCTAssertTrue(loop.segments.isEmpty)
        XCTAssertEqual(videoFiles(in: directories.segments), [])
    }

    func testAPartialSaveIsNeverReportedAsAFullOne() {
        for trigger in ClipMetadata.Trigger.allCases {
            XCTAssertNil(ExportReport(trigger: trigger, savedSegments: 0, isPartial: true).message)
            let full = ExportReport(trigger: trigger, savedSegments: 2, isPartial: false).message
            let partial = ExportReport(trigger: trigger, savedSegments: 2, isPartial: true).message
            XCTAssertNotNil(partial)
            XCTAssertNotEqual(full, partial)
        }
    }

    @MainActor
    func testASegmentThatCannotBeReadForAMomentIsNotDamaged() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let segment = directories.segments.appendingPathComponent(Segment().filename)
        try Data([1]).write(to: segment)
        var inspections = 0
        var saved: [String] = []
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports,
            backoff: RetryBackoff(base: 3600, cap: 3600),
            inspect: { _ in
                inspections += 1
                if inspections == 1 { throw AVError(.mediaServicesWereReset) }
                return true
            },
            saveToPhotos: { file, _, _ in saved.append(file.lastPathComponent) }
        )
        protect([segment], in: protection)
        protection.exportPending()
        await waitUntil { protection.status.waitingReason != nil && !protection.status.isExporting }
        XCTAssertEqual(protection.status.waitingClips, 1)
        XCTAssertEqual(protection.status.unreadableSegments, 0)
        XCTAssertEqual(saved, [])
        XCTAssertEqual(videoFiles(in: directories.protected), [segment.lastPathComponent])

        protection.retryExports()
        await waitUntil { protection.status == FootageStatus() }
        XCTAssertEqual(inspections, 2)
        XCTAssertEqual(saved, [segment.lastPathComponent])
        XCTAssertEqual(videoFiles(in: directories.protected), [])
    }

    func testOnlyErrorsAboutTheContentMeanDamage() async throws {
        for code in [AVError.Code.fileFormatNotRecognized, .fileFailedToParse, .invalidSourceMedia, .decodeFailed] {
            XCTAssertTrue(FileProtectionManager.isDamage(AVError(code)))
        }
        for code in [AVError.Code.mediaServicesWereReset, .outOfMemory, .unknown] {
            XCTAssertFalse(FileProtectionManager.isDamage(AVError(code)))
        }
        XCTAssertFalse(FileProtectionManager.isDamage(CocoaError(.fileReadUnknown)))

        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("empty.mov")
        do {
            _ = try await FileProtectionManager.isPlayable(file)
            XCTFail("a file that cannot be found is not known to be damaged")
        } catch {}
        try Data().write(to: file)
        let isPlayable = try await FileProtectionManager.isPlayable(file)
        XCTAssertFalse(isPlayable)
    }

    // MARK: - Helpers

    /// Which files cannot be moved at the moment.
    private final class Faults: @unchecked Sendable {
        var unmovable: Set<String> = []
    }
}

// MARK: - A directory without a manifest

extension FootageProtectionTests {
    /// What is done to get rid of the directory of a clip while `isBlocked` keeps anything from leaving or entering its parent.
    private final class Attempts: @unchecked Sendable {
        var (made, isBlocked) = ([String](), true)
    }

    /// The manifest of a closed clip is gone when the writer says that its only segment was empty, and the directory cannot be
    /// removed. That is tried once, even if it would work right after that: the directory gets a manifest, and stays for now.
    @MainActor
    func testADirectoryWithoutAManifestIsNotRemovedTwiceAtOnce() async throws {
        for isRestoredAtOnce in [true, false] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let attempts = Attempts()
            let protection = FileProtectionManager(
                directory: directories.protected, exportDirectory: directories.exports,
                fileSystem: ClipFileSystem(move: { file, destination in
                    if file.lastPathComponent == "clip.json" { attempts.made.append("move") }
                    guard file.lastPathComponent != "clip.json" || !attempts.isBlocked else { throw POSIXError(.EACCES) }
                    try ClipFileSystem.live.move(file, destination)
                }, removeDirectory: { directory in
                    attempts.made.append("rmdir")
                    guard attempts.isBlocked else { return try ClipFileSystem.live.removeDirectory(directory) }
                    attempts.isBlocked = !isRestoredAtOnce
                    throw POSIXError(.EACCES)
                }),
                inspect: { _ in true }, saveToPhotos: { _, _, _ in }
            )
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
            let segment = Segment()
            loop.handle(.started(segment))
            loop.beginClip(.manual, location: nil, in: protection)
            loop.endClip(.manual)
            let clip = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: directories.protected.path).first)
            let directory = directories.protected.appendingPathComponent(clip)
            try FileManager.default.removeItem(at: directory.appendingPathComponent("clip.json"))
            loop.handle(.empty(segment))
            XCTAssertEqual(attempts.made, ["rmdir"], "one attempt, and nothing else that takes the same permission")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["clip.json"])
            XCTAssertEqual(protection.status, FootageStatus(), "it is on record that nothing is left of the clip")
            XCTAssertTrue(protection.isIdle)
        }
    }
}

// MARK: - Shared with the other tests

/// The app's directories, somewhere temporary.
struct FootageDirectories {
    let root: URL
    var segments: URL { root.appendingPathComponent("segments") }
    var protected: URL { root.appendingPathComponent("protected") }
    var exports: URL { root.appendingPathComponent("exports") }

    init() throws {
        root = try makeDirectory()
        try FileManager.default.createDirectory(at: segments, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

extension XCTestCase {
    @MainActor
    func finish(_ segment: Segment, in loop: LoopBufferManager, _ directories: FootageDirectories) throws {
        try Data([1]).write(to: directories.segments.appendingPathComponent(segment.filename))
        loop.handle(.finished(segment))
    }

    /// Finishes `count` segments (not playable) and returns their file names.
    @MainActor
    func addSegments(_ count: Int, to loop: LoopBufferManager, in directories: FootageDirectories) throws -> [String] {
        try (0..<count).map { _ in
            let segment = Segment()
            try Data([1]).write(to: directories.segments.appendingPathComponent(segment.filename))
            loop.handle(.finished(segment))
            return segment.filename
        }
    }

    func protectedClips(_ directories: FootageDirectories) throws -> [ProtectedClip] {
        try ProtectedClipStore(directory: directories.protected).list().clips
    }

    func protectedNames(_ directories: FootageDirectories) throws -> [String] {
        try protectedClips(directories).flatMap(\.files).map(\.lastPathComponent)
    }

    /// Saves to `save` instead of Photos, which would need a permission.
    @MainActor
    func makeProtection(
        _ directories: FootageDirectories,
        _ save: @escaping (URL) throws -> Void
    ) -> FileProtectionManager {
        FileProtectionManager(
            directory: directories.protected,
            exportDirectory: directories.exports,
            backoff: RetryBackoff(base: 0.02, cap: 0.1),
            saveToPhotos: { file, _, _ in try save(file) }
        )
    }

    @MainActor
    @discardableResult
    func protect(_ files: [URL], in protection: FileProtectionManager, isComplete: Bool = true) -> String? {
        let metadata = ClipMetadata(trigger: .manual, startDate: Date(), segmentCount: files.count, duration: 1)
        return protection.protect(files.map(ClipPart.file), metadata: metadata, location: nil, isOpen: !isComplete)
    }

    /// A clip with a damaged manifest, and the content that names the last file, which is not in the clip, under `key`.
    @MainActor
    func makeClip(of files: [URL], lastIs key: String, _ directories: FootageDirectories) throws -> (URL, Data) {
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

    func videoFiles(in directory: URL) -> [String] {
        let paths = FileManager.default.enumerator(atPath: directory.path)?.allObjects as? [String] ?? []
        return paths.filter { $0.hasSuffix(".mov") || $0.hasSuffix(".mp4") }.map { ($0 as NSString).lastPathComponent }
    }
}

/// Not a method of `XCTestCase`: Swift shows those to Objective-C where it can, and an `async` one that is shown cannot
/// take a closure that does not escape ("escaping local function captures non-escaping value").
@MainActor
func waitUntil(line: UInt = #line, _ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
    XCTAssertTrue(condition(), "timed out", line: line)
}

/// A new temporary directory, by its real path: `/var` is a symbolic link, and `FileManager` lists what is behind it
/// under `/private/var`. (`resolvingSymlinksInPath()` takes `/private` off again.)
func makeDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pu-review-iosdashcam-tests-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    guard let path = realpath(directory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path), isDirectory: true)
}
