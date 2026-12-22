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
        XCTAssertFalse(protection.isIncomplete(clip))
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
        loop.addSegment(impact)
        let clip = try XCTUnwrap(loop.endClip(.collision))

        XCTAssertTrue(protection.isIncomplete(clip))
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

    /// Finishes `count` segments (not playable) and returns their file names.
    @MainActor
    private func addSegments(_ count: Int, to loop: LoopBufferManager, in directories: FootageDirectories) throws -> [String] {
        try (0..<count).map { _ in
            let segment = Segment()
            try Data([1]).write(to: directories.segments.appendingPathComponent(segment.filename))
            loop.addSegment(segment)
            return segment.filename
        }
    }

    private func protectedClips(_ directories: FootageDirectories) throws -> [ProtectedClip] {
        try ProtectedClipStore(directory: directories.protected).list().clips
    }

    private func protectedNames(_ directories: FootageDirectories) throws -> [String] {
        try protectedClips(directories).flatMap(\.files).map(\.lastPathComponent)
    }
}

// MARK: - Shared with MediaPipelineTests

/// The app's directories, somewhere temporary.
struct FootageDirectories {
    let root: URL
    var segments: URL { root.appendingPathComponent("segments") }
    var protected: URL { root.appendingPathComponent("protected") }
    var exports: URL { root.appendingPathComponent("exports") }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pu-review-iosdashcam-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: segments, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

extension XCTestCase {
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
        let clip = protection.protect(files, metadata: metadata, location: nil)
        if isComplete, let clip { protection.release(clip) }
        return clip
    }

    func videoFiles(in directory: URL) -> [String] {
        let paths = FileManager.default.enumerator(atPath: directory.path)?.allObjects as? [String] ?? []
        return paths.filter { $0.hasSuffix(".mov") || $0.hasSuffix(".mp4") }.map { ($0 as NSString).lastPathComponent }
    }

    @MainActor
    func waitUntil(line: UInt = #line, _ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "timed out", line: line)
    }

    func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pu-review-iosdashcam-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
