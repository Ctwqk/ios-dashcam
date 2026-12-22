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
/// after a relaunch, and if the manifest could not be used then, but can be later.
public struct ProtectedFootage: Sendable {
    /// Its `deleted` are the segments the user had deleted before this launch, or has since. Clips may still ask for them, or
    /// even have them.
    private var store: ProtectedClipStore
    private let backoff: RetryBackoff
    private let incompleteMessage: String
    private var queue: ExportQueue
    private var entries: [String: Entry] = [:]

    /// Where an earlier session left segments, and those of them that may belong to a clip that cannot be read right now.
    private var leftoverDirectory: URL?
    private var leftovers: [URL] = []
    /// Clips that could not be read last time, whether they were known before or not.
    private var unreadable: Set<String> = []
    private var isStoreUnreadable = false
    private enum DeletedList { case read, damaged, unreadable }
    /// The list of deleted segments, when it was read last.
    private var deletedList = DeletedList.read
    private var isDeletedUnreadable: Bool { deletedList != .read }
    /// Files on the list of deleted segments that a clip waits for after all, because it could not be deleted. The list could
    /// not be changed back yet.
    private var wronglyDeleted: Set<URL> = []
    /// Whether some of the clips, or all, or the list of deleted segments could not be read last time.
    public var isInaccessible: Bool { isStoreUnreadable || !unreadable.isEmpty || isDeletedUnreadable }
    private var accessRetry = AccessRetry()

    /// `incompleteMessage` is the `waitingReason` of a clip with segments that could not be moved so far.
    public init(store: ProtectedClipStore, backoff: RetryBackoff, incompleteMessage: String, now: Date) {
        self.store = store
        self.backoff = backoff
        self.incompleteMessage = incompleteMessage
        self.queue = ExportQueue(backoff: backoff)
        // Never clear the store itself: what an earlier session left in it is footage that is not in Photos yet.
        store.prepare()
        reload(now: now)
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
    public var hasUndeletedClips: Bool { entries.values.contains(where: \.clip.isUndeleted) }
    /// Those of them that lack nothing, and that the user can only delete or save. The others are among the incomplete, the
    /// recovered or the unreadable ones.
    public var undeletedClips: Int { queue.undeleted.count }
    public var unreadableSegments: Int { queue.unreadable.reduce(0) { $0 + $1.files.count } }

    /// `nil` if there is no such clip (any more).
    public func condition(of id: String) -> Condition? { entries[id]?.condition }

    // MARK: - Protecting

    /// Takes over the segments an earlier session left in the loop's directory. Call before recording starts.
    /// Throws if they cannot be listed; they are then found at the next launch.
    /// Returns how many segments were moved.
    ///
    /// Segments that a clip is waiting for join that clip. While a clip cannot be read, or has lost its manifest, the
    /// others might be its. They stay where they are until that is known, or the user has decided about the clip.
    ///
    /// Segments the user has deleted are no footage, even if their files are still there, or a clip is waiting for them, or
    /// has got them from an earlier version. They stay on the list until no clip has or names them any more. If the list is
    /// damaged, they are offered again rather than lose others, but nothing of an earlier session is saved without it.
    @discardableResult
    public mutating func recoverSegments(from directory: URL, now: Date) throws -> Int {
        let before = segmentsOnDisk
        leftoverDirectory = directory
        let found = Result {
            do { try readDeleted(for: directory) } catch is SegmentTombstones.Damaged {}
            return try store.videoFiles(in: directory).filter { !store.deleted.contains($0.lastPathComponent) }
        }
        leftovers = (try? found.get()) ?? []
        resolve(now: now)
        // Not before: from now on only the manifests tell that these are missing.
        if !isDeletedUnreadable { _ = try? tombstones(for: directory).purge(keeping: store.deletedInUse()) }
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
        entries[id]?.close()
        queue.release(id)
        archive(id, now: now)
    }

    // MARK: - Saving

    /// The clip to save now. Clips with segments that were not moved yet get them first, or have to wait again.
    public mutating func next(now: Date) -> ProtectedClip? {
        withdrawTombstones()
        for id in entries.keys { note(id) }
        checkDeleted(now: now)
        // The user may have decided about what there is of it, but there may be more.
        takeOverManifests(now: now)
        let isAccessDue = needsResolving && accessRetry.isDue(at: now)
        if isAccessDue || nextCleanup.map({ $0 <= now }) == true { resolve(now: now, isRetry: isAccessDue) }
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
        let resolving = isResolvable ? .distantPast : needsResolving ? accessRetry.date ?? .distantPast : nil
        return [queue.nextRetry, resolving, nextCleanup].compactMap { $0 }.min()
    }

    /// Makes everything that failed due right away. Only if the user has asked for it (`isRequested`), that includes saved clips
    /// that could not be cleared away: otherwise their manifests may need the time to come back.
    public mutating func retryNow(now: Date, isRequested: Bool = true) {
        resolve(now: now, isRequested: isRequested)
        queue.retryNow()
    }

    /// The user wants the recovered footage in Photos.
    public mutating func approveRecovered() {
        approve(queue.recovered) { $0.approveRecovered() }
    }

    /// The user wants what there is of the incomplete clips in Photos.
    public mutating func approveIncomplete() {
        approve(queue.savableIncomplete) { $0.approveIncomplete() }
    }

    /// The user wants the complete clips in Photos after all that could not be deleted.
    public mutating func approveUndeleted() {
        approve(queue.undeleted) { $0.approveUndeleted() }
    }

    /// `files` of `clip`, as offered by `next(now:)`, are in Photos: deletes them, and nothing else. With `unreadable`, the
    /// other files of `clip` cannot be played; they stay until the user discards them, which is possible once that is all
    /// there is of it. If deleting fails, the files are still not saved a second time. Without it, other files of the clip
    /// are still to be saved.
    public mutating func saved(_ files: [URL], of clip: ProtectedClip, unreadable message: String?, now: Date) throws {
        // Its manifest may have come back in the meantime. Then there may be more of the clip than what was saved.
        if let entry = entries[clip.id], entry.isGuessed || entry.isUnresolved { takeOverManifests(now: now) }
        let isGuessed = entries[clip.id]?.isGuessed == true
        let current = entries[clip.id]?.clip ?? clip
        var rest = current
        rest.markSaved(files, accepting: clip.missingFiles)
        entries[clip.id]?.clip = rest
        // One that is here already is nothing new, even if its writer never said that it was complete.
        let hasMore = current.files.contains { !clip.files.contains($0) } || !rest.filesElsewhere.isEmpty
            || rest.namesMore(than: clip, except: store.deleted)
        if let message {
            reject(clip.files.filter { !files.contains($0) }, of: clip.id, message: message, now: now)
        } else if hasMore || (rest.files.isEmpty && rest.isWorthKeeping) {
            // There is, or may be, more of the clip than the user knew of, or that has gone missing.
            queue.reopen(clip.id)
        } else if rest.files.isEmpty {
            queue.succeeded(clip.id)
        }
        // If deleting what was saved before has failed, its manifest may only be out of reach for a while.
        let isTooEarly = isGuessed && entries[clip.id]?.isWaiting(at: now) == true
        let removal = Result {
            try store.remove(files, from: current, accepting: clip.missingFiles, isGuessed: isGuessed, isTooEarly: isTooEarly)
        }
        // No access to `self` in the arguments of what changes an entry: that would overlap.
        let delay = backoff
        entries[clip.id]?.settle(removal, delay, now: now)
        reload(now: now)
        recoverLeftovers(now: now)
        try removal.get()
    }

    public mutating func failed(_ clip: ProtectedClip, _ failure: ExportQueue.Failure, message: String, now: Date) {
        if failure == .unreadable {
            takeOverManifests(now: now)
            reject(clip.files, of: clip.id, message: message, now: now)
        } else {
            queue.failed(clip.id, failure, message: message, now: now)
        }
        reload(now: now)
    }

    // MARK: - Discarding (only on the user's request)

    // What a writer is still working on goes, too. If the writer finishes it after all, `add` returns `false`. Until then it
    // is among the `SegmentTombstones`, in case the app is killed. A clip that cannot be deleted stays, and still gets its late
    // segments, but is not saved any more, unless the user says so. It can be deleted another time.

    public mutating func discardRecovered(now: Date) throws { try discard(queue.recovered, now: now) }
    public mutating func discardIncomplete(now: Date) throws { try discard(queue.incomplete, now: now) }
    public mutating func discardUndeleted(now: Date) throws { try discard(queue.undeleted, now: now) }
    public mutating func discardFailed(now: Date) throws { try discard(queue.failed, now: now) }
    public mutating func discardUnreadable(now: Date) throws {
        // If a manifest is back that names more of a clip, that has to be looked at first.
        takeOverManifests(now: now)
        try discard(queue.unreadable, now: now)
    }

    // MARK: - Private

    private var segmentsOnDisk: Int { entries.values.reduce(0) { $0 + $1.clip.files.count } }

    /// These files cannot be played. If there is, or will be, more of the clip, that is still to be saved.
    private mutating func reject(_ files: [URL], of id: String, message: String, now: Date) {
        entries[id]?.unplayable.formUnion(files.map(\.lastPathComponent))
        if entries[id]?.isUnplayable == false {
            queue.reopen(id)
        } else {
            queue.failed(id, .unreadable, message: message, now: now)
        }
    }

    /// Brings the clip's directory and manifest in line with what is known here, as far as possible at the moment.
    private mutating func archive(_ id: String, now: Date) {
        guard let entry = entries[id] else { return }
        let result = store.add(entry.backlog, to: entry.clip)
        entries[id]?.update(result)
        reload(now: now)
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

    /// When the first of the saved clips that could not be cleared away is due again.
    private var nextCleanup: Date? {
        entries.values.filter(\.isUnfinished).map { $0.retryAfter ?? .distantPast }.min()
    }

    /// Whether there is a clip that can be put in order right now, whatever else cannot be read.
    private var isResolvable: Bool {
        leftoverDirectory != nil && !isDeletedUnreadable
            && entries.contains { $0.value.isUnresolved && isReadable($0.key) }
    }

    /// If a manifest is back that could not be used so far, its clip gets the segments it names.
    private mutating func takeOverManifests(now: Date) {
        if entries.values.contains(where: \.isGuessed) { reload(now: now) }
        // This is no attempt to read what could not be read.
        if isResolvable { resolve(now: now, isRetry: false) }
    }

    /// Nothing of an earlier session is saved if the list of deleted segments cannot be read (any more).
    private mutating func checkDeleted(now: Date) {
        guard let directory = leftoverDirectory, !isDeletedUnreadable,
              entries.values.contains(where: \.isFromEarlierSession) else { return }
        let known = store.deleted
        try? readDeleted(for: directory)
        if isDeletedUnreadable || store.deleted != known { resolve(now: now, isRetry: false) }
    }

    /// Finds out whose the segments of an earlier session are, as far as the clips can be read. A clip that could not be cleared
    /// away is left alone until it is due, whatever the reason for this is, unless the user has asked for it.
    private mutating func resolve(now: Date, isRetry: Bool = true, isRequested: Bool = false) {
        let waiting = isRequested ? [] : Set(entries.filter { $0.value.isWaiting(at: now) }.keys)
        _ = try? store.adoptLooseFiles()
        let isListRead = leftoverDirectory.map { (try? readDeleted(for: $0)) != nil } ?? false
        let (clips, delay) = (store, backoff)
        clips.removeDeleted(except: waiting)
        for id in entries.keys where !waiting.contains(id) { entries[id]?.finish(in: clips, delay, now: now) }
        leftovers.removeAll { clips.deleted.contains($0.lastPathComponent) }
        reload(now: now)
        if let directory = leftoverDirectory, isListRead {
            // One by one, because archiving reads the clips again: one that could not be read before may turn up only then.
            // As long as it cannot be read, it stays unresolved.
            while let id = entries.filter({ $0.value.isUnresolved && isReadable($0.key) }).keys.min(),
                  let elsewhere = entries[id]?.resolve(in: directory, deleted: clips.deleted) {
                guard !elsewhere.isEmpty else { continue }
                leftovers.removeAll { elsewhere.contains($0.lastPathComponent) }
                archive(id, now: now)
            }
        }
        if !isInaccessible {
            accessRetry = AccessRetry()
        } else if isRetry || accessRetry.date == nil {
            accessRetry.failed(delay, now: now)
        }
        updateQueue()
        recoverLeftovers(now: now)
    }

    /// Makes a clip of the segments of an earlier session that belong to none, but only once that is certain.
    private mutating func recoverLeftovers(now: Date) {
        guard !leftovers.isEmpty, !isStoreUnreadable, unreadable.isEmpty, deletedList != .unreadable,
              !entries.values.contains(where: { $0.isUnresolved || $0.isOwnerUnknown }) else { return }
        let files = store.inRecordingOrder(leftovers)
        leftovers = []
        // Without the list, deleted segments may be among them.
        var entry = Entry(
            clip: store.newClip(store.recoveredMetadata(of: files.files), location: nil),
            isFromEarlierSession: true, isUnresolved: isDeletedUnreadable
        )
        entry.clip.hasKnownOrder = files.isCertain
        entry.add(files.files.map(ClipPart.file))
        _ = keep(entry, now: now)
    }

    /// Finds out which segments the user has deleted. While that is unknown, no clip can get one from elsewhere, and those of
    /// an earlier session are not saved, because they may have some.
    private mutating func readDeleted(for directory: URL) throws {
        do {
            let names = try tombstones(for: directory).names()
            store.deleted.formUnion(names.subtracting(wronglyDeleted.map(\.lastPathComponent)))
            deletedList = .read
        } catch {
            deletedList = error is SegmentTombstones.Damaged ? .damaged : .unreadable
            throw error
        }
    }

    private mutating func withdrawTombstones() {
        guard let directory = wronglyDeleted.first?.deletingLastPathComponent(),
              (try? tombstones(for: directory).withdraw(wronglyDeleted.map(\.lastPathComponent))) != nil else { return }
        wronglyDeleted = []
    }

    private mutating func approve(_ clips: [ProtectedClip], _ approve: (inout ExportQueue) -> Void) {
        approve(&queue)
        for clip in clips where clip.isUndeleted { setUndeleted(false, clip.id) }
    }

    private mutating func setUndeleted(_ isUndeleted: Bool, _ id: String) {
        entries[id]?.clip.isUndeleted = isUndeleted
        entries[id]?.isNoted = false
        note(id)
    }

    /// Lets the manifest know whether the user has tried to delete the clip, so that it is not saved by itself after a
    /// relaunch, either. A damaged manifest is left alone: it may be all that names some segments.
    private mutating func note(_ id: String) {
        guard let entry = entries[id], !entry.isNoted, !entry.isManifestLost else { return }
        let isNoted = (try? store.write(entry.clip)) != nil
        entries[id]?.isNoted = isNoted
    }

    /// The names of what a writer is still working on are on disk before anything of the clip goes. Afterwards nothing
    /// else would tell the next launch that the user does not want them. If they cannot be written, the clip stays as it is.
    private mutating func discard(_ clip: ProtectedClip) throws {
        let entry = entries[clip.id]
        let recordings = entry?.recordings ?? []
        let list = recordings.first.map { tombstones(for: $0.deletingLastPathComponent()) }
        try list?.add(recordings.map(\.lastPathComponent))
        wronglyDeleted.subtract(recordings)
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
            // The clip is still there, and waits for them. If the app is killed before the list says so, the next launch
            // counts them as missing.
            wronglyDeleted.formUnion(recordings)
            withdrawTombstones()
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
                setUndeleted(true, clip.id)
                firstError = firstError ?? error
            }
        }
        reload(now: now)
        recoverLeftovers(now: now)
        if let firstError { throw firstError }
    }

    private func tombstones(for directory: URL) -> SegmentTombstones {
        SegmentTombstones(loopDirectory: directory, fileSystem: store.fileSystem)
    }

    private func isReadable(_ id: String) -> Bool { !isStoreUnreadable && !unreadable.contains(id) }

    /// Reads the clips from disk again. One that cannot be read right now is not gone: it stays as it was known last, but
    /// without what the user has deleted.
    private mutating func reload(now: Date) {
        let (deleted, delay) = (store.deleted, backoff)
        for id in entries.keys { entries[id]?.delete(deleted) }
        if let listing = try? store.list() {
            isStoreUnreadable = false
            unreadable = Set(listing.unreadable)
            let found = Dictionary(uniqueKeysWithValues: listing.clips.map { ($0.id, $0) })
            for (id, entry) in entries where entry.isOutdated && isReadable(id) {
                if let clip = found[id] {
                    entries[id]?.replace(with: clip, isManifestLost: listing.unrecorded.contains(id))
                } else {
                    entries[id] = nil
                }
            }
            for id in entries.keys where isReadable(id) {
                let known = entries[id]
                entries[id]?.update(found: found[id], isManifestLost: listing.unrecorded.contains(id))
                // What was saved, or what the user said, was only about what there was without the manifest.
                if let known, entries[id]?.hasMore(than: known, except: deleted) == true { queue.reopen(id) }
                if found[id] == nil, entries[id]?.isOver(in: listing) == true { entries[id] = nil }
            }
            for clip in listing.clips where entries[clip.id] == nil {
                entries[clip.id] = Entry(found: clip, isManifestLost: listing.unrecorded.contains(clip.id))
            }
            for clip in listing.vacant where entries[clip.id] == nil { entries[clip.id] = Entry(vacant: clip, delay, now: now) }
        } else {
            isStoreUnreadable = true
        }
        updateQueue()
    }

    /// Before `recoverSegments(from:now:)` nobody knows where to look for anything, so it does not keep clips back yet.
    private mutating func updateQueue() {
        queue.update(
            entries.values.map(\.clip).sorted { ($0.startDate, $0.id) < ($1.startDate, $1.id) },
            retrying: Set(entries.filter(\.value.isRetrying).keys),
            unverified: leftoverDirectory == nil ? [] : Set(entries.filter {
                $0.value.isUnresolved || $0.value.isFromEarlierSession && isDeletedUnreadable
            }.keys)
        )
        // Otherwise it would never get the rest, and the user would delete that together with what cannot be played.
        for clip in queue.unreadable where entries[clip.id]?.isUnplayable == false { queue.reopen(clip.id) }
    }
}
