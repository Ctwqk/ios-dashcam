import Foundation
import Combine
import CoreLocation
import DashCamCore

/// Owns the on-disk side of the rolling buffer: it records which segment files exist,
/// deletes the ones that fall off the loop, and moves them into protected storage on a save.
///
/// All eviction decisions are made by `LoopBuffer` / `StoragePolicy` in DashCamCore.
/// Every method must be called on the main thread; file deletion happens on a
/// background queue. Segments of an earlier session are not touched here: they are recovered by
/// `FileProtectionManager` before recording starts.
final class LoopBufferManager: ObservableObject {
    static var segmentsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("dashcam/segments")
    }

    @Published private(set) var segments: [Segment] = []
    @Published private(set) var totalBufferDuration: TimeInterval = 0

    private var buffer: LoopBuffer
    private var configuredMaxSegments: Int
    private let directory: URL
    private let storagePolicy: StoragePolicy
    private let fileManager = FileManager.default

    /// The clip that is being put together. While there is one, segments do not stay in the loop.
    private struct OpenClip {
        let trigger: ClipMetadata.Trigger
        let location: CLLocation?
        let protection: FileProtectionManager
        /// `nil` until there is a segment in it.
        var id: String?
    }
    private var openClip: OpenClip?

    /// Background queue for all file I/O (delete, create directory, etc.)
    private let ioQueue = DispatchQueue(label: "com.dashcam.loopbuffer.io", qos: .utility)

    init(
        config: DashcamConfig,
        directory: URL = LoopBufferManager.segmentsDirectory,
        storagePolicy: StoragePolicy = StoragePolicy()
    ) {
        self.buffer = LoopBuffer(maxSegments: config.maxSegments)
        self.configuredMaxSegments = config.maxSegments
        self.directory = directory
        self.storagePolicy = storagePolicy

        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: - Loop

    func updateMaxSegments(_ max: Int) {
        configuredMaxSegments = max
        delete(buffer.setMaxSegments(max))
        publish()
    }

    func addSegment(_ segment: Segment) {
        delete(buffer.append(segment))
        moveToOpenClip()
        publish()
    }

    /// Shortens the loop when the disk is nearly full (and restores it when space frees up).
    func enforceQuota(freeBytes: Int64, bufferBytes: Int64) {
        let allowed = storagePolicy.allowedSegments(
            configuredMax: configuredMaxSegments,
            currentCount: buffer.segments.count,
            bufferBytes: bufferBytes,
            freeBytes: freeBytes
        )
        guard allowed != buffer.maxSegments else { return }
        Log.storage.notice("adjusting loop to \(allowed) segments (free \(freeBytes) bytes)")
        delete(buffer.setMaxSegments(allowed))
        publish()
    }

    /// Delete all buffer segment files and clear the list.
    func discardAllSegments() {
        delete(buffer.removeAll())
        publish()
    }

    // MARK: - Protect

    /// Moves every finished segment out of the loop and into a protected clip, so that nothing the loop does from now on
    /// can delete it. Each segment added until `endClip` follows at once: it neither pushes an older one out of a
    /// full loop, nor can it be pushed out itself. The clip is not saved to Photos before it ends.
    ///
    /// If a clip is open already, the segments are going into that one, and this does nothing.
    ///
    /// The files are renamed, not copied, so this is fast enough for the main thread and works on a full disk.
    func beginClip(_ trigger: ClipMetadata.Trigger, location: CLLocation?, in protection: FileProtectionManager) {
        guard openClip == nil else { return }
        openClip = OpenClip(trigger: trigger, location: location, protection: protection)
        moveToOpenClip()
        publish()
    }

    /// Closes the clip begun for `trigger` and lets it be saved. Returns its id, or `nil` if no such clip is open or
    /// there was no footage for it.
    @discardableResult
    func endClip(_ trigger: ClipMetadata.Trigger) -> String? {
        guard let clip = openClip, clip.trigger == trigger else { return nil }
        openClip = nil
        if let id = clip.id { clip.protection.release(id) }
        return clip.id
    }

    // MARK: - Private

    /// Hands all segments over to the open clip. Those whose files cannot be moved right now are its business as well:
    /// `ProtectedFootage` keeps track of them, and the loop cannot delete what it does not know.
    private func moveToOpenClip() {
        guard let clip = openClip else { return }
        let segments = buffer.removeAll().filter { fileManager.fileExists(atPath: url(for: $0).path) }
        guard let metadata = ClipMetadata.make(trigger: clip.trigger, segments: segments) else { return }
        openClip?.id = clip.protection.protect(
            segments.map(url(for:)), metadata: metadata, location: clip.location, addingTo: clip.id
        )
    }

    private func url(for segment: Segment) -> URL {
        directory.appendingPathComponent(segment.filename)
    }

    private func publish() {
        segments = buffer.segments
        totalBufferDuration = buffer.totalDuration
    }

    private func delete(_ evicted: [Segment]) {
        guard !evicted.isEmpty else { return }
        let urls = evicted.map(url(for:))
        ioQueue.async { [fileManager] in
            for url in urls {
                try? fileManager.removeItem(at: url)
            }
        }
    }
}
