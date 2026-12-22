import Foundation

/// Everything that left the loop and is not in Photos yet: the clips on disk, the segments that could not be moved into
/// their clip so far, and the order in which clips are saved.
///
/// A clip that lacks segments is never offered for saving on its own. It would look like a complete save although, say,
/// the segment with the impact is missing. There are two kinds:
/// - Something could not be moved or written *so far*. That is tried again whenever the clip's turn comes: after a growing
///   delay, or right away with `retryNow()`. Until then the clip counts as waiting, with a reason.
/// - A segment is gone or never came, or nobody knows whether one is missing. Then the user decides about the clip. If the
///   segment comes after all, it still joins the clip.
///
/// What is known here about a clip counts more than its manifest, which may be damaged. The other way round it is only
/// after a relaunch.
public struct ProtectedFootage: Sendable {
    public enum Condition: Equatable, Sendable {
        /// Nothing is missing (so far, if the clip is still open).
        case complete
        /// Something could not be moved or written, and will be tried again.
        case retrying
        /// Segments are missing, and only a late one could change that.
        case incomplete
    }

    private struct Entry: Sendable {
        var clip: ProtectedClip
        /// Segments of the clip that are still in the loop's directory. The loop no longer knows them, so it cannot delete
        /// them. The manifest names them too, for the case that the app is killed now.
        var backlog: [URL] = []
        /// More footage is still being added.
        var isOpen = false
        /// Whether the manifest says the same as `clip`.
        var isRecorded = true
        /// Whether it is from an earlier session, and its pending segments have not been looked for yet.
        var isUnresolved = false

        var isRetrying: Bool { !backlog.isEmpty || !isRecorded }

        mutating func add(_ parts: [ClipPart]) {
            for part in parts {
                switch part {
                case .file(let file):
                    clip.expect(file.lastPathComponent)
                    if !backlog.contains(file) { backlog.append(file) }
                case .awaited(let name): clip.expect(name)
                case .lost(let name): clip.miss(name)
                case .empty(let name): clip.forget(name)
                }
            }
        }

        /// `found` is the clip as it is on disk, or `nil` if there is no footage in its directory.
        mutating func update(found: ProtectedClip?, isManifestLost: Bool) {
            clip.update(found: found?.files ?? [])
            // Without it, the next launch could not tell whether the clip is complete.
            if isManifestLost, clip.isSealed || isOpen { isRecorded = false }
        }
    }

    private let store: ProtectedClipStore
    private let backoff: RetryBackoff
    private let incompleteMessage: String
    private var queue: ExportQueue
    private var entries: [String: Entry] = [:]

    /// Where an earlier session left segments, and those of them that may belong to a clip that cannot be read right now.
    private var leftoverDirectory: URL?
    private var leftovers: [URL] = []
    private var hasListedStore = false
    /// Whether there may be clips nothing is known about, because they could not be read so far.
    public private(set) var isInaccessible = false
    private var accessFailures = 0
    private var accessRetry: Date?

    /// `incompleteMessage` is the `waitingReason` of a clip with segments that could not be moved so far.
    public init(store: ProtectedClipStore, backoff: RetryBackoff, incompleteMessage: String) {
        self.store = store
        self.backoff = backoff
        self.incompleteMessage = incompleteMessage
        self.queue = ExportQueue(backoff: backoff)
        // Never clear the store itself: what an earlier session left in it is footage that is not in Photos yet.
        store.prepare()
        reload()
    }

    // MARK: - State

    public var waitingClips: Int { queue.waiting.count }
    public var waitingReason: String? { queue.waitingReason }
    /// Clips of which segments are missing, or may be. The user has to decide about them.
    public var incompleteClips: Int { queue.incomplete.count }
    /// Segments the user has to decide about, including those that could not be moved yet.
    public var recoveredSegments: Int {
        queue.recovered.reduce(0) { $0 + $1.files.count + $1.pendingFiles.count }
    }
    public var unreadableSegments: Int { queue.unreadable.reduce(0) { $0 + $1.files.count } }

    /// `nil` if there is no such clip (any more).
    public func condition(of id: String) -> Condition? {
        guard let entry = entries[id] else { return nil }
        if entry.isRetrying { return .retrying }
        let isWhole = entry.clip.pendingFiles.isEmpty && entry.clip.missingFiles.isEmpty
        return isWhole && (entry.isOpen || entry.clip.isSealed) ? .complete : .incomplete
    }

    // MARK: - Protecting

    /// Takes over the segments an earlier session left in the loop's directory. Call before recording starts.
    /// Throws if they cannot be listed; they are then found at the next launch.
    /// Returns how many segments were moved.
    ///
    /// Segments that a clip is waiting for join that clip. While a clip cannot be read, the others might be its, so they
    /// stay where they are until that is known.
    @discardableResult
    public mutating func recoverSegments(from directory: URL, now: Date) throws -> Int {
        let before = segmentsOnDisk
        leftoverDirectory = directory
        let found = Result { try store.videoFiles(in: directory) }
        leftovers = (try? found.get()) ?? []
        resolve(now: now)
        _ = try found.get()
        return segmentsOnDisk - before
    }

    /// Makes a new clip of segments (in playback order) and returns its id. From now on they are this type's
    /// responsibility, including those that cannot be moved yet. `nil` if there is nothing to protect.
    ///
    /// An open clip is not saved before `release(_:now:)`.
    @discardableResult
    public mutating func protect(
        _ parts: [ClipPart],
        metadata: ClipMetadata,
        location: ClipLocation?,
        isOpen: Bool = false,
        now: Date
    ) -> String? {
        var entry = Entry(clip: store.newClip(metadata, location: location), isOpen: isOpen)
        entry.clip.isSealed = !isOpen
        entry.add(parts)
        guard !entry.clip.expectedFiles.isEmpty else { return nil }
        let id = entry.clip.id
        entries[id] = entry
        if isOpen { queue.hold(id) }
        archive(id, now: now)
        return id
    }

    /// Adds segments to a clip, or tells what became of those it was waiting for. The clip may be closed already.
    /// Returns `false`, and does nothing, if there is no such clip any more.
    @discardableResult
    public mutating func add(_ parts: [ClipPart], to id: String, now: Date) -> Bool {
        guard entries[id] != nil else { return false }
        entries[id]?.add(parts)
        archive(id, now: now)
        return true
    }

    /// No more footage is being added, except what the clip is waiting for. It is saved if nothing is missing.
    public mutating func release(_ id: String, now: Date) {
        guard entries[id]?.isOpen == true else { return }
        entries[id]?.isOpen = false
        entries[id]?.clip.isSealed = true
        queue.release(id)
        archive(id, now: now)
    }

    // MARK: - Saving

    /// The clip to save now. Clips with segments that were not moved yet get them first, or have to wait again.
    public mutating func next(now: Date) -> ProtectedClip? {
        if let accessRetry, accessRetry <= now { resolve(now: now) }
        var tried: Set<String> = []
        while let clip = queue.next(now: now) {
            guard entries[clip.id]?.isRetrying == true else { return clip }
            // Without a delay between attempts the same clip would be offered forever.
            guard tried.insert(clip.id).inserted else { return nil }
            archive(clip.id, now: now)
        }
        return nil
    }

    /// When `next(now:)` is worth asking again.
    public var nextRetry: Date? { [queue.nextRetry, accessRetry].compactMap { $0 }.min() }

    /// Makes everything that failed due right away.
    public mutating func retryNow(now: Date) {
        resolve(now: now)
        queue.retryNow()
    }

    /// The user wants the recovered footage in Photos.
    public mutating func approveRecovered() { queue.approveRecovered() }

    /// The user wants what there is of the incomplete clips in Photos.
    public mutating func approveIncomplete() { queue.approveIncomplete() }

    /// `files` of `clip`, as offered by `next(now:)`, are in Photos: deletes them, and nothing else. With `unreadable`, the
    /// other files of the clip cannot be played; they stay until the user discards them. If deleting fails, the files are
    /// still not saved a second time.
    public mutating func saved(_ files: [URL], of clip: ProtectedClip, unreadable message: String?, now: Date) throws {
        let current = entries[clip.id]?.clip ?? clip
        if current.files.contains(where: { !clip.files.contains($0) }) {
            // A late segment joined the clip while it was being saved.
            queue.reopen(clip.id)
        } else if let message {
            queue.failed(clip.id, .unreadable, message: message, now: now)
        } else if !current.pendingFiles.isEmpty {
            queue.reopen(clip.id)
        } else {
            queue.succeeded(clip.id)
        }
        entries[clip.id]?.clip.markSaved(files)
        defer { reload() }
        try store.remove(files, from: current)
    }

    public mutating func failed(_ clip: ProtectedClip, _ failure: ExportQueue.Failure, message: String, now: Date) {
        queue.failed(clip.id, failure, message: message, now: now)
        reload()
    }

    // MARK: - Discarding (only on the user's request)

    public mutating func discardRecovered() throws { try discard(queue.recovered) }
    public mutating func discardIncomplete() throws { try discard(queue.incomplete) }
    public mutating func discardFailed() throws { try discard(queue.failed) }
    public mutating func discardUnreadable() throws { try discard(queue.unreadable) }

    // MARK: - Private

    private var segmentsOnDisk: Int { entries.values.reduce(0) { $0 + $1.clip.files.count } }

    /// Brings the clip's directory and manifest in line with what is known here, as far as possible at the moment.
    private mutating func archive(_ id: String, now: Date) {
        guard let entry = entries[id] else { return }
        let result = store.add(entry.backlog, to: entry.clip)
        entries[id]?.clip = result.clip
        entries[id]?.backlog = result.unmoved
        entries[id]?.isRecorded = result.isRecorded
        reload()
        if entries[id]?.isRetrying == true {
            queue.failed(id, .retryable, message: incompleteMessage, now: now)
        } else {
            queue.reset(id)
        }
    }

    /// Finds out whose the segments of an earlier session are, as far as the clips can be read.
    private mutating func resolve(now: Date) {
        _ = try? store.adoptLooseFiles()
        reload()
        if let directory = leftoverDirectory {
            for (id, entry) in entries where entry.isUnresolved {
                entries[id]?.isUnresolved = false
                guard !entry.clip.pendingFiles.isEmpty else { continue }
                entries[id]?.backlog = entry.clip.pendingFiles.map(directory.appendingPathComponent)
                leftovers.removeAll { entry.clip.pendingFiles.contains($0.lastPathComponent) }
                archive(id, now: now)
            }
        }
        if isInaccessible {
            accessFailures += 1
            accessRetry = now.addingTimeInterval(backoff.delay(afterFailures: accessFailures))
        } else {
            accessFailures = 0
            accessRetry = nil
            let files = leftovers
            leftovers = []
            protect(files.map(ClipPart.file), metadata: store.recoveredMetadata(of: files), location: nil, now: now)
        }
    }

    /// Goes on with the other clips if one cannot be deleted.
    private mutating func discard(_ discarded: [ProtectedClip]) throws {
        var firstError: Error?
        for clip in discarded {
            do {
                for file in entries[clip.id]?.backlog ?? [] where FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.removeItem(at: file)
                }
                entries[clip.id]?.backlog = []
                try store.discard(clip)
                entries[clip.id] = nil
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
            hasListedStore = true
            isInaccessible = listing.unreadable.contains { entries[$0] == nil }
            let found = Dictionary(uniqueKeysWithValues: listing.clips.map { ($0.id, $0) })
            for id in entries.keys where !listing.unreadable.contains(id) {
                entries[id]?.update(found: found[id], isManifestLost: listing.unrecorded.contains(id))
                if found[id] == nil, let entry = entries[id], !entry.isOpen, !entry.clip.isWorthKeeping { entries[id] = nil }
            }
            for clip in listing.clips where entries[clip.id] == nil {
                entries[clip.id] = Entry(clip: clip, isUnresolved: true)
            }
        } else {
            isInaccessible = !hasListedStore
        }
        queue.update(
            entries.values.map(\.clip).sorted { ($0.startDate, $0.id) < ($1.startDate, $1.id) },
            retrying: Set(entries.filter(\.value.isRetrying).keys)
        )
    }
}
