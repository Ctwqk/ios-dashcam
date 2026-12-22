import AVFoundation
import DashCamCore
import XCTest

final class MediaPipelineTests: XCTestCase {
    // MARK: - Saving

    @MainActor
    func testFootageOfAnEarlierSessionIsKeptUntilTheUserDecides() async throws {
        let directories = try FootageDirectories()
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
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let first = try await writeSegment(in: directories.segments).0.outputURL
        let second = try await writeSegment(in: directories.segments).0.outputURL
        let deny: (URL) throws -> Void = { _ in throw FileProtectionManager.SaveError.photosAccessDenied }

        let protection = makeProtection(directories, deny)
        protect([first, second], in: protection)
        var attempts = 0
        protection.onExportFinished = { report in
            attempts += 1
            XCTAssertEqual(report.savedSegments, 0)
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
        let directories = try FootageDirectories()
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
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let good = try await writeSegment(in: directories.segments).0.outputURL
        let damaged = directories.segments.appendingPathComponent(Segment().filename)
        try Data("not a video".utf8).write(to: damaged)
        var saved = 0
        let protection = makeProtection(directories) { _ in saved += 1 }
        var messages: [String?] = []
        protection.onExportFinished = { messages.append($0.message) }
        protect([good, damaged], in: protection)
        protection.exportPending()
        await waitUntil { protection.status == FootageStatus(unreadableSegments: 1) }
        XCTAssertEqual(saved, 1)
        XCTAssertEqual(messages, [ExportReport(trigger: .manual, savedSegments: 1, isPartial: true).message])
        XCTAssertEqual(videoFiles(in: directories.protected), [damaged.lastPathComponent])
        protection.retryExports()
        XCTAssertFalse(protection.status.isExporting)
        protection.discardUnreadable()
        XCTAssertEqual(videoFiles(in: directories.protected), [])
    }

    @MainActor
    func testClipIsNotSavedBeforeTheImpactSegmentIsInIt() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let segment = try await writeSegment(in: directories.segments).0.outputURL
        var saved = 0
        let protection = makeProtection(directories) { _ in saved += 1 }
        let clip = try XCTUnwrap(protect([segment], in: protection, isComplete: false))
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
        let (writer, last) = try await writeSegment(in: directory)
        let sample = try XCTUnwrap(last)
        let asset = AVURLAsset(url: writer.outputURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let duration = try await asset.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0)
        XCTAssertFalse(writer.appendVideoBuffer(sample))
        XCTAssertFalse(writer.hasFailed)
    }

    /// Whether something is missing depends on what the writer says, and not on whether the file can be found.
    @MainActor
    func testOnlyAWriterThatNeverGotAFrameLeavesNothing() async throws {
        // One that is finished already gives the same answer again.
        for (frames, isFinished) in [(0, false), (0, true), (6, true)] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            let protection = makeProtection(directories) { _ in }
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
            _ = try addSegments(1, to: loop, in: directories)
            let writer = try await writeSegment(in: directories.segments, frames: frames, finish: isFinished).0
            loop.handle(.started(writer.segment))
            loop.beginClip(.collision, location: nil, in: protection)
            try? FileManager.default.removeItem(at: writer.outputURL)
            loop.handle(SegmentEvent(await finish(writer), of: writer.segment))
            let clip = try XCTUnwrap(loop.endClip(.collision))
            XCTAssertEqual(protection.condition(of: clip), frames == 0 ? .complete : .incomplete, "\(frames) frames")
            XCTAssertEqual(try protectedClips(directories).first?.missingFiles, frames == 0 ? [] : [writer.segment.filename])
        }
    }

    /// The same for a clip that consists of nothing else.
    @MainActor
    func testAClipWhoseOnlySegmentWasRecordedButIsGoneIsKept() async throws {
        for (frames, isFinished) in [(0, false), (0, true), (6, true)] {
            let directories = try FootageDirectories()
            defer { directories.remove() }
            var protection = makeProtection(directories) { _ in XCTFail("there is nothing to save") }
            let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
            let writer = try await writeSegment(in: directories.segments, frames: frames, finish: isFinished).0
            loop.handle(.started(writer.segment))
            loop.beginClip(.collision, location: nil, in: protection)
            try? FileManager.default.removeItem(at: writer.outputURL)
            loop.handle(SegmentEvent(await finish(writer), of: writer.segment))
            let clip = loop.endClip(.collision)
            XCTAssertEqual(clip == nil, frames == 0, "\(frames) frames")
            for _ in 1...2 {
                let isLost = frames > 0
                XCTAssertEqual(protection.status, FootageStatus(incompleteClips: isLost ? 1 : 0, emptyClips: isLost ? 1 : 0))
                XCTAssertEqual(try protectedClips(directories).map(\.missingFiles), isLost ? [[writer.segment.filename]] : [])
                protection = makeProtection(directories) { _ in XCTFail("there is nothing to save") }
                protection.recoverSegments(from: directories.segments)
            }
            protection.discardIncomplete()
            XCTAssertEqual(try protectedClips(directories), [])
        }
    }

    @MainActor
    func testASegmentInADirectoryThatCannotBeReadIsNotEmpty() async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        var saved = 0
        let protection = makeProtection(directories) { _ in saved += 1 }
        let loop = LoopBufferManager(config: DashcamConfig(), directory: directories.segments)
        let writer = try await writeSegment(in: directories.segments).0
        loop.handle(.started(writer.segment))
        loop.beginClip(.collision, location: nil, in: protection)
        let path = directories.segments.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        loop.handle(SegmentEvent(await finish(writer), of: writer.segment))
        let clip = try XCTUnwrap(loop.endClip(.collision))
        XCTAssertEqual(protection.condition(of: clip), .retrying)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        protection.retryExports()
        await waitUntil { protection.status == FootageStatus() }
        XCTAssertEqual(saved, 1)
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

    private func finish(_ writer: SegmentWriter) async -> Result<SegmentWriter.Outcome, Error> {
        await withCheckedContinuation { continuation in
            writer.finish { continuation.resume(returning: $0) }
        }
    }

    private func writeSegment(
        in directory: URL,
        frames: Int = 6,
        finish: Bool = true
    ) async throws -> (SegmentWriter, CMSampleBuffer?) {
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
            _ = try await self.finish(writer).get()
        }
        return (writer, lastSample)
    }
}

// MARK: - Deleting what cannot be played

/// Nothing else is going on when a manifest is back, right before the user deletes the damaged segment of its clip. It names
/// one that is still in the loop's directory. Nobody taps Retry. The files here are not real videos.
extension MediaPipelineTests {
    @MainActor
    func testAPendingSegmentIsSavedAtOnceWhenTheDamagedOneIsDeleted() async throws {
        try await deleteTheDamagedSegment(whenTheOtherIs: "pending", isMovable: true)
    }

    @MainActor
    func testAPendingSegmentThatCannotBeMovedIsTriedAgainWhenTheDamagedOneIsDeleted() async throws {
        try await deleteTheDamagedSegment(whenTheOtherIs: "pending", isMovable: false)
    }

    @MainActor
    func testTheUserIsAskedAboutAnUnfinishedSegmentWhenTheDamagedOneIsDeleted() async throws {
        try await deleteTheDamagedSegment(whenTheOtherIs: "awaited", isMovable: true)
    }

    @MainActor
    func testAnUnfinishedSegmentThatCannotBeMovedIsTriedAgainWhenTheDamagedOneIsDeleted() async throws {
        try await deleteTheDamagedSegment(whenTheOtherIs: "awaited", isMovable: false)
    }

    private final class Faults: @unchecked Sendable {
        var isMovingBlocked = false
        var isDiskFull = false
        var undeletable: Set<String> = []
        var willList: (String) -> Void = { _ in }
    }

    @MainActor
    private func deleteTheDamagedSegment(whenTheOtherIs key: String, isMovable: Bool) async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        let files = [Segment(), Segment()].map { directories.segments.appendingPathComponent($0.filename) }
        for file in files { try Data([1]).write(to: file) }
        let names = files.map(\.lastPathComponent)
        let (manifest, content) = try makeClip(of: files, lastIs: key, directories)
        let faults = Faults()
        var saved: [String] = []
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports,
            backoff: RetryBackoff(base: 0.05, cap: 0.05), fileSystem: makeFileSystem(faults),
            inspect: { $0.lastPathComponent != names[0] },
            saveToPhotos: { file, _, _ in saved.append(file.lastPathComponent) }
        )
        protection.recoverSegments(from: directories.segments)
        protection.saveIncomplete()
        await waitUntil { protection.status == FootageStatus(unreadableSegments: 1) }
        XCTAssertTrue(protection.isIdle)

        faults.isMovingBlocked = !isMovable
        try content.write(to: manifest)
        protection.discardUnreadable()
        XCTAssertEqual(protection.status.isExporting, key == "pending" && isMovable)
        XCTAssertEqual(protection.isIdle, key == "awaited" && isMovable)
        if !isMovable {
            XCTAssertEqual(protection.status.waitingClips, 1)
            XCTAssertNotNil(protection.status.waitingReason)
            faults.isMovingBlocked = false
        }
        if key == "awaited" {
            await waitUntil { protection.status == FootageStatus(incompleteClips: 1) && protection.isIdle }
            XCTAssertEqual(saved, [], "it may not be complete")
            protection.saveIncomplete()
        }
        await waitUntil { protection.status == FootageStatus(unreadableSegments: 1) }
        XCTAssertEqual(saved, [names[1]])
        XCTAssertEqual(try protectedNames(directories), [names[0]])
        protection.discardUnreadable()
        XCTAssertEqual(protection.status, FootageStatus())
        XCTAssertEqual(videoFiles(in: directories.root), [])
    }
}

// MARK: - A saved clip that cannot be cleared away

/// What there was of a clip is in Photos, but its damaged manifest is still there. The original one names another segment.
extension MediaPipelineTests {
    /// Another segment is deleted, but its file cannot be.
    @MainActor
    func testNothingIsLetGoWhileTheDirectoryOfASavedClipCannotBeLookedAt() async throws {
        try await saveAPart(leaving: 1) { directories, _, faults in
            let path = directories.protected.path
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
            var listings = 0
            faults.willList = {
                listings += $0 == "protected" ? 1 : 0
                // It is back right after the attempt to delete what was saved.
                if listings == 2 { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
            }
        }
    }

    @MainActor
    func testNothingIsLetGoWhileADamagedManifestCannotBeReplacedOrDeleted() async throws {
        try await saveAPart(leaving: 0) { _, manifest, faults in
            (faults.isDiskFull, faults.undeletable) = (true, [manifest.lastPathComponent])
        }
    }

    @MainActor
    private func saveAPart(leaving stuck: Int, _ fail: @escaping (FootageDirectories, URL, Faults) throws -> Void) async throws {
        let directories = try FootageDirectories()
        defer { directories.remove() }
        // To be saved, deleted (one or two of them), still in the loop's directory.
        let files = (0..<(3 + stuck)).map { _ in directories.segments.appendingPathComponent(Segment().filename) }
        for file in files { try Data([1]).write(to: file) }
        let names = files.map(\.lastPathComponent)
        let (manifest, content) = try makeClip(of: files, lastIs: "pending", directories)
        let list = directories.root.appendingPathComponent("deleted-segments.json")
        let deleted = try JSONEncoder().encode(names[1...(1 + stuck)].sorted())
        try deleted.write(to: list)
        let faults = Faults()
        var saved: [String] = []
        faults.undeletable = Set(names[1..<(1 + stuck)])
        let protection = FileProtectionManager(
            directory: directories.protected, exportDirectory: directories.exports,
            backoff: RetryBackoff(base: 3600, cap: 3600), fileSystem: makeFileSystem(faults), inspect: { _ in true },
            saveToPhotos: { file, _, _ in
                saved.append(file.lastPathComponent)
                if saved.count == 1 { try fail(directories, manifest, faults) }
            }
        )
        protection.recoverSegments(from: directories.segments)
        protection.saveIncomplete()
        await waitUntil { protection.savedCount == 1 && !protection.status.isExporting }
        XCTAssertEqual(try Data(contentsOf: manifest), Data("{".utf8), "still damaged")
        XCTAssertFalse(protection.isIdle, "it is tried again")
        XCTAssertEqual(protection.status.recoveredSegments, 0)
        protection.discardRecovered()
        XCTAssertEqual(videoFiles(in: directories.segments), names.suffix(1), "it may belong to the clip")
        XCTAssertEqual(try Data(contentsOf: list), deleted)
        (faults.isDiskFull, faults.undeletable) = (false, [])
        try content.write(to: manifest)
        protection.retryExports()
        XCTAssertEqual(protection.status, FootageStatus(incompleteClips: 1), "it lacks what is deleted")
        XCTAssertEqual(try protectedNames(directories), names.suffix(1))
        protection.saveIncomplete()
        await waitUntil { protection.status == FootageStatus() }
        XCTAssertEqual(saved, names.prefix(1) + names.suffix(1))
    }

    private func makeFileSystem(_ faults: Faults) -> ClipFileSystem {
        ClipFileSystem(
            contents: { directory in
                faults.willList(directory.lastPathComponent)
                return try ClipFileSystem.live.contents(directory)
            },
            move: { file, destination in
                if faults.isMovingBlocked { throw CocoaError(.fileWriteUnknown) }
                try ClipFileSystem.live.move(file, destination)
            },
            write: { data, file in
                if faults.isDiskFull { throw CocoaError(.fileWriteOutOfSpace) }
                try ClipFileSystem.live.write(data, file)
            },
            remove: { file in
                if faults.undeletable.contains(file.lastPathComponent) { throw CocoaError(.fileWriteUnknown) }
                try ClipFileSystem.live.remove(file)
            }
        )
    }
}
