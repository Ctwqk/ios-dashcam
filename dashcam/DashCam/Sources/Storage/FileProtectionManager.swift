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
    /// Segments left behind by an earlier session; the user decides whether to save them.
    var recoveredSegments = 0
    /// Segments that cannot be played.
    var unreadableSegments = 0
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

    enum SaveError: Error {
        case mergeFailed
        case photosAccessDenied
        case photosSaveFailed
        case unreadable

        var message: String {
            switch self {
            case .mergeFailed: return NSLocalizedString("error.mergeFailed", comment: "")
            case .photosAccessDenied: return NSLocalizedString("error.photosAccessDenied", comment: "")
            case .photosSaveFailed: return NSLocalizedString("error.photosSaveFailed", comment: "")
            case .unreadable: return NSLocalizedString("error.unreadable", comment: "")
            }
        }

        var failure: ExportQueue.Failure {
            switch self {
            case .mergeFailed, .photosSaveFailed: return .retryable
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

    /// Called on the main thread after each attempt, with the number of segments saved (0 if it failed).
    var onExportFinished: ((ProtectedClip, Int) -> Void)?

    private let fileManager = FileManager.default
    private let store: ProtectedClipStore
    private let exportDirectory: URL
    private let saveToPhotos: PhotoSaver
    private var queue: ExportQueue
    private var isExporting = false
    private var retryGeneration = 0

    init(
        directory: URL = FileProtectionManager.protectedDirectory,
        exportDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("dashcam-export"),
        backoff: RetryBackoff = RetryBackoff(base: 30, cap: 1800),
        saveToPhotos: @escaping PhotoSaver = FileProtectionManager.saveFileToPhotos
    ) {
        self.store = ProtectedClipStore(directory: directory)
        self.exportDirectory = exportDirectory
        self.saveToPhotos = saveToPhotos
        self.queue = ExportQueue(backoff: backoff)

        // Only merged copies are ever written there; their segments are still in the store.
        try? fileManager.removeItem(at: exportDirectory)

        // Never clear the store itself: what an earlier session left in it is footage that is not in Photos yet.
        store.prepare()
        store.adoptLooseFiles()
        reload()
    }

    // MARK: - Protect

    /// Takes over the segments an earlier session left in the loop's directory. Call before recording starts.
    func recoverSegments(from directory: URL) {
        if let clip = store.recoverSegments(from: directory) {
            Log.storage.notice("recovered \(clip.files.count) segment(s) from an earlier session")
        }
        reload()
    }

    /// Moves finished segments into protected storage, as a new clip or at the end of `clip`.
    func protect(
        _ files: [URL],
        metadata: ClipMetadata,
        location: CLLocation?,
        addingTo clip: ProtectedClip? = nil
    ) -> ProtectedClipStore.ProtectResult {
        let result: ProtectedClipStore.ProtectResult
        if let clip {
            result = store.add(files, to: clip)
        } else {
            result = store.protect(files, metadata: metadata, location: location.map(ClipLocation.init))
        }
        reload()
        return result
    }

    /// Keeps a clip from being saved while more footage is still being added to it.
    func hold(_ clip: ProtectedClip) {
        queue.hold(clip.id)
    }

    func release(_ clip: ProtectedClip) {
        queue.release(clip.id)
    }

    // MARK: - Save

    /// Saves everything that is due. Does nothing if a save is running; it goes on with the rest by itself.
    func exportPending() {
        guard !isExporting else { return }
        guard let clip = queue.next(now: Date()) else {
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
        queue.retryNow()
        exportPending()
    }

    func saveRecovered() {
        queue.approveRecovered()
        publish()
        exportPending()
    }

    // MARK: - Discard (only on the user's request)

    func discardRecovered() {
        discard(queue.recovered)
    }

    func discardFailed() {
        discard(queue.failed)
    }

    func discardUnreadable() {
        discard(queue.unreadable)
    }

    // MARK: - Private: Export

    private func finish(_ clip: ProtectedClip, with result: Result<SavedFiles, SaveError>) {
        isExporting = false
        var savedSegments = 0
        switch result {
        case .success(let saved):
            savedSegments = saved.files.count
            savedCount += 1
            if saved.unreadableCount > 0 {
                queue.failed(clip.id, .unreadable, message: SaveError.unreadable.message, now: Date())
            } else {
                queue.succeeded(clip.id)
            }
            do {
                try store.remove(saved.files, from: clip)
            } catch {
                Log.storage.error("could not delete a saved clip: \(error.localizedDescription)")
            }
        case .failure(let error):
            queue.failed(clip.id, error.failure, message: error.message, now: Date())
        }
        reload()
        onExportFinished?(clip, savedSegments)
        exportPending()
    }

    private func scheduleRetry() {
        retryGeneration += 1
        guard let date = queue.nextRetry else { return }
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
        for file in clip.files where await isPlayable(file) {
            playable.append(file)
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

    private func isPlayable(_ file: URL) async -> Bool {
        let asset = AVURLAsset(url: file)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty,
              let duration = try? await asset.load(.duration) else { return false }
        return duration.seconds > 0
    }

    // MARK: - Private: State

    private func discard(_ clips: [ProtectedClip]) {
        for clip in clips {
            do {
                try store.discard(clip)
            } catch {
                Log.storage.error("could not discard a clip: \(error.localizedDescription)")
            }
        }
        reload()
    }

    private func reload() {
        queue.update(store.clips())
        publish()
    }

    private func publish() {
        status = FootageStatus(
            waitingClips: queue.waiting.count,
            isExporting: isExporting,
            waitingReason: queue.waitingReason,
            recoveredSegments: queue.recovered.reduce(0) { $0 + $1.files.count },
            unreadableSegments: queue.unreadable.reduce(0) { $0 + $1.files.count }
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
