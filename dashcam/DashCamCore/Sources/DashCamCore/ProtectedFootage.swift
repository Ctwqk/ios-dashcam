import Foundation

/// Everything that left the loop and is not in Photos yet: the clips on disk, the segments that could not be moved into
/// their clip so far, and the order in which clips are saved.
///
/// A clip that still lacks segments is never offered for saving. It would look like a complete save although, say, the
/// segment with the impact is missing. Moving them is tried again whenever the clip's turn comes: after a growing
/// delay, or right away with `retryNow()`. Until then it counts as waiting, with a reason.
public struct ProtectedFootage: Sendable {
    /// Segments that belong to a clip but are still in the loop's directory. The loop no longer knows them, so it
    /// cannot delete them. The clip's manifest names them too, for the case that the app is killed now.
    private struct Backlog: Sendable {
        var metadata: ClipMetadata
        var location: ClipLocation?
        var files: [URL]
    }

    private let store: ProtectedClipStore
    private let incompleteMessage: String
    private var queue: ExportQueue
    private var clips: [String: ProtectedClip] = [:]
    private var backlog: [String: Backlog] = [:]

    /// `incompleteMessage` is the `waitingReason` of a clip that lacks segments.
    public init(store: ProtectedClipStore, backoff: RetryBackoff, incompleteMessage: String) {
        self.store = store
        self.incompleteMessage = incompleteMessage
        self.queue = ExportQueue(backoff: backoff)
        // Never clear the store itself: what an earlier session left in it is footage that is not in Photos yet.
        store.prepare()
        _ = try? store.adoptLooseFiles()
        reload()
    }

    // MARK: - State

    public var waitingClips: Int { queue.waiting.count }
    public var waitingReason: String? { queue.waitingReason }
    /// Segments the user has to decide about, including those that could not be moved yet.
    public var recoveredSegments: Int {
        queue.recovered.reduce(0) { $0 + $1.files.count + (backlog[$1.id]?.files.count ?? 0) }
    }
    public var unreadableSegments: Int { queue.unreadable.reduce(0) { $0 + $1.files.count } }

    /// Whether the clip lacks segments that could not be moved yet.
    public func isIncomplete(_ id: String) -> Bool { backlog[id] != nil }

    // MARK: - Protecting

    /// Takes over the segments an earlier session left in the loop's directory. Call before recording starts.
    /// Throws if they cannot be listed; they are then found at the next launch.
    /// Returns how many segments were moved.
    @discardableResult
    public mutating func recoverSegments(from directory: URL, now: Date) throws -> Int {
        let results: [ProtectedClipStore.ProtectResult]
        do {
            results = try store.recoverSegments(from: directory)
        } catch {
            // Clips that were waiting for segments must not pass for complete now.
            for clip in clips.values where !clip.pendingFiles.isEmpty {
                protect(
                    clip.pendingFiles.map(directory.appendingPathComponent),
                    metadata: metadata(of: clip), location: clip.location, addingTo: clip.id, now: now
                )
            }
            throw error
        }
        let before = segmentsOnDisk
        for result in results {
            if let clip = result.clip {
                clips[clip.id] = clip
                backlog[clip.id] = Backlog(metadata: metadata(of: clip), location: clip.location, files: result.unmoved)
                settle(clip.id, now: now)
            } else if let first = result.unmoved.first {
                let metadata = ClipMetadata(
                    trigger: .recovered,
                    startDate: SegmentNaming.parseSegmentFilename(first.lastPathComponent)?.startTime ?? now,
                    segmentCount: result.unmoved.count,
                    duration: 0
                )
                let id = metadata.directoryName()
                backlog[id] = Backlog(metadata: metadata, location: nil, files: result.unmoved)
                settle(id, now: now)
            }
        }
        return segmentsOnDisk - before
    }

    /// Takes over finished segments (in playback order) from the loop, as a new clip or as part of clip `id`, and returns
    /// the clip's id. From now on they are this type's responsibility, including those that cannot be moved yet.
    /// `nil` if there is nothing to protect.
    @discardableResult
    public mutating func protect(
        _ files: [URL],
        metadata: ClipMetadata,
        location: ClipLocation?,
        addingTo id: String? = nil,
        now: Date
    ) -> String? {
        guard !files.isEmpty else { return nil }
        let id = id ?? metadata.directoryName()
        var all = backlog[id] ?? Backlog(metadata: metadata, location: location, files: [])
        all.files += files
        backlog[id] = all
        moveBacklog(of: id, now: now)
        return id
    }

    /// Keeps a clip from being saved while more footage is still being added to it.
    public mutating func hold(_ id: String) { queue.hold(id) }
    public mutating func release(_ id: String) { queue.release(id) }

    // MARK: - Saving

    /// The clip to save now. Clips that lack segments get them first, or have to wait again.
    public mutating func next(now: Date) -> ProtectedClip? {
        var tried: Set<String> = []
        while let clip = queue.next(now: now) {
            guard isIncomplete(clip.id) else { return clip }
            // Without a delay between attempts the same clip would be offered forever.
            guard tried.insert(clip.id).inserted else { return nil }
            moveBacklog(of: clip.id, now: now)
        }
        return nil
    }

    /// When `next(now:)` is worth asking again.
    public var nextRetry: Date? { queue.nextRetry }

    /// Makes everything that failed due right away.
    public mutating func retryNow() {
        reload()
        queue.retryNow()
    }

    /// The user wants the recovered footage in Photos.
    public mutating func approveRecovered() { queue.approveRecovered() }

    /// `files` are in Photos: deletes them, and nothing else. With `unreadable`, the other files of the clip cannot be
    /// played; they stay until the user discards them. If deleting fails, the clip is still not saved a second time.
    public mutating func saved(_ files: [URL], of clip: ProtectedClip, unreadable message: String?, now: Date) throws {
        if let message {
            queue.failed(clip.id, .unreadable, message: message, now: now)
        } else {
            queue.succeeded(clip.id)
        }
        defer { reload() }
        try store.remove(files, from: clip)
    }

    public mutating func failed(_ clip: ProtectedClip, _ failure: ExportQueue.Failure, message: String, now: Date) {
        queue.failed(clip.id, failure, message: message, now: now)
        reload()
    }

    // MARK: - Discarding (only on the user's request)

    public mutating func discardRecovered() throws { try discard(queue.recovered) }
    public mutating func discardFailed() throws { try discard(queue.failed) }
    public mutating func discardUnreadable() throws { try discard(queue.unreadable) }

    // MARK: - Private

    private var segmentsOnDisk: Int { clips.values.reduce(0) { $0 + $1.files.count } }

    private func metadata(of clip: ProtectedClip) -> ClipMetadata {
        ClipMetadata(trigger: clip.trigger, startDate: clip.startDate, segmentCount: clip.files.count, duration: 0)
    }

    private mutating func moveBacklog(of id: String, now: Date) {
        guard let entry = backlog[id] else { return }
        // A file that no longer exists cannot be waited for.
        let files = entry.files.filter { FileManager.default.fileExists(atPath: $0.path) }
        let result = store.protect(files, metadata: entry.metadata, location: entry.location, id: id)
        if let clip = result.clip { clips[id] = clip }
        backlog[id]?.files = result.unmoved
        settle(id, now: now)
    }

    /// Records whether the clip has all its segments now.
    private mutating func settle(_ id: String, now: Date) {
        if backlog[id]?.files.isEmpty == true { backlog[id] = nil }
        reload()
        if isIncomplete(id) {
            queue.failed(id, .retryable, message: incompleteMessage, now: now)
        } else {
            queue.reset(id)
        }
    }

    /// Goes on with the other clips if one cannot be deleted.
    private mutating func discard(_ discarded: [ProtectedClip]) throws {
        var firstError: Error?
        for clip in discarded {
            do {
                for file in backlog[clip.id]?.files ?? [] where FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.removeItem(at: file)
                }
                backlog[clip.id] = nil
                try store.discard(clip)
                clips[clip.id] = nil
            } catch {
                firstError = firstError ?? error
            }
        }
        reload()
        if let firstError { throw firstError }
    }

    /// Reads the clips from disk again. One that cannot be read right now is not gone: it stays as it was known last.
    private mutating func reload() {
        if let listing = try? store.list() {
            var found = Dictionary(uniqueKeysWithValues: listing.clips.map { ($0.id, $0) })
            for id in listing.unreadable { found[id] = clips[id] }
            clips = found
        }
        var known = clips
        // Clips of which no segment could be moved yet have no directory, but must not go unnoticed.
        for (id, entry) in backlog where known[id] == nil {
            known[id] = ProtectedClip(
                id: id, directory: store.directory.appendingPathComponent(id, isDirectory: true),
                trigger: entry.metadata.trigger, startDate: entry.metadata.startDate, location: entry.location,
                files: [], pendingFiles: entry.files.map(\.lastPathComponent)
            )
        }
        queue.update(known.values.sorted { ($0.startDate, $0.id) < ($1.startDate, $1.id) })
    }
}
