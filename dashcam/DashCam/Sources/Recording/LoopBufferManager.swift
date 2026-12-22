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

    /// Moves every finished segment out of the loop and into protected storage, so that nothing the loop does from now
    /// on can delete it. With `clip`, the segments are added to that clip. Returns the clip they are in, or `nil`
    /// if none could be moved.
    ///
    /// The files are renamed, not copied, so this is fast enough for the main thread and works on a full disk.
    @discardableResult
    func protectSegments(
        trigger: ClipMetadata.Trigger,
        location: CLLocation?,
        addingTo clip: ProtectedClip? = nil,
        in protection: FileProtectionManager
    ) -> ProtectedClip? {
        let available = buffer.segments.filter { fileManager.fileExists(atPath: url(for: $0).path) }
        guard let metadata = ClipMetadata.make(trigger: trigger, segments: available) else { return nil }

        let result = protection.protect(
            available.map(url(for:)), metadata: metadata, location: location, addingTo: clip
        )
        let unmoved = Set(result.unmoved.map(\.lastPathComponent))
        let moved = available.filter { !unmoved.contains($0.filename) }.map(\.id)
        // Their files are no longer here, so there is nothing to delete.
        buffer.remove(moved)
        buffer.release(moved)

        // A file that could not be moved stays in the loop's directory, but the loop must not delete it. The next
        // save tries again, and otherwise it is recovered at the next launch.
        let stuck = available.filter { unmoved.contains($0.filename) }.map(\.id)
        if !stuck.isEmpty {
            Log.storage.error("\(stuck.count) segment(s) could not be moved to protected storage")
            buffer.hold(stuck)
        }
        publish()
        return result.clip
    }

    // MARK: - Private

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
