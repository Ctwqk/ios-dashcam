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
/// Only its writer can say that a segment is complete. If the app was relaunched before it did, the clip gets what there is
/// of the segment, but stays incomplete.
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
        /// What writers are still working on, for the clip.
        var recordings: [URL] = []
        /// More footage is still being added.
        var isOpen = false
        /// Whether the manifest says the same as `clip`.
        var isRecorded = true
        /// Whether it is from an earlier session, and its pending segments have not been looked for yet.
        var isUnresolved = false
        /// Whether its manifest was lost or damaged when it was read last.
        var isManifestLost = false
        /// Whether the user has decided about the clip, or it was saved, since its manifest was lost.
        var isSettled = false

        /// Whether segments elsewhere may be its without anybody knowing.
        var isOwnerUnknown: Bool { isManifestLost && !isSettled }

        var isRetrying: Bool { !backlog.isEmpty || !isRecorded }

        mutating func add(_ parts: [ClipPart]) {
            for part in parts {
                recordings.removeAll { $0.lastPathComponent == part.filename }
                switch part {
                case .file(let file):
                    clip.confirm(part.filename)
                    clip.expect(part.filename)
                    if !backlog.contains(file) { backlog.append(file) }
                case .awaited(let file):
                    clip.awaitWriter(of: part.filename)
                    recordings.append(file)
                case .lost: clip.miss(part.filename)
                case .empty: clip.forget(part.filename)
                }
            }
        }

        /// `found` is the clip as it is on disk, or `nil` if there is no footage in its directory.
        mutating func update(found: ProtectedClip?, isManifestLost: Bool) {
            clip.update(found: found?.files ?? [])
            // Without it, the next launch could not tell whether the clip is complete.
            if isManifestLost, clip.isSealed || isOpen { isRecorded = false }
            // Only a manifest that makes sense again proves that this is over.
            guard found != nil else { return }
            self.isManifestLost = isManifestLost
            if !isManifestLost { isSettled = false }
        }
    }

    private let store: ProtectedClipStore
    private let backoff: RetryBackoff
    private let incompleteMessage: String
    private var queue: ExportQueue
    private var entries: [String: Entry] = [:]
    private var undeleted: Set<String> = []

    /// Where an earlier session left segments, and those of them that may belong to a clip that cannot be read right now.
    private var leftoverDirectory: URL?
    private var leftovers: [URL] = []
    /// Clips that could not be read last time, whether they were known before or not.
    private var unreadable: Set<String> = []
    private var isStoreUnreadable = false
    /// Segments the user had deleted before this launch, or has since. Clips may still ask for them.
    private var deleted: Set<String> = []
    private var isDeletedUnreadable = false
    /// Whether some of the clips, or all, or the list of deleted segments could not be read last time.
    public var isInaccessible: Bool { isStoreUnreadable || !unreadable.isEmpty || isDeletedUnreadable }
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
    /// Those of them of which there is something to save.
    public var savableIncompleteClips: Int { queue.savableIncomplete.count }
    /// Segments the user has to decide about, including those that could not be moved yet.
    public var recoveredSegments: Int {
        queue.recovered.reduce(0) { $0 + $1.files.count + $1.pendingFiles.count }
    }
    /// Whether the user wanted to delete a clip that is still here because that failed.
    public var hasUndeletedClips: Bool { !undeleted.isDisjoint(with: entries.keys) }
    public var unreadableSegments: Int { queue.unreadable.reduce(0) { $0 + $1.files.count } }

    /// `nil` if there is no such clip (any more).
    public func condition(of id: String) -> Condition? {
        guard let entry = entries[id] else { return nil }
        if entry.isRetrying { return .retrying }
        return entry.clip.hasEverything && (entry.isOpen || entry.clip.isSealed) ? .complete : .incomplete
    }

    // MARK: - Protecting

    /// Takes over the segments an earlier session left in the loop's directory. Call before recording starts.
    /// Throws if they cannot be listed; they are then found at the next launch.
    /// Returns how many segments were moved.
    ///
    /// Segments that a clip is waiting for join that clip. While a clip cannot be read, or has lost its manifest, the
    /// others might be its. They stay where they are until that is known, or the user has decided about the clip.
    ///
    /// Segments the user has deleted are no footage, even if their files are still there, or a clip is waiting for them.
    @discardableResult
    public mutating func recoverSegments(from directory: URL, now: Date) throws -> Int {
        let before = segmentsOnDisk
        leftoverDirectory = directory
        let found = Result {
            // Before their files are gone, and they are not on the list any more.
            try readDeleted(for: directory)
            _ = try tombstones(for: directory).purge()
            return try store.videoFiles(in: directory).filter { !deleted.contains($0.lastPathComponent) }
        }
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
        return keep(entry, now: now)
    }

    private mutating func keep(_ entry: Entry, now: Date) -> String? {
        guard !entry.clip.expectedFiles.isEmpty else { return nil }
        let id = entry.clip.id
        entries[id] = entry
        if entry.isOpen { queue.hold(id) }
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
        if needsResolving, accessRetry ?? .distantPast <= now { resolve(now: now) }
        // Putting a clip in order may tell whose the other segments are not.
        defer { recoverLeftovers(now: now) }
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
    public var nextRetry: Date? {
        [queue.nextRetry, needsResolving ? accessRetry ?? .distantPast : nil].compactMap { $0 }.min()
    }

    /// Makes everything that failed due right away.
    public mutating func retryNow(now: Date) {
        resolve(now: now)
        queue.retryNow()
    }

    /// The user wants the recovered footage in Photos.
    public mutating func approveRecovered() {
        undeleted.subtract(queue.recovered.map(\.id))
        queue.approveRecovered()
    }

    /// The user wants what there is of the incomplete clips in Photos.
    public mutating func approveIncomplete() {
        undeleted.subtract(queue.savableIncomplete.map(\.id))
        queue.approveIncomplete()
    }

    /// `files` of `clip`, as offered by `next(now:)`, are in Photos: deletes them, and nothing else. With `unreadable`, the
    /// other files of the clip cannot be played; they stay until the user discards them. If deleting fails, the files are
    /// still not saved a second time. Without it, other files of the clip are still to be saved.
    public mutating func saved(_ files: [URL], of clip: ProtectedClip, unreadable message: String?, now: Date) throws {
        let current = entries[clip.id]?.clip ?? clip
        var rest = current
        rest.markSaved(files, accepting: clip.missingFiles)
        if current.files.contains(where: { !clip.files.contains($0) }) {
            // A late segment joined the clip while it was being saved.
            queue.reopen(clip.id)
        } else if let message {
            queue.failed(clip.id, .unreadable, message: message, now: now)
        } else if rest.isWaiting || (rest.files.isEmpty && rest.isWorthKeeping) {
            // More may come, or something has gone missing that the user did not know of.
            queue.reopen(clip.id)
        } else if rest.files.isEmpty {
            queue.succeeded(clip.id)
        }
        entries[clip.id]?.clip = rest
        entries[clip.id]?.isSettled = true
        let removal = Result { try store.remove(files, from: current, accepting: clip.missingFiles) }
        reload()
        recoverLeftovers(now: now)
        try removal.get()
    }

    public mutating func failed(_ clip: ProtectedClip, _ failure: ExportQueue.Failure, message: String, now: Date) {
        queue.failed(clip.id, failure, message: message, now: now)
        reload()
    }

    // MARK: - Discarding (only on the user's request)

    // What a writer is still working on goes, too. If the writer finishes it after all, `add` returns `false`. Until then it
    // is among the `SegmentTombstones`, in case the app is killed. A clip that cannot be deleted stays, and can be deleted
    // another time.

    public mutating func discardRecovered(now: Date) throws { try discard(queue.recovered, now: now) }
    public mutating func discardIncomplete(now: Date) throws { try discard(queue.incomplete, now: now) }
    public mutating func discardFailed(now: Date) throws { try discard(queue.failed, now: now) }
    public mutating func discardUnreadable(now: Date) throws { try discard(queue.unreadable, now: now) }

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

    /// Whether there may be more to find out about an earlier session.
    private var needsResolving: Bool {
        isInaccessible || (leftoverDirectory != nil && entries.values.contains(where: \.isUnresolved))
    }

    /// Finds out whose the segments of an earlier session are, as far as the clips can be read.
    private mutating func resolve(now: Date) {
        _ = try? store.adoptLooseFiles()
        reload()
        if let directory = leftoverDirectory, (try? readDeleted(for: directory)) != nil {
            // One by one, because archiving reads the clips again: one that could not be read before may turn up only then.
            // As long as it cannot be read, it stays unresolved.
            while let id = entries.filter({ $0.value.isUnresolved && isReadable($0.key) }).keys.min(),
                  let clip = entries[id]?.clip {
                entries[id]?.isUnresolved = false
                // Nobody is writing an awaited one any more. What there is of it is moved, but that does not complete it.
                let here = Set(clip.files.map(\.lastPathComponent))
                let elsewhere = clip.expectedFiles.filter {
                    clip.pendingFiles.contains($0) || clip.awaitedFiles.contains($0) && !here.contains($0)
                }
                guard !elsewhere.isEmpty else { continue }
                // What the user has deleted is never moved. The clip lacks it, as if the file were gone already.
                for name in elsewhere where deleted.contains(name) { entries[id]?.clip.miss(name) }
                entries[id]?.backlog = elsewhere.filter { !deleted.contains($0) }.map(directory.appendingPathComponent)
                leftovers.removeAll { elsewhere.contains($0.lastPathComponent) }
                archive(id, now: now)
            }
        }
        accessFailures = isInaccessible ? accessFailures + 1 : 0
        accessRetry = isInaccessible ? now.addingTimeInterval(backoff.delay(afterFailures: accessFailures)) : nil
        recoverLeftovers(now: now)
    }

    /// Makes a clip of the segments of an earlier session that belong to none, but only once that is certain.
    private mutating func recoverLeftovers(now: Date) {
        guard !leftovers.isEmpty, !isInaccessible,
              !entries.values.contains(where: { $0.isUnresolved || $0.isOwnerUnknown }) else { return }
        let files = store.inRecordingOrder(leftovers)
        leftovers = []
        var entry = Entry(clip: store.newClip(store.recoveredMetadata(of: files.files), location: nil))
        entry.clip.hasKnownOrder = files.isCertain
        entry.add(files.files.map(ClipPart.file))
        _ = keep(entry, now: now)
    }

    /// Finds out which segments the user has deleted. A clip can get none from elsewhere while that is unknown.
    private mutating func readDeleted(for directory: URL) throws {
        isDeletedUnreadable = true
        deleted.formUnion(try tombstones(for: directory).names())
        isDeletedUnreadable = false
    }

    /// The names of what a writer is still working on are on disk before anything of the clip goes. Afterwards nothing
    /// else would tell the next launch that the user does not want them. If they cannot be written, the clip stays as it is.
    private mutating func discard(_ clip: ProtectedClip) throws {
        let entry = entries[clip.id]
        let recordings = entry?.recordings ?? []
        let list = recordings.first.map { tombstones(for: $0.deletingLastPathComponent()) }
        try list?.add(recordings.map(\.lastPathComponent))
        do {
            let elsewhere = clip.pendingFiles + clip.awaitedFiles
            let files = (entry?.backlog ?? []) + recordings
                + elsewhere.compactMap { leftoverDirectory?.appendingPathComponent($0) }
            for file in files where FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
            leftovers.removeAll { elsewhere.contains($0.lastPathComponent) }
            try store.discard(clip)
        } catch {
            // The clip is still there, and waits for them. If this fails, the next launch counts them as missing.
            try? list?.withdraw(recordings.map(\.lastPathComponent))
            throw error
        }
        entries[clip.id] = nil
    }

    /// Goes on with the other clips if one cannot be deleted.
    private mutating func discard(_ discarded: [ProtectedClip], now: Date) throws {
        var firstError: Error?
        for clip in discarded {
            do {
                try discard(clip)
            } catch {
                undeleted.insert(clip.id)
                firstError = firstError ?? error
            }
        }
        reload()
        recoverLeftovers(now: now)
        if let firstError { throw firstError }
    }

    private func tombstones(for directory: URL) -> SegmentTombstones {
        SegmentTombstones(loopDirectory: directory, fileSystem: store.fileSystem)
    }

    private func isReadable(_ id: String) -> Bool { !isStoreUnreadable && !unreadable.contains(id) }

    /// Reads the clips from disk again. One that cannot be read right now is not gone: it stays as it was known last.
    private mutating func reload() {
        if let listing = try? store.list() {
            isStoreUnreadable = false
            unreadable = Set(listing.unreadable)
            let found = Dictionary(uniqueKeysWithValues: listing.clips.map { ($0.id, $0) })
            for id in entries.keys where isReadable(id) {
                entries[id]?.update(found: found[id], isManifestLost: listing.unrecorded.contains(id))
                if found[id] == nil, let entry = entries[id], !entry.isOpen, !entry.clip.isWorthKeeping { entries[id] = nil }
            }
            for clip in listing.clips where entries[clip.id] == nil {
                entries[clip.id] = Entry(
                    clip: clip, isUnresolved: true, isManifestLost: listing.unrecorded.contains(clip.id)
                )
            }
        } else {
            isStoreUnreadable = true
        }
        queue.update(
            entries.values.map(\.clip).sorted { ($0.startDate, $0.id) < ($1.startDate, $1.id) },
            retrying: Set(entries.filter(\.value.isRetrying).keys)
        )
    }
}
