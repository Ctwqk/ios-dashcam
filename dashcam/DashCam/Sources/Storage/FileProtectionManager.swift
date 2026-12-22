import Foundation
import Photos
import AVFoundation
import CoreLocation
import Combine
import DashCamCore

/// Footage outside the loop that still needs the app or the user to do something. Empty when all is in Photos.
struct FootageStatus: Equatable {
    /// Collision and manual clips not in Photos yet, including failed ones.
    var waitingClips = 0
    var isExporting = false
    /// Why the last attempt failed, while a failed clip is waiting.
    var waitingReason: String?
    /// Collision and manual clips of which segments are missing, or may be; the user decides whether to save the rest.
    var incompleteClips = 0
    /// Segments left behind by an earlier session; the user decides whether to save them.
    var recoveredSegments = 0
    /// Segments that cannot be played.
    var unreadableSegments = 0
    /// Whether there may be more, but it cannot be read at the moment.
    var isInaccessible = false
}

/// What an attempt to save a clip led to.
struct ExportReport {
    let trigger: ClipMetadata.Trigger
    /// 0 if it failed. The reason is then part of `FootageStatus`, which does not disappear by itself.
    let savedSegments: Int
    /// Whether what is in Photos is less than what was, or should have been, recorded.
    let isPartial: Bool

    /// What to tell the user. Never says just "saved" if that is not all.
    var message: String? {
        guard savedSegments > 0 else { return nil }
        let format: String
        if isPartial {
            format = NSLocalizedString("status.savedPartly %lld", comment: "")
        } else if trigger == .collision {
            format = NSLocalizedString("status.collisionSavedCount %lld", comment: "")
        } else {
            format = NSLocalizedString("status.savedCount %lld", comment: "")
        }
        return String(format: format, savedSegments)
    }
}

/// Keeps protected footage safe and gets it into the Photos library.
///
/// Protecting comes first and only renames files (`ProtectedClipStore`). Saving comes later: the clip is merged into a
/// temporary file, handed to Photos, and only then are its segments deleted. Whatever fails, the clip
/// stays on disk and is tried again: after a growing delay, when the app comes to the foreground, on request, and at
/// the next launch. A crash between saving and deleting can produce a duplicate in Photos, never a loss.
///
/// Call everything except `mergeFiles` on the main thread.
final class FileProtectionManager: ObservableObject {
    static var protectedDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("dashcam/protected")
    }

    /// Puts a video file into Photos.
    typealias PhotoSaver = (_ file: URL, _ creationDate: Date, _ location: CLLocation?) async throws -> Void

    /// Tells whether a video file can be played. Throws if that cannot be told at the moment.
    typealias Inspector = (_ file: URL) async throws -> Bool

    enum SaveError: Error {
        case mergeFailed
        case photosAccessDenied
        case photosSaveFailed
        case readFailed
        case unreadable

        var message: String {
            switch self {
            case .mergeFailed: return NSLocalizedString("error.mergeFailed", comment: "")
            case .photosAccessDenied: return NSLocalizedString("error.photosAccessDenied", comment: "")
            case .photosSaveFailed: return NSLocalizedString("error.photosSaveFailed", comment: "")
            case .readFailed: return NSLocalizedString("error.readFailed", comment: "")
            case .unreadable: return NSLocalizedString("error.unreadable", comment: "")
            }
        }

        var failure: ExportQueue.Failure {
            switch self {
            case .mergeFailed, .photosSaveFailed, .readFailed: return .retryable
            case .photosAccessDenied: return .needsUser
            case .unreadable: return .unreadable
            }
        }
    }

    private struct SavedFiles {
        var files: [URL]
        var unreadableCount: Int
    }

    @Published private(set) var status = FootageStatus()
    /// Clips saved to Photos since launch.
    @Published private(set) var savedCount = 0

    /// Called on the main thread after each attempt.
    var onExportFinished: ((ExportReport) -> Void)?

    private let fileManager = FileManager.default
    private let exportDirectory: URL
    private let inspect: Inspector
    private let saveToPhotos: PhotoSaver
    private var footage: ProtectedFootage
    private var isExporting = false
    private var retryGeneration = 0

    init(
        directory: URL = FileProtectionManager.protectedDirectory,
        exportDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("dashcam-export"),
        backoff: RetryBackoff = RetryBackoff(base: 30, cap: 1800),
        fileSystem: ClipFileSystem = .live,
        inspect: @escaping Inspector = FileProtectionManager.isPlayable,
        saveToPhotos: @escaping PhotoSaver = FileProtectionManager.saveFileToPhotos
    ) {
        self.exportDirectory = exportDirectory
        self.inspect = inspect
        self.saveToPhotos = saveToPhotos
        self.footage = ProtectedFootage(
            store: ProtectedClipStore(directory: directory, fileSystem: fileSystem),
            backoff: backoff,
            incompleteMessage: NSLocalizedString("error.segmentsNotProtected", comment: "")
        )

        // Only merged copies are ever written there; their segments are still in the store.
        try? fileManager.removeItem(at: exportDirectory)
        publish()
    }

    // MARK: - Protect

    /// Takes over the segments an earlier session left in the loop's directory. Call before recording starts.
    func recoverSegments(from directory: URL) {
        do {
            let count = try footage.recoverSegments(from: directory, now: Date())
            if count > 0 { Log.storage.notice("recovered \(count) segment(s) from an earlier session") }
        } catch {
            Log.storage.error("could not look for footage of an earlier session: \(error.localizedDescription)")
        }
        publish()
    }

    /// Makes a new clip of segments and returns its id. An open one is not saved until `release`.
    /// Files that cannot be moved to protected storage now are tried again before it is saved.
    func protect(_ parts: [ClipPart], metadata: ClipMetadata, location: CLLocation?, isOpen: Bool) -> String? {
        let id = footage.protect(
            parts, metadata: metadata, location: location.map(ClipLocation.init), isOpen: isOpen, now: Date()
        )
        if let id { logProblems(of: id) }
        publish()
        return id
    }

    /// Adds segments to a clip, or tells what became of those it is waiting for, also after `release`.
    /// Returns `false` if there is no such clip any more.
    func add(_ parts: [ClipPart], to id: String) -> Bool {
        let exists = footage.add(parts, to: id, now: Date())
        logProblems(of: id)
        publish()
        return exists
    }

    /// Lets a clip be saved: no more footage is being added to it, except what it is waiting for.
    func release(_ id: String) {
        footage.release(id, now: Date())
        logProblems(of: id)
        publish()
    }

    /// Whether anything is missing from the clip. `nil` if there is no such clip (any more).
    func condition(of id: String) -> ProtectedFootage.Condition? {
        footage.condition(of: id)
    }

    private func logProblems(of id: String) {
        switch footage.condition(of: id) {
        case .retrying: Log.storage.error("some segments could not be moved to protected storage")
        case .incomplete: Log.storage.error("a clip lacks segments")
        case .complete, nil: break
        }
    }

    // MARK: - Save

    /// Saves everything that is due. Does nothing if a save is running; it goes on with the rest by itself.
    func exportPending() {
        guard !isExporting else { return }
        guard let clip = footage.next(now: Date()) else {
            publish()
            scheduleRetry()
            return
        }
        isExporting = true
        publish()
        Task { @MainActor [self] in
            let result = await export(clip)
            finish(clip, with: result)
        }
    }

    /// Tries failed clips again without waiting for their delay.
    func retryExports() {
        footage.retryNow(now: Date())
        exportPending()
    }

    func saveRecovered() {
        footage.approveRecovered()
        publish()
        exportPending()
    }

    /// Saves what there is of the clips that lack segments.
    func saveIncomplete() {
        footage.approveIncomplete()
        publish()
        exportPending()
    }

    // MARK: - Discard (only on the user's request)

    func discardRecovered() {
        discard { try $0.discardRecovered() }
    }

    func discardIncomplete() {
        discard { try $0.discardIncomplete() }
    }

    func discardFailed() {
        discard { try $0.discardFailed() }
    }

    func discardUnreadable() {
        discard { try $0.discardUnreadable() }
    }

    // MARK: - Private: Export

    private func finish(_ clip: ProtectedClip, with result: Result<SavedFiles, SaveError>) {
        isExporting = false
        var savedSegments = 0
        var isPartial = !clip.isComplete
        switch result {
        case .success(let saved):
            savedSegments = saved.files.count
            savedCount += 1
            isPartial = isPartial || saved.unreadableCount > 0
            let message = saved.unreadableCount > 0 ? SaveError.unreadable.message : nil
            do {
                try footage.saved(saved.files, of: clip, unreadable: message, now: Date())
            } catch {
                Log.storage.error("could not delete a saved clip: \(error.localizedDescription)")
            }
        case .failure(let error):
            footage.failed(clip, error.failure, message: error.message, now: Date())
        }
        publish()
        onExportFinished?(ExportReport(trigger: clip.trigger, savedSegments: savedSegments, isPartial: isPartial))
        exportPending()
    }

    private func scheduleRetry() {
        retryGeneration += 1
        guard let date = footage.nextRetry else { return }
        let generation = retryGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, date.timeIntervalSinceNow)) { [weak self] in
            guard let self, self.retryGeneration == generation else { return }
            self.exportPending()
        }
    }

    /// Merges (if needed) and saves the playable segments of a clip. One damaged file, such as a segment cut off
    /// within its first second, must not keep the others out of Photos; it is reported and stays on disk.
    private func export(_ clip: ProtectedClip) async -> Result<SavedFiles, SaveError> {
        var playable: [URL] = []
        do {
            for file in clip.files where try await inspect(file) {
                playable.append(file)
            }
        } catch {
            // Not a damaged file: the clip is tried again as a whole.
            Log.storage.error("could not read a segment: \(error.localizedDescription)")
            return .failure(.readFailed)
        }
        guard !playable.isEmpty else { return .failure(.unreadable) }

        var temporaryFile: URL?
        defer {
            if let temporaryFile { try? fileManager.removeItem(at: temporaryFile) }
        }
        do {
            let fileToSave: URL
            if playable.count == 1 {
                fileToSave = playable[0]
            } else {
                let merged = try await mergeFiles(playable, outputName: "\(clip.id).\(SegmentNaming.clipExtension)")
                temporaryFile = merged
                fileToSave = merged
            }
            try await saveToPhotos(fileToSave, clip.startDate, clip.location.map(CLLocation.init))
            return .success(SavedFiles(files: playable, unreadableCount: clip.files.count - playable.count))
        } catch let error as SaveError {
            return .failure(error)
        } catch {
            Log.storage.error("export failed: \(error.localizedDescription)")
            return .failure(.mergeFailed)
        }
    }

    /// Only errors that are about the content of the file mean that it is damaged. Any other one, such as a reset of the
    /// media services, says nothing about it.
    static func isPlayable(_ file: URL) async throws -> Bool {
        // What a segment cut off before its first write leaves behind.
        if try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == 0 { return false }
        do {
            let asset = AVURLAsset(url: file)
            guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { return false }
            return try await asset.load(.duration).seconds > 0
        } catch let error where isDamage(error) {
            return false
        }
    }

    static func isDamage(_ error: Error) -> Bool {
        switch (error as? AVError)?.code {
        case .fileFormatNotRecognized, .fileFailedToParse, .invalidSourceMedia, .decodeFailed: return true
        default: return false
        }
    }

    // MARK: - Private: State

    private func discard(_ discard: (inout ProtectedFootage) throws -> Void) {
        do {
            try discard(&footage)
        } catch {
            Log.storage.error("could not discard a clip: \(error.localizedDescription)")
        }
        publish()
    }

    private func publish() {
        status = FootageStatus(
            waitingClips: footage.waitingClips,
            isExporting: isExporting,
            waitingReason: footage.waitingReason,
            incompleteClips: footage.incompleteClips,
            recoveredSegments: footage.recoveredSegments,
            unreadableSegments: footage.unreadableSegments,
            isInaccessible: footage.isInaccessible
        )
    }

    // MARK: - Private: Merge

    func mergeFiles(_ urls: [URL], outputName: String) async throws -> URL {
        let composition = AVMutableComposition()

        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw SaveError.mergeFailed
        }

        let audioTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        )

        var insertTime = CMTime.zero
        var insertedAny = false

        for url in urls {
            let asset = AVURLAsset(url: url)

            // Never report a partial clip as a successful save: the caller would then
            // delete all of its segments, including footage omitted from the export.
            guard let assetVideoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                throw SaveError.mergeFailed
            }
            let duration = try await asset.load(.duration)

            try videoTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration),
                of: assetVideoTrack,
                at: insertTime
            )

            // Audio is optional: some segments might not have it.
            if let audioTrack,
               let assetAudioTrack = try await asset.loadTracks(withMediaType: .audio).first {
                try audioTrack.insertTimeRange(
                    CMTimeRange(start: .zero, duration: duration),
                    of: assetAudioTrack,
                    at: insertTime
                )
            }

            // Apply the video transform from the first segment
            if !insertedAny {
                videoTrack.preferredTransform = try await assetVideoTrack.load(.preferredTransform)
            }

            insertedAny = true
            insertTime = CMTimeAdd(insertTime, duration)
        }

        guard insertedAny else { throw SaveError.mergeFailed }

        // Export merged composition
        try fileManager.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        let outputURL = exportDirectory.appendingPathComponent(outputName)
        try? fileManager.removeItem(at: outputURL)

        guard let exporter = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw SaveError.mergeFailed
        }

        do {
            if #available(iOS 18.0, *) {
                try await exporter.export(to: outputURL, as: .mp4)
            } else {
                exporter.outputURL = outputURL
                exporter.outputFileType = .mp4
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    exporter.exportAsynchronously { continuation.resume() }
                }
                if exporter.status != .completed {
                    throw exporter.error ?? SaveError.mergeFailed
                }
            }
        } catch {
            // Do not leave a partial export behind.
            try? fileManager.removeItem(at: outputURL)
            throw error
        }
        return outputURL
    }

    // MARK: - Private: Save to Photos

    static func saveFileToPhotos(_ fileURL: URL, creationDate: Date, location: CLLocation?) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw SaveError.photosAccessDenied
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .video, fileURL: fileURL, options: nil)
                request.creationDate = creationDate
                request.location = location
            }
        } catch {
            Log.storage.error("Photos rejected the clip: \(error.localizedDescription)")
            throw SaveError.photosSaveFailed
        }
    }
}

private extension ClipLocation {
    init(_ location: CLLocation) {
        self.init(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitude: location.altitude,
            horizontalAccuracy: location.horizontalAccuracy,
            verticalAccuracy: location.verticalAccuracy,
            timestamp: location.timestamp
        )
    }
}

private extension CLLocation {
    convenience init(_ location: ClipLocation) {
        self.init(
            coordinate: CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude),
            altitude: location.altitude,
            horizontalAccuracy: location.horizontalAccuracy,
            verticalAccuracy: location.verticalAccuracy,
            timestamp: location.timestamp
        )
    }
}
