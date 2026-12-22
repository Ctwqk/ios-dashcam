import Foundation
import DashCamCore

/// Footage outside the loop that still needs the app or the user to do something. Empty when all is in Photos.
struct FootageStatus: Equatable {
    /// Collision and manual clips not in Photos yet, including failed ones.
    var waitingClips = 0
    var isExporting = false
    /// Why the last attempt failed, while a failed clip is waiting.
    var waitingReason: String?
    /// Collision and manual clips of which segments are missing, or may be; the user decides whether to save the rest.
    var incompleteClips = 0
    /// Those of them of which nothing is here, so that there is nothing to save, only something to delete or to wait for.
    var emptyClips = 0
    /// Segments left behind by an earlier session; the user decides whether to save them.
    var recoveredSegments = 0
    /// Segments that cannot be played.
    var unreadableSegments = 0
    /// Whether there may be more, but it cannot be read at the moment.
    var isInaccessible = false
    /// Whether there still is footage the user wanted to delete, because that failed.
    var hasUndeletedFootage = false
    /// Collision and manual clips among it that lack nothing; the user decides whether to delete or to save them.
    var undeletedClips = 0
}

/// What an attempt to save a clip led to.
struct ExportReport {
    let trigger: ClipMetadata.Trigger
    /// 0 if it failed. The reason is then part of `FootageStatus`, which does not disappear by itself.
    let savedSegments: Int
    /// Whether what is in Photos is less than what was, or should have been, recorded.
    let isPartial: Bool

    /// What to tell the user. Never says just "saved" if that is not all.
    var message: String? {
        guard savedSegments > 0 else { return nil }
        let format: String
        if isPartial {
            format = NSLocalizedString("status.savedPartly %lld", comment: "")
        } else if trigger == .collision {
            format = NSLocalizedString("status.collisionSavedCount %lld", comment: "")
        } else {
            format = NSLocalizedString("status.savedCount %lld", comment: "")
        }
        return String(format: format, savedSegments)
    }
}
