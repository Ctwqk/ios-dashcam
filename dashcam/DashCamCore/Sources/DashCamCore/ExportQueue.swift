import Foundation

/// Decides which protected clip is saved to Photos next, and what is still waiting and why.
///
/// The clips themselves are on disk (`ProtectedClipStore`), so everything here can be rebuilt after a relaunch.
/// Collision and manual clips are saved without asking, if they are complete. A clip that lacks segments would look like a
/// whole one in Photos, so that waits until the user chooses to save or discard it, and so does recovered footage. So does
/// any clip the user has tried to delete: that it failed is no reason to save it.
public struct ExportQueue: Equatable, Sendable {
    public enum Failure: Equatable, Sendable {
        /// Worth trying again on its own (no space for the merge, Photos busy ...).
        case retryable
        /// Only the user can fix it (Photos access is off): try again when they come back or ask for it.
        case needsUser
        /// The files cannot be played, so trying again will not help. They are kept until the user discards them.
        case unreadable
    }

    private struct Attempt: Equatable {
        var failure: Failure
        var count: Int
        var retryDate: Date
        var message: String
    }

    public private(set) var clips: [ProtectedClip] = []
    private var backoff: RetryBackoff
    private var open: Set<String> = []
    private var retrying: Set<String> = []
    private var unverified: Set<String> = []
    private var approved: Set<String> = []
    private var finished: Set<String> = []
    private var attempts: [String: Attempt] = [:]

    public init(backoff: RetryBackoff = RetryBackoff(base: 30, cap: 1800)) {
        self.backoff = backoff
    }

    // MARK: - Contents

    /// Replaces the list with what is on disk now. Those in `retrying` are not as they should be: `next(now:)` offers them,
    /// to be put in order instead of saved, whether or not the user has been asked about them. Those in `unverified` may have
    /// files in them that must not be saved, or lack some that are elsewhere, so they are kept back, whatever the user has
    /// said about them.
    public mutating func update(
        _ clips: [ProtectedClip], retrying: Set<String> = [], unverified: Set<String> = []
    ) {
        self.clips = clips
        self.retrying = retrying
        self.unverified = unverified
        let ids = Set(clips.map(\.id))
        open.formIntersection(ids)
        approved.formIntersection(ids)
        finished.formIntersection(ids)
        attempts = attempts.filter { ids.contains($0.key) }
    }

    /// Keeps a clip back while more footage is still being added to it.
    public mutating func hold(_ id: String) { open.insert(id) }
    public mutating func release(_ id: String) { open.remove(id) }

    /// The user wants the recovered footage in Photos.
    public mutating func approveRecovered() { approve(recovered) }

    /// The user wants what there is of the incomplete clips in Photos.
    public mutating func approveIncomplete() { approve(incomplete) }

    /// The user wants the complete clips in Photos that could not be deleted.
    public mutating func approveUndeleted() { approve(undeleted) }

    /// A clip of which nothing is here stays where it is: it would wait to be saved forever.
    private mutating func approve(_ clips: [ProtectedClip]) {
        for clip in clips where hasFootage(clip) {
            approved.insert(clip.id)
            attempts[clip.id] = nil
            if let index = self.clips.firstIndex(where: { $0.id == clip.id }) { self.clips[index].isUndeleted = false }
        }
    }

    // MARK: - State for the UI

    /// Clips that are going to Photos, including those that failed and will be tried again.
    public var waiting: [ProtectedClip] {
        clips.filter { !isFinished($0) && !isUnreadable($0) && !needsApproval($0) }
    }

    /// Footage from an earlier session the user has not decided about.
    public var recovered: [ProtectedClip] {
        clips.filter { !isFinished($0) && !isUnreadable($0) && needsApproval($0) && isRecovered($0) }
    }

    /// Collision and manual clips that lack segments, or may lack some, and the user has not decided about. Also footage
    /// from an earlier session of which nothing is left.
    public var incomplete: [ProtectedClip] { undecided.filter { !$0.isComplete || !hasFootage($0) } }

    /// Collision and manual clips that lack nothing, but that the user wanted to delete. That failed, and the user has not
    /// decided about them again.
    public var undeleted: [ProtectedClip] { undecided.filter { $0.isComplete && hasFootage($0) } }

    /// Those of the incomplete clips of which there is something to save.
    public var savableIncomplete: [ProtectedClip] { incomplete.filter(hasFootage) }

    public var unreadable: [ProtectedClip] {
        clips.filter { !isFinished($0) && isUnreadable($0) }
    }

    /// Waiting clips whose last attempt failed.
    public var failed: [ProtectedClip] {
        waiting.filter { attempts[$0.id] != nil }
    }

    /// Why the oldest failed clip is still waiting.
    public var waitingReason: String? {
        waiting.lazy.compactMap { attempts[$0.id]?.message }.first
    }

    // MARK: - Exporting

    /// The oldest clip that may be exported, or put in order, at `now`.
    public func next(now: Date) -> ProtectedClip? {
        candidates.first { clip in
            guard let attempt = attempts[clip.id] else { return true }
            return attempt.failure == .retryable && attempt.retryDate <= now
        }
    }

    /// When `next(now:)` will offer a failed clip again on its own.
    public var nextRetry: Date? {
        candidates.compactMap { clip in
            guard let attempt = attempts[clip.id], attempt.failure == .retryable else { return nil }
            return attempt.retryDate
        }.min()
    }

    public mutating func succeeded(_ id: String) {
        // Remembered until its files are gone: if deleting them fails, the clip must not be saved a second time.
        finished.insert(id)
        attempts[id] = nil
    }

    public mutating func failed(_ id: String, _ failure: Failure, message: String, now: Date) {
        let count = (attempts[id]?.count ?? 0) + 1
        attempts[id] = Attempt(
            failure: failure,
            count: count,
            retryDate: now.addingTimeInterval(backoff.delay(afterFailures: count)),
            message: message
        )
    }

    /// Forgets the failures of a clip because their cause is gone.
    public mutating func reset(_ id: String) { attempts[id] = nil }

    /// The clip was saved, but there is, or will be, more of it. What the user said was about what there was. If it still has
    /// to be put in order, that is tried again when it is due.
    public mutating func reopen(_ id: String) {
        if !retrying.contains(id) || attempts[id]?.failure != .retryable { attempts[id] = nil }
        approved.remove(id)
        finished.remove(id)
    }

    /// Offers every failed clip again right away (the app came to the foreground, or the user tapped Retry).
    /// Unreadable ones stay as they are.
    public mutating func retryNow() {
        for (id, attempt) in attempts where attempt.failure != .unreadable {
            attempts[id]?.failure = .retryable
            attempts[id]?.retryDate = .distantPast
        }
    }

    // MARK: - Private

    /// Clips there is something to do for without asking the user (again).
    private var candidates: [ProtectedClip] {
        clips.filter {
            guard !isFinished($0), !isUnreadable($0), !open.contains($0.id) else { return false }
            if retrying.contains($0.id) { return true }
            return !$0.files.isEmpty && !needsApproval($0) && !unverified.contains($0.id)
        }
    }

    private var undecided: [ProtectedClip] {
        clips.filter { !isFinished($0) && !isUnreadable($0) && needsApproval($0) && !isRecovered($0) }
    }

    private func isFinished(_ clip: ProtectedClip) -> Bool { finished.contains(clip.id) }
    private func isUnreadable(_ clip: ProtectedClip) -> Bool { attempts[clip.id]?.failure == .unreadable }
    private func isRecovered(_ clip: ProtectedClip) -> Bool { clip.trigger == .recovered && hasFootage(clip) }
    /// Whether there is a file to save, or one that only has to be moved first. A manifest that still has to be written is
    /// no reason to offer the user a clip without either.
    private func hasFootage(_ clip: ProtectedClip) -> Bool { !clip.files.isEmpty || !clip.pendingFiles.isEmpty }
    private func needsApproval(_ clip: ProtectedClip) -> Bool {
        // Whatever was said about saving the clip before is void.
        if clip.isUndeleted { return true }
        guard !approved.contains(clip.id) || !hasFootage(clip) else { return false }
        if clip.trigger == .recovered { return true }
        return !clip.isComplete && !open.contains(clip.id) && !retrying.contains(clip.id)
    }
}
