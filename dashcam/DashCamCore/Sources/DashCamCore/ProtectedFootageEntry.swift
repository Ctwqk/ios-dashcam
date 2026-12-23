import Foundation

extension ProtectedFootage {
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
}

extension ProtectedFootage {
    public enum Condition: Equatable, Sendable {
        /// Nothing is missing (so far, if the clip is still open).
        case complete
        /// Something could not be moved or written, and will be tried again.
        case retrying
        /// Segments are missing, and only a late one could change that.
        case incomplete
    }

    /// When to look again at what could not be read or written.
    struct AccessRetry: Sendable {
        private var failures = 0
        private(set) var date: Date?

        func isDue(at now: Date) -> Bool { date.map { $0 <= now } ?? true }

        mutating func failed(_ backoff: RetryBackoff, now: Date) {
            failures += 1
            date = now.addingTimeInterval(backoff.delay(afterFailures: failures))
        }
    }

    /// What `ProtectedFootage` knows about one clip.
    struct Entry: Sendable {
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
        /// Whether its footage is from an earlier session, so that segments the user had deleted may be among it.
        var isFromEarlierSession = false
        /// Whether it is from an earlier session, and has not been put in order since: while its directory and the list of
        /// deleted segments could both be read. Segments of it may be elsewhere, and deleted ones may be in it.
        var isUnresolved = false
        /// Whether it was read before it was known that some of its files are deleted, and could not be read again since.
        var isOutdated = false
        /// Whether its manifest never could be used so far, so that nothing is known but what is in its directory.
        var isGuessed = false
        /// Whether its manifest was lost or damaged when it was read last.
        var isManifestLost = false
        /// Whether what there was of the clip is saved since its manifest was lost, and that is on disk: there is a manifest
        /// again, or the clip's directory is gone.
        var isSettled = false
        /// Whether something of the clip was saved, but that is not on disk yet, or files that are saved are still there, or its
        /// directory is all that is left of it. It is tried again to put that right.
        var isUnfinished = false
        /// When that is tried again without the user asking for it. Each clip has its own delay, whatever happens to others: its
        /// manifest may only be out of reach for a while, and must not be replaced by a guess before that.
        private(set) var cleanup = AccessRetry()
        var retryAfter: Date? { cleanup.date }
        /// Whether the manifest knows if the user has tried to delete the clip.
        var isNoted = true
        /// The names of those of its files that turned out not to be playable.
        var unplayable: Set<String> = []

        /// Whether segments elsewhere may be its without anybody knowing.
        var isOwnerUnknown: Bool { isManifestLost && !isSettled }

        var isRetrying: Bool { !backlog.isEmpty || !isRecorded }

        var condition: Condition {
            if isRetrying { return .retrying }
            return clip.hasEverything && (isOpen || clip.isSealed) ? .complete : .incomplete
        }

        /// Whether nothing of the clip can be played, as far as it is not saved or missing. That is only certain if all its
        /// segments are here, and none has joined them since they were looked at.
        var isUnplayable: Bool {
            backlog.isEmpty && clip.filesElsewhere.isEmpty
                && clip.files.allSatisfy { unplayable.contains($0.lastPathComponent) }
        }

        /// Returns whether there is nothing left to do for the clip, which has no footage on disk any more. Without a manifest
        /// that says so, segments elsewhere may still turn out to be its, until its directory is gone as well. Even if they
        /// cannot, the next launch could not tell what an empty directory was for.
        ///
        /// With such a manifest nothing is saved twice, and no segment elsewhere is the clip's. But files that are saved may
        /// still be in `store`, because they could not be deleted. They are no footage any more, but they take its space, so
        /// the clip is not over before they are gone.
        mutating func conclude(in listing: ProtectedClipStore.Listing, _ store: ProtectedClipStore) -> Bool {
            guard !isOpen, !clip.isWorthKeeping else { return false }
            if !isUnfinished { return true }
            guard listing.finished.contains(clip.id) else {
                return !isOwnerUnknown && !listing.vacant.contains { $0.id == clip.id }
            }
            (isGuessed, isManifestLost, isSettled) = (false, false, true)
            return !store.holdsSavedFiles(of: clip)
        }

        /// Whether a part of it is saved, and its manifest is back since it was `known`, and names segments nobody knew of
        /// then. The manifest that is written because a part was saved does not.
        func hasMore(than known: Entry, except deleted: Set<String>) -> Bool {
            known.isGuessed && !isGuessed && !clip.savedFiles.isEmpty && clip.namesMore(than: known.clip, except: deleted)
        }

        /// `removal` is what became of deleting the saved files from the store. If that failed, there may be no usable
        /// manifest yet, so segments elsewhere may still be the clip's. Trying before `retryAfter` does not postpone that.
        mutating func settle(_ removal: Result<Void, Error>, _ backoff: RetryBackoff, now: Date) {
            // Then nothing that is saved is left in the clip's directory, either.
            if case .success = removal { return (isSettled, isUnfinished, cleanup) = (true, false, AccessRetry()) }
            (isSettled, isUnfinished) = (false, true)
            if cleanup.isDue(at: now) { cleanup.failed(backoff, now: now) }
        }

        /// What is on disk about the clip makes sense (again), so that is no longer what is unfinished. But files that are saved
        /// may still be in `store`, whatever else there is of the clip, because they could not be deleted. Then it stays
        /// unfinished, and due when it was, until they are gone.
        private mutating func settle(_ isSettled: Bool, in store: ProtectedClipStore) {
            self.isSettled = isSettled
            if isUnfinished, store.holdsSavedFiles(of: clip) { return }
            (isUnfinished, cleanup) = (false, AccessRetry())
        }

        /// Whether it has to be left as it is for now, unless the user asks for another attempt.
        func isWaiting(at now: Date) -> Bool { isUnfinished && !cleanup.isDue(at: now) }

        /// Whether nothing at all is known of the clip.
        private var isVacant: Bool { isUnfinished && clip.expectedFiles.isEmpty }

        /// Tries again to get on disk what was saved, unless its manifest is back by now.
        mutating func finish(in store: ProtectedClipStore, _ backoff: RetryBackoff, now: () -> Date) {
            guard isUnfinished else { return }
            let saved = clip.savedFiles.map { clip.directory.appendingPathComponent($0) }
            let removal = Result {
                if isVacant { try store.removeVacant(clip) } else { try store.remove(saved, from: clip, isGuessed: isGuessed) }
            }
            settle(removal, backoff, now: now())
        }

        /// No more footage is being added.
        mutating func close() { (isOpen, clip.isSealed) = (false, true) }

        /// What became of an attempt to bring the clip's directory in line with this.
        mutating func update(_ result: ProtectedClipStore.ProtectResult) {
            (clip, backlog, isRecorded) = (result.clip, result.unmoved, result.isRecorded)
            if isRecorded { isNoted = true }
        }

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

        /// The user has deleted these, whatever was known of the clip before the list could be read.
        mutating func delete(_ names: Set<String>) {
            for name in clip.files.map(\.lastPathComponent) where names.contains(name) {
                clip.delete(name)
                // Unless something is known here that the manifest does not say, that is better read again.
                if isUnresolved, !isRetrying { isOutdated = true }
            }
        }

        /// Puts what is still in the loop's `directory` on the backlog. Returns the names of all that is not here.
        mutating func resolve(in directory: URL, deleted: Set<String>) -> [String] {
            isUnresolved = false
            // Nobody is writing an awaited one any more. What there is of it is moved, but that does not complete it.
            let here = Set(clip.files.map(\.lastPathComponent))
            let elsewhere = clip.expectedFiles.filter {
                clip.pendingFiles.contains($0) || clip.awaitedFiles.contains($0) && !here.contains($0)
            }
            guard !elsewhere.isEmpty else { return [] }
            // What the user has deleted is never moved. The clip lacks it, as if the file were gone already.
            for name in elsewhere where deleted.contains(name) { clip.delete(name) }
            backlog = elsewhere.filter { !deleted.contains($0) }.map(directory.appendingPathComponent)
            return elsewhere
        }

        /// Forgets what was read before the list of deleted segments, but not what the user has said.
        mutating func replace(with found: ProtectedClip, isManifestLost: Bool, in store: ProtectedClipStore) {
            let isUndeleted = clip.isUndeleted || found.isUndeleted
            clip = found
            clip.isUndeleted = isUndeleted
            isOutdated = false
            isGuessed = isManifestLost
            self.isManifestLost = isManifestLost
            if !isManifestLost { settle(isSettled, in: store) }
        }

        /// `found` is the clip as it is on disk, or `nil` if there is no footage in its directory.
        mutating func update(found: ProtectedClip?, isManifestLost: Bool, in store: ProtectedClipStore) {
            if isGuessed, !isManifestLost, let found { return complete(from: found, in: store) }
            // There is something of it after all, so the user can decide about that.
            if isVacant, found != nil { settle(false, in: store) }
            clip.update(found: found?.files ?? [])
            // Without it, the next launch could not tell whether the clip is complete.
            if isManifestLost, clip.isSealed || isOpen { isRecorded = false }
            // Only a manifest that makes sense again proves that this is over.
            guard found != nil else { return }
            self.isManifestLost = isManifestLost
            if !isManifestLost { settle(false, in: store) }
        }

        /// Its manifest is back, and may name segments elsewhere, or deleted ones. Nothing there is nobody's, and the clip is
        /// not saved, before they have been looked for.
        private mutating func complete(from found: ProtectedClip, in store: ProtectedClipStore) {
            clip.complete(from: found)
            if clip != found { isRecorded = false }
            isUnresolved = true
            isGuessed = false
            isManifestLost = false
            settle(false, in: store)
        }
    }
}

extension ProtectedClipStore {
    /// Whether files of `clip` that are saved are still in its directory. If that cannot be told, they may be.
    func holdsSavedFiles(of clip: ProtectedClip) -> Bool {
        clip.savedFiles.contains { (try? fileSystem.exists(clip.directory.appendingPathComponent($0))) != false }
    }
}

extension ProtectedFootage.Entry {
    /// A clip of an earlier session, as it was found on disk.
    init(found clip: ProtectedClip, isManifestLost: Bool) {
        self.init(
            clip: clip, isFromEarlierSession: true, isUnresolved: true, isGuessed: isManifestLost, isManifestLost: isManifestLost
        )
    }

    /// One of which only the directory is left. Its manifest may still come back. The store has just tried in vain to remove the
    /// directory, so the next attempt has to wait like after any other failure.
    init(vacant clip: ProtectedClip, _ backoff: RetryBackoff, now: Date) {
        self.init(found: clip, isManifestLost: true)
        isUnfinished = true
        cleanup.failed(backoff, now: now)
    }
}
