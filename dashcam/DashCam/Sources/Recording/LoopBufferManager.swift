import Foundation
import Combine
import CoreLocation
import DashCamCore

/// What becomes of a segment. All events come on the main thread. Each segment that `started` gets one of the others
/// later, however long that takes.
enum SegmentEvent {
    case started(Segment)
    /// The file is complete. If it cannot be found all the same, footage is missing.
    case finished(Segment)
    /// There is no file, although something was, or should have been, recorded. Also if the writer could not even be
    /// created; then the segment never started.
    case lost(Segment, Error)
    /// It ended before the first frame. There is no file, and nothing is missing.
    case empty(Segment)

    /// What the writer of `segment` says in the end.
    init(_ result: Result<SegmentWriter.Outcome, Error>, of segment: Segment) {
        switch result {
        case .success(.recorded(let closed)): self = .finished(closed)
        case .success(.empty(let closed)): self = .empty(closed)
        case .failure(let error): self = .lost(segment, error)
        }
    }
}

/// Owns the on-disk side of the rolling buffer: it records which segment files exist,
/// deletes the ones that fall off the loop, and moves them into protected storage on a save.
///
/// All eviction decisions are made by `LoopBuffer` / `StoragePolicy` in DashCamCore.
/// Every method must be called on the main thread. Files that fall off the loop are deleted on a background queue; what the
/// user has deleted is gone at once, or else on a list on disk (`SegmentTombstones`), so that it does not come back at the
/// next launch. Segments of an earlier session are not touched here: they are recovered by `FileProtectionManager` before
/// recording starts.
///
/// What came first is told by `Segment.sequence`, which each segment gets when it starts, and never by the clock: that may
/// be set back while recording, and the segments after that are the newest ones although their times are the earliest.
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
    private let fileSystem: ClipFileSystem
    private let tombstones: SegmentTombstones

    /// Segments that are being recorded or finished.
    private var unfinished: [Segment] = []
    /// Where the footage in the loop has gaps because a writer failed; one segment for each gap.
    private var lost: [Segment] = []
    /// Set from the failure of a writer until the next one starts: nothing is being recorded.
    private var gap: Segment?
    /// The `sequence` of the latest segment that was finished.
    private var newestFinished = RecordingSequence.earlierSession
    /// Segments that nobody wants any more although their writers are not done, by file name: the user has discarded them, or
    /// the loop has moved on past them. They are not `unfinished` any more, so that no clip can wait for them. When the
    /// writer is done after all, they are deleted instead of getting back into the loop.
    private var unwanted: Set<String> = []

    /// The clips that unfinished segments belong to, by file name. The clip may have ended, or been deleted by the user,
    /// long before the segment comes.
    private struct Claim {
        let clip: String
        let protection: FileProtectionManager
    }
    private var claims: [String: Claim] = [:]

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
    private let ioQueue: DispatchQueue

    init(
        config: DashcamConfig,
        directory: URL = LoopBufferManager.segmentsDirectory,
        storagePolicy: StoragePolicy = StoragePolicy(),
        fileSystem: ClipFileSystem = .live,
        ioQueue: DispatchQueue = DispatchQueue(label: "com.dashcam.loopbuffer.io", qos: .utility)
    ) {
        self.buffer = LoopBuffer(maxSegments: config.maxSegments)
        self.configuredMaxSegments = config.maxSegments
        self.directory = directory
        self.storagePolicy = storagePolicy
        self.fileSystem = fileSystem
        self.ioQueue = ioQueue
        self.tombstones = SegmentTombstones(loopDirectory: directory, fileSystem: fileSystem)

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: - Loop

    func updateMaxSegments(_ max: Int) {
        configuredMaxSegments = max
        evict(buffer.setMaxSegments(max))
        publish()
    }

    func handle(_ event: SegmentEvent) {
        switch event {
        case .started(let segment):
            gap = nil
            unfinished.append(segment)
        case .finished(let segment):
            close(segment, with: addSegment)
        case .lost(let segment, _):
            close(segment, with: loseSegment)
        case .empty(let segment):
            close(segment) { resolveClaim(on: $0, as: .empty($0.filename)) }
        }
    }

    /// Whatever the writer has to say about a segment nobody wants any more, its file goes right now, and nothing is missing.
    private func close(_ segment: Segment, with report: (Segment) -> Void) {
        unfinished.removeAll { $0.id == segment.id }
        if isUnwanted(segment) {
            deleteNow([segment])
        } else {
            report(segment)
        }
    }

    /// Whether the user has deleted the loop or the clip that the segment belongs to, or the loop is past it.
    private func isUnwanted(_ segment: Segment) -> Bool {
        if unwanted.remove(segment.filename) != nil { return true }
        guard let claim = claims[segment.filename], claim.protection.condition(of: claim.clip) == nil else { return false }
        claims[segment.filename] = nil
        return true
    }

    private func addSegment(_ segment: Segment) {
        newestFinished = max(newestFinished, segment.sequence)
        if let gap, gap.isRecorded(before: segment) { self.gap = nil }
        guard !resolveClaim(on: segment, as: .file(url(for: segment))) else { return }
        evict(buffer.append(segment))
        moveToOpenClip(through: segment.sequence)
        publish()
    }

    private func loseSegment(_ segment: Segment) {
        // The failure of a writer may be reported only after the next one has started.
        let isLatest = segment.sequence > newestFinished && !unfinished.contains { segment.isRecorded(before: $0) }
        if isLatest { gap = gap ?? segment }
        guard !resolveClaim(on: segment, as: .lost(segment.filename)) else { return }
        // While the disk is full, one writer after the other fails.
        if let last = lost.last, last.sequence > newestFinished { return }
        lost.append(segment)
    }

    /// Tells the clip that waits for the segment. Returns `false` if there is none.
    @discardableResult
    private func resolveClaim(on segment: Segment, as part: ClipPart) -> Bool {
        guard let claim = claims.removeValue(forKey: segment.filename),
              claim.protection.add([part], to: claim.clip) else { return false }
        // If the clip has ended already, this may be all it was waiting for.
        claim.protection.exportPending()
        return true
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
        evict(buffer.setMaxSegments(allowed))
        publish()
    }

    /// Delete all buffer segment files and clear the list. Segments that are not finished yet are deleted when they are,
    /// unless a clip is waiting for them. If the app is closed before that, the next launch deletes them; that goes for those
    /// the loop is past as well.
    func discardAllSegments() {
        deleteNow(buffer.removeAll())
        lost.removeAll()
        giveUp { _ in true }
        do {
            try tombstones.add(unwanted.sorted())
        } catch {
            Log.storage.error("could not note which segments are deleted: \(error.localizedDescription)")
        }
        publish()
    }

    // MARK: - Protect

    /// Moves every finished segment out of the loop and into a protected clip, so that nothing the loop does from now on
    /// can delete it. Each segment added until `endClip` follows at once: it neither pushes an older one out of a
    /// full loop, nor can it be pushed out itself. The clip is not saved to Photos before it ends.
    ///
    /// Segments that are still being recorded or finished belong to the clip from the beginning, and so do gaps in the
    /// recording: the clip is only complete if nothing is missing.
    ///
    /// If a clip is open already, the segments are going into that one, and this does nothing.
    ///
    /// The files are renamed, not copied, so this is fast enough for the main thread and needs no space for them.
    func beginClip(_ trigger: ClipMetadata.Trigger, location: CLLocation?, in protection: FileProtectionManager) {
        guard openClip == nil else { return }
        openClip = OpenClip(trigger: trigger, location: location, protection: protection)
        if let gap, !lost.contains(gap) { lost.append(gap) }
        moveToOpenClip(through: .max)
        publish()
    }

    /// Closes the clip begun for `trigger` and lets it be saved. Returns its id, or `nil` if no such clip is open or
    /// there was no footage for it.
    ///
    /// Segments started until `end` belong to it, which is a number of `RecordingSequence` as their `sequence` is: that of the
    /// last one, or one taken after it started. If one of them is not finished yet, it joins the clip whenever it is.
    @discardableResult
    func endClip(_ trigger: ClipMetadata.Trigger, through end: UInt64 = .max) -> String? {
        guard openClip?.trigger == trigger else { return nil }
        moveToOpenClip(through: end)
        defer { openClip = nil }
        guard let clip = openClip, let id = clip.id else { return nil }
        clip.protection.release(id)
        return clip.protection.condition(of: id) == nil ? nil : id
    }

    // MARK: - Private

    /// Hands everything over to the open clip: the finished segments, and what is known about others started until `end`.
    /// Files that cannot be moved right now are its business as well: `ProtectedFootage` keeps track of them, and the
    /// loop cannot delete what it does not know.
    private func moveToOpenClip(through end: UInt64) {
        guard let clip = openClip else { return }
        // A segment keeps its claim if its clip is deleted, so it cannot get into another one, either.
        let awaited = unfinished.filter {
            $0.sequence <= end && claims[$0.filename] == nil && !unwanted.contains($0.filename)
        }
        let missing = lost.filter { $0.sequence <= end }
        lost.removeAll { $0.sequence <= end }

        var parts = buffer.removeAll().map { (segment: $0, part: ClipPart.file(url(for: $0))) }
        parts += awaited.map { ($0, .awaited(url(for: $0))) }
        parts += missing.map { ($0, .lost($0.filename)) }
        parts.sort { $0.segment.isRecorded(before: $1.segment) }
        guard let metadata = ClipMetadata.make(trigger: clip.trigger, segments: parts.map(\.segment)) else { return }

        if clip.id.map({ clip.protection.add(parts.map(\.part), to: $0) }) != true {
            openClip?.id = clip.protection.protect(parts.map(\.part), metadata: metadata, location: clip.location, isOpen: true)
        }
        guard let id = openClip?.id else { return }
        for segment in awaited { claims[segment.filename] = Claim(clip: id, protection: clip.protection) }
    }

    private func url(for segment: Segment) -> URL {
        directory.appendingPathComponent(segment.filename)
    }

    private func publish() {
        segments = buffer.segments
        totalBufferDuration = buffer.totalDuration
    }

    /// Nobody waits any more for the unfinished segments that `isObsolete` picks, except for those a clip is waiting for.
    private func giveUp(_ isObsolete: (Segment) -> Bool) {
        let obsolete = unfinished.filter { isObsolete($0) && claims[$0.filename] == nil }.map(\.filename)
        unwanted.formUnion(obsolete)
        unfinished.removeAll { unwanted.contains($0.filename) }
    }

    /// Deletes what fell off the back of the loop. A gap before what is left is none any more, and nobody misses a segment
    /// from that time whose writer is stuck. That segment is not forgotten, though: its writer may still be done one day.
    private func evict(_ evicted: [Segment]) {
        guard !evicted.isEmpty else { return }
        if let oldest = buffer.segments.first {
            lost.removeAll { $0.isRecorded(before: oldest) }
            giveUp { $0.isRecorded(before: oldest) }
        }
        delete(evicted)
    }

    /// If the app is closed before that, they are footage of an earlier session, and offered to the user.
    private func delete(_ segments: [Segment]) {
        guard !segments.isEmpty else { return }
        let urls = segments.map(url(for:))
        ioQueue.async { [fileSystem] in
            for url in urls {
                try? fileSystem.remove(url)
            }
        }
    }

    /// For what the user has deleted. A file that cannot be deleted now is deleted at the next launch, and never recovered.
    private func deleteNow(_ segments: [Segment]) {
        do {
            try tombstones.delete(segments.map(\.filename))
        } catch {
            Log.storage.error("could not delete a segment: \(error.localizedDescription)")
        }
    }
}
