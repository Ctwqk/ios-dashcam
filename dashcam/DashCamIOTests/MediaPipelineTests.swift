import AVFoundation
import DashCamCore
import XCTest

final class MediaPipelineTests: XCTestCase {
    // MARK: - Protect first

    @MainActor
    func testProtectingTakesTheFootageOutOfTheLoop() async throws {
        let directories = try Directories()
        defer { directories.remove() }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        let protection = makeProtection(directories) { _ in XCTFail("nothing was exported yet") }
        let before = [Segment(), Segment()]
        for segment in before {
            try Data([1]).write(to: directories.segments.appendingPathComponent(segment.filename))
            loop.addSegment(segment)
        }

        let clip = try XCTUnwrap(loop.protectSegments(trigger: .collision, location: nil, in: protection))

        XCTAssertTrue(loop.segments.isEmpty)
        XCTAssertEqual(protection.status.waitingClips, 1)
        // The segment with the impact joins the same clip; whatever the loop does later concerns neither.
        let impact = Segment()
        try Data([1]).write(to: directories.segments.appendingPathComponent(impact.filename))
        loop.addSegment(impact)
        let whole = try XCTUnwrap(
            loop.protectSegments(trigger: .collision, location: nil, addingTo: clip, in: protection)
        )
        loop.updateMaxSegments(1)
        loop.discardAllSegments()
        XCTAssertEqual(whole.id, clip.id)
        XCTAssertEqual(whole.files.map(\.lastPathComponent), (before + [impact]).map(\.filename))
        XCTAssertTrue(whole.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directories.segments.path), [])
    }

    @MainActor
    func testFootageOfAnEarlierSessionIsKeptUntilTheUserDecides() async throws {
        let directories = try Directories()
        defer { directories.remove() }
        let leftover = try await writeSegment(in: directories.segments).0.outputURL
        var saved = 0

        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        XCTAssertTrue(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertTrue(loop.segments.isEmpty)
        let protection = makeProtection(directories) { _ in saved += 1 }
        protection.recoverSegments(from: directories.segments)
        protection.exportPending()
        XCTAssertEqual(protection.status, FootageStatus(recoveredSegments: 1))

        // The user did not answer and the app was started again.
        let relaunched = makeProtection(directories) { _ in saved += 1 }
        relaunched.recoverSegments(from: directories.segments)
        XCTAssertEqual(relaunched.status, FootageStatus(recoveredSegments: 1))
        XCTAssertEqual(saved, 0)

        relaunched.saveRecovered()
        await waitUntil { relaunched.status == FootageStatus() }
        XCTAssertEqual(saved, 1)

        _ = try await writeSegment(in: directories.segments)
        relaunched.recoverSegments(from: directories.segments)
        XCTAssertEqual(relaunched.status.recoveredSegments, 1)
        relaunched.discardRecovered()
        XCTAssertEqual(relaunched.status, FootageStatus())
        XCTAssertEqual(saved, 1)
    }

    @MainActor
    func testFailedSaveKeepsTheFootageAndStaysVisibleUntilARetrySucceeds() async throws {
        let directories = try Directories()
        defer { directories.remove() }
        let first = try await writeSegment(in: directories.segments).0.outputURL
        let second = try await writeSegment(in: directories.segments).0.outputURL
        let deny: (URL) throws -> Void = { _ in throw FileProtectionManager.SaveError.photosAccessDenied }

        let protection = makeProtection(directories, deny)
        protect([first, second], in: protection)
        var attempts = 0
        protection.onExportFinished = { _, saved in
            attempts += 1
            XCTAssertEqual(saved, 0)
        }
        protection.exportPending()
        await waitUntil { attempts == 1 }
        XCTAssertEqual(protection.status.waitingClips, 1)
        XCTAssertNotNil(protection.status.waitingReason)
        XCTAssertFalse(protection.status.isExporting)
        XCTAssertEqual(videoFiles(in: directories.protected).count, 2)
        protection.retryExports()
        await waitUntil { attempts == 2 }
        XCTAssertEqual(videoFiles(in: directories.protected).count, 2)

        // The next launch goes on with it.
        var saved: [URL] = []
        let relaunched = makeProtection(directories) { file in
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            saved.append(file)
        }
        XCTAssertEqual(relaunched.status.waitingClips, 1)
        relaunched.exportPending()
        await waitUntil { relaunched.status == FootageStatus() }
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(relaunched.savedCount, 1)
        XCTAssertEqual(videoFiles(in: directories.protected), [])
        XCTAssertEqual(videoFiles(in: directories.exports), [], "the merged copy is temporary")
    }

    @MainActor
    func testFailedSaveIsRetriedWithoutTheUser() async throws {
        let directories = try Directories()
        defer { directories.remove() }
        let segment = try await writeSegment(in: directories.segments).0.outputURL
        var attempts = 0
        let protection = makeProtection(directories) { _ in
            attempts += 1
            if attempts < 3 { throw FileProtectionManager.SaveError.photosSaveFailed }
        }
        protect([segment], in: protection)
        protection.exportPending()
        await waitUntil { protection.status == FootageStatus() }
        XCTAssertEqual(attempts, 3)
    }

    @MainActor
    func testDamagedSegmentStaysOnDiskAndDoesNotBlockTheOthers() async throws {
        let directories = try Directories()
        defer { directories.remove() }
        let good = try await writeSegment(in: directories.segments).0.outputURL
        let damaged = directories.segments.appendingPathComponent(Segment().filename)
        try Data("not a video".utf8).write(to: damaged)
        var saved = 0
        let protection = makeProtection(directories) { _ in saved += 1 }
        protect([good, damaged], in: protection)
        protection.exportPending()
        await waitUntil { protection.status == FootageStatus(unreadableSegments: 1) }
        XCTAssertEqual(saved, 1)
        XCTAssertEqual(videoFiles(in: directories.protected), [damaged.lastPathComponent])
        protection.retryExports()
        XCTAssertFalse(protection.status.isExporting)
        protection.discardUnreadable()
        XCTAssertEqual(videoFiles(in: directories.protected), [])
    }

    @MainActor
    func testClipIsNotSavedBeforeTheImpactSegmentIsInIt() async throws {
        let directories = try Directories()
        defer { directories.remove() }
        let segment = try await writeSegment(in: directories.segments).0.outputURL
        var saved = 0
        let protection = makeProtection(directories) { _ in saved += 1 }
        let clip = try XCTUnwrap(protect([segment], in: protection))
        protection.hold(clip)
        protection.retryExports()
        XCTAssertFalse(protection.status.isExporting)
        protection.release(clip)
        protection.exportPending()
        await waitUntil { protection.status == FootageStatus() }
        XCTAssertEqual(saved, 1)
    }

    // MARK: - Writing and merging

    func testSegmentCutOffByACrashIsPlayable() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Never finished: what is on disk is what a crash or a flat battery leaves behind.
        let writer = try await writeSegment(in: directory, frames: 90, finish: false).0
        XCTAssertEqual(writer.outputURL.pathExtension, "mov")
        var duration = 0.0
        for _ in 0..<100 where duration < 1 {
            try await Task.sleep(nanoseconds: 50_000_000)
            let copy = directory.appendingPathComponent("copy-\(UUID().uuidString).mov")
            try FileManager.default.copyItem(at: writer.outputURL, to: copy)
            duration = (try? await AVURLAsset(url: copy).load(.duration))?.seconds ?? 0
            try FileManager.default.removeItem(at: copy)
        }
        XCTAssertGreaterThanOrEqual(duration, 1)
        writer.cancel()
    }

    func testWriterProducesPlayableVideoAndRejectsAppendAfterFinish() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (writer, sample) = try await writeSegment(in: directory)
        let asset = AVURLAsset(url: writer.outputURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let duration = try await asset.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0)
        XCTAssertFalse(writer.appendVideoBuffer(sample))
        XCTAssertFalse(writer.hasFailed)
    }

    func testMergeIncludesBothSilentSegments() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await writeSegment(in: directory).0
        let second = try await writeSegment(in: directory).0
        let exports = directory.appendingPathComponent("exports")
        let manager = FileProtectionManager(
            directory: directory.appendingPathComponent("protected"), exportDirectory: exports
        )
        let merged = try await manager.mergeFiles([first.outputURL, second.outputURL], outputName: "merged.mp4")
        let firstDuration = try await AVURLAsset(url: first.outputURL).load(.duration)
        let secondDuration = try await AVURLAsset(url: second.outputURL).load(.duration)
        let mergedDuration = try await AVURLAsset(url: merged).load(.duration)
        XCTAssertEqual(mergedDuration.seconds, firstDuration.seconds + secondDuration.seconds, accuracy: 0.05)
    }

    func testUnreadableSegmentFailsTheWholeMergeAndKeepsSources() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try await writeSegment(in: directory).0
        let corrupt = directory.appendingPathComponent("corrupt.mp4")
        try Data("not a video".utf8).write(to: corrupt)
        let exports = directory.appendingPathComponent("exports")
        let manager = FileProtectionManager(
            directory: directory.appendingPathComponent("protected"), exportDirectory: exports
        )
        do {
            _ = try await manager.mergeFiles([writer.outputURL, corrupt], outputName: "partial.mp4")
            XCTFail("a partial clip must never be reported as a successful save")
        } catch {
            XCTAssertTrue(FileManager.default.fileExists(atPath: writer.outputURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: corrupt.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: exports.appendingPathComponent("partial.mp4").path))
        }
    }

    // MARK: - Helpers

    private struct Directories {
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

    /// Saves to `save` instead of Photos, which would need a permission.
    @MainActor
    private func makeProtection(
        _ directories: Directories,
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
    private func protect(_ files: [URL], in protection: FileProtectionManager) -> ProtectedClip? {
        let metadata = ClipMetadata(trigger: .manual, startDate: Date(), segmentCount: files.count, duration: 1)
        return protection.protect(files, metadata: metadata, location: nil).clip
    }

    private func videoFiles(in directory: URL) -> [String] {
        let paths = FileManager.default.enumerator(atPath: directory.path)?.allObjects as? [String] ?? []
        return paths.filter { $0.hasSuffix(".mov") || $0.hasSuffix(".mp4") }.map { ($0 as NSString).lastPathComponent }
    }

    @MainActor
    private func waitUntil(line: UInt = #line, _ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "timed out", line: line)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pu-review-iosdashcam-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeSegment(
        in directory: URL,
        frames: Int = 6,
        finish: Bool = true
    ) async throws -> (SegmentWriter, CMSampleBuffer) {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(
            kCFAllocatorDefault, 1280, 720, kCVPixelFormatType_32BGRA, nil, &pixelBuffer
        ), kCVReturnSuccess)
        let pixels = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        if let address = CVPixelBufferGetBaseAddress(pixels) {
            memset(address, 0, CVPixelBufferGetBytesPerRow(pixels) * CVPixelBufferGetHeight(pixels))
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescriptionOut: &format
        ), noErr)
        let description = try XCTUnwrap(format)
        let segment = Segment()
        let writer = try SegmentWriter(
            outputURL: directory.appendingPathComponent(segment.filename), segment: segment,
            config: DashcamConfig(codec: .h264), videoFormatDescription: description, audioFormatDescription: nil
        )
        var lastSample: CMSampleBuffer?
        for index in 0..<frames {
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 30),
                presentationTimeStamp: CMTime(value: Int64(index), timescale: 30), decodeTimeStamp: .invalid
            )
            var sample: CMSampleBuffer?
            XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescription: description,
                sampleTiming: &timing, sampleBufferOut: &sample
            ), noErr)
            let buffer = try XCTUnwrap(sample)
            var appended = writer.appendVideoBuffer(buffer)
            for _ in 0..<100 where !appended && !writer.hasFailed {
                try await Task.sleep(nanoseconds: 10_000_000)
                appended = writer.appendVideoBuffer(buffer)
            }
            XCTAssertTrue(appended)
            lastSample = buffer
        }
        if finish {
            let _: Segment = try await withCheckedThrowingContinuation { continuation in
                writer.finish { continuation.resume(with: $0) }
            }
        }
        return (writer, try XCTUnwrap(lastSample))
    }
}
