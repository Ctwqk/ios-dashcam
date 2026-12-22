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
        /// Whether the user has decided about the clip, or it was saved, since its manifest was lost.
        var isSettled = false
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

        /// Whether a part of it is saved, and its manifest is back since it was `known`, and names segments nobody knew of
        /// then. The manifest that is written because a part was saved does not.
        func hasMore(than known: Entry, except deleted: Set<String>) -> Bool {
            known.isGuessed && !isGuessed && !clip.savedFiles.isEmpty && clip.expectedFiles.contains {
                !known.clip.expectedFiles.contains($0) && !clip.savedFiles.contains($0) && !deleted.contains($0)
            }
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
            if !isManifestLost { isSettled = false }
        }

        /// Its manifest is back, and may name segments elsewhere, or deleted ones. Nothing there is nobody's, and the clip is
        /// not saved, before they have been looked for.
        private mutating func complete(from found: ProtectedClip) {
            clip.complete(from: found)
            if clip != found { isRecorded = false }
            isUnresolved = true
            isGuessed = false
            isManifestLost = false
            isSettled = false
        }
    }
}
