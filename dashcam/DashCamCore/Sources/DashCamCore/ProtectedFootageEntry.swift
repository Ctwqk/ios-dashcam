import Foundation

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
        /// Whether something of the clip was saved, but that is not on disk yet. It is tried again.
        var isUnfinished = false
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

        /// Whether there is nothing left to do for the clip, if it has no footage on disk any more. Without a manifest that says
        /// so (`isRecorded`), segments elsewhere may still turn out to be its, until its directory is gone as well.
        func isOver(isRecorded: Bool) -> Bool {
            !isOpen && !clip.isWorthKeeping && (isRecorded || !isOwnerUnknown || !isUnfinished)
        }

        /// Whether a part of it is saved, and its manifest is back since it was `known`, and names segments nobody knew of
        /// then. The manifest that is written because a part was saved does not.
        func hasMore(than known: Entry, except deleted: Set<String>) -> Bool {
            known.isGuessed && !isGuessed && !clip.savedFiles.isEmpty && clip.namesMore(than: known.clip, except: deleted)
        }

        /// `removal` is what became of deleting the saved files from the store. If that failed, there may be no usable
        /// manifest yet, so segments elsewhere may still be the clip's.
        mutating func settle(_ removal: Result<Void, Error>) {
            if case .success = removal { isSettled = true } else { isSettled = false }
            isUnfinished = !isSettled
        }

        /// Tries again to get on disk what was saved, unless its manifest is back by now.
        mutating func finish(in store: ProtectedClipStore) {
            guard isUnfinished else { return }
            let saved = clip.savedFiles.map { clip.directory.appendingPathComponent($0) }
            settle(Result { try store.remove(saved, from: clip, isGuessed: isGuessed) })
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

        /// Forgets what was read before the list of deleted segments, but not what the user has said.
        mutating func replace(with found: ProtectedClip, isManifestLost: Bool) {
            let isUndeleted = clip.isUndeleted || found.isUndeleted
            clip = found
            clip.isUndeleted = isUndeleted
            isOutdated = false
            isGuessed = isManifestLost
            self.isManifestLost = isManifestLost
            if !isManifestLost { isUnfinished = false }
        }

        /// `found` is the clip as it is on disk, or `nil` if there is no footage in its directory.
        mutating func update(found: ProtectedClip?, isManifestLost: Bool) {
            if isGuessed, !isManifestLost, let found { return complete(from: found) }
            clip.update(found: found?.files ?? [])
            // Without it, the next launch could not tell whether the clip is complete.
            if isManifestLost, clip.isSealed || isOpen { isRecorded = false }
            // Only a manifest that makes sense again proves that this is over.
            guard found != nil else { return }
            self.isManifestLost = isManifestLost
            if !isManifestLost { (isSettled, isUnfinished) = (false, false) }
        }

        /// Its manifest is back, and may name segments elsewhere, or deleted ones. Nothing there is nobody's, and the clip is
        /// not saved, before they have been looked for.
        private mutating func complete(from found: ProtectedClip) {
            clip.complete(from: found)
            if clip != found { isRecorded = false }
            isUnresolved = true
            isGuessed = false
            isManifestLost = false
            (isSettled, isUnfinished) = (false, false)
        }
    }
}

extension ProtectedFootage.Entry {
    /// A clip of an earlier session, as it was found on disk.
    init(found clip: ProtectedClip, isManifestLost: Bool) {
        self.init(
            clip: clip, isFromEarlierSession: true, isUnresolved: true, isGuessed: isManifestLost, isManifestLost: isManifestLost
        )
    }
}
