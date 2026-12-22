import Foundation

/// Where a clip was recorded. A Codable stand-in for CLLocation, which DashCamCore does not import.
public struct ClipLocation: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var horizontalAccuracy: Double
    public var verticalAccuracy: Double
    public var timestamp: Date

    public init(
        latitude: Double,
        longitude: Double,
        altitude: Double,
        horizontalAccuracy: Double,
        verticalAccuracy: Double,
        timestamp: Date
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.verticalAccuracy = verticalAccuracy
        self.timestamp = timestamp
    }
}

/// Footage that left the rolling loop and stays on disk until it is in Photos or the user discards it.
public struct ProtectedClip: Identifiable, Equatable, Sendable {
    /// Name of the clip's directory; unique and stable across launches.
    public let id: String
    public let directory: URL
    public let trigger: ClipMetadata.Trigger
    public let startDate: Date
    public let location: ClipLocation?
    /// Segment files that are here, in playback order.
    public internal(set) var files: [URL]
    /// Names of all segments that belong to the clip, in playback order: here, pending, awaited, missing or saved already.
    public internal(set) var expectedFiles: [String]
    /// Whether `expectedFiles` is known to be in playback order. If not, the segments must not be merged.
    public internal(set) var hasKnownOrder: Bool
    /// Expected segments that are still in the loop's directory, because they could not be moved so far.
    public internal(set) var pendingFiles: [String]
    /// Expected segments whose writer has not said (yet) that the file is complete. After a relaunch no writer ever will.
    /// What it left behind may be playable, and is moved here like the others, but the end is missing. So the segment stays
    /// in this list, and the clip never counts as complete.
    public internal(set) var awaitedFiles: [String]
    /// Expected segments that are gone for good. Never forgotten, so that the rest does not pass for the whole clip.
    public internal(set) var missingFiles: [String]
    /// Segments that are in Photos already.
    public internal(set) var savedFiles: [String]
    /// Whether `expectedFiles` is known to be the full list. It is not while the clip is being put together, nor if the
    /// app was killed before that was finished or the manifest is lost.
    public internal(set) var isSealed: Bool
    /// Whether the user wanted to delete the clip, but it is still here because that failed. It may be deleted at the second
    /// attempt, or saved if the user says so, but never by itself. Late segments still belong to it.
    public internal(set) var isUndeleted: Bool

    /// Whether nothing is missing. Only such a clip may be saved without asking the user.
    public var isComplete: Bool { isSealed && hasEverything }

    var hasEverything: Bool { !isWaiting && missingFiles.isEmpty }

    /// Whether more footage may still come.
    var isWaiting: Bool { !pendingFiles.isEmpty || !awaitedFiles.isEmpty }

    /// Segments that belong to the clip, but are not here (yet), so nobody has looked at them.
    var filesElsewhere: [String] { (pendingFiles + awaitedFiles).filter { !isHere($0) } }

    /// Whether segments belong to it that `known` does not name, and that are neither saved nor deleted.
    func namesMore(than known: ProtectedClip, except deleted: Set<String>) -> Bool {
        expectedFiles.contains {
            !known.expectedFiles.contains($0) && !savedFiles.contains($0) && !deleted.contains($0)
        }
    }

    /// Whether there is footage in it, or some may still come, or the user has to be told that some is gone.
    var isWorthKeeping: Bool { !files.isEmpty || isWaiting || !missingFiles.isEmpty }

    public init(
        id: String,
        directory: URL,
        trigger: ClipMetadata.Trigger,
        startDate: Date,
        location: ClipLocation?,
        files: [URL],
        expectedFiles: [String]? = nil,
        hasKnownOrder: Bool = true,
        pendingFiles: [String] = [],
        awaitedFiles: [String] = [],
        missingFiles: [String] = [],
        savedFiles: [String] = [],
        isSealed: Bool = true,
        isUndeleted: Bool = false
    ) {
        self.id = id
        self.directory = directory
        self.trigger = trigger
        self.startDate = startDate
        self.location = location
        self.files = files
        self.expectedFiles = expectedFiles ?? files.map(\.lastPathComponent) + pendingFiles
        self.hasKnownOrder = hasKnownOrder
        self.pendingFiles = pendingFiles
        self.awaitedFiles = awaitedFiles
        self.missingFiles = missingFiles
        self.savedFiles = savedFiles
        self.isSealed = isSealed
        self.isUndeleted = isUndeleted
    }

    /// When the recording of one of its files began, as far as its name tells.
    public func startDate(of file: URL) -> Date {
        SegmentNaming.parseSegmentFilename(file.lastPathComponent)?.startTime ?? startDate
    }

    // MARK: - Segments

    /// The segment belongs to the clip, and is to be moved here. One that is listed already keeps its place.
    mutating func expect(_ name: String) {
        list(name)
        if !pendingFiles.contains(name), !isHere(name) { pendingFiles.append(name) }
    }

    /// The segment belongs to the clip, but its writer is not done with it.
    mutating func awaitWriter(of name: String) {
        list(name)
        if !awaitedFiles.contains(name) { awaitedFiles.append(name) }
    }

    /// The writer of the segment says that the file is complete.
    mutating func confirm(_ name: String) {
        awaitedFiles.removeAll { $0 == name }
    }

    /// The segment belongs to the clip, but there will never be a file.
    mutating func miss(_ name: String) {
        confirm(name)
        list(name)
        guard !isHere(name), !savedFiles.contains(name) else { return }
        pendingFiles.removeAll { $0 == name }
        missingFiles.append(name)
    }

    /// The user has deleted the segment, whether or not there still is a file. Without it, the clip is incomplete. Recovered
    /// footage is not: it is only what was left.
    mutating func delete(_ name: String) {
        files.removeAll { $0.lastPathComponent == name }
        guard trigger == .recovered else { return miss(name) }
        missingFiles.removeAll { $0 == name }
        forget(name)
    }

    /// Nothing was recorded into the segment, so nothing is missing without it.
    mutating func forget(_ name: String) {
        confirm(name)
        guard !isHere(name), !savedFiles.contains(name), !missingFiles.contains(name) else { return }
        pendingFiles.removeAll { $0 == name }
        expectedFiles.removeAll { $0 == name }
    }

    /// The files are in Photos, and can be deleted. If that was all there is, `accepted` is settled as well: missing segments
    /// the user knew about when saving the rest.
    mutating func markSaved(_ saved: [URL], accepting accepted: [String] = []) {
        files.removeAll(where: saved.contains)
        let names = saved.map(\.lastPathComponent)
        awaitedFiles.removeAll(where: names.contains)
        missingFiles.removeAll(where: names.contains)
        savedFiles += names.filter { !savedFiles.contains($0) }
        guard files.isEmpty, !isWaiting else { return }
        let settled = missingFiles.filter(accepted.contains)
        missingFiles.removeAll(where: settled.contains)
        expectedFiles.removeAll(where: settled.contains)
    }

    /// Files were found that nobody knew of, so nobody knows whether that is all, either. Unless the names tell, their place
    /// is unknown as well.
    mutating func adopt(_ names: [String]) {
        let strangers = names.filter { !expectedFiles.contains($0) }
        guard !strangers.isEmpty else { return }
        isSealed = false
        expectedFiles += strangers
        if let order = SegmentNaming.recordingOrder(of: expectedFiles) {
            expectedFiles = order
        } else if expectedFiles.count > 1 {
            hasKnownOrder = false
        }
    }

    /// Takes over what was found in the directory. One that was expected there but is neither found nor known to be saved
    /// has gone missing.
    mutating func update(found: [URL]) {
        let found = found.filter { !savedFiles.contains($0.lastPathComponent) }
        adopt(found.map(\.lastPathComponent))
        files = expectedFiles.compactMap { name in found.first { $0.lastPathComponent == name } }
        let names = Set(files.map(\.lastPathComponent))
        pendingFiles.removeAll(where: names.contains)
        missingFiles.removeAll(where: names.contains)
        let accountedFor = names.union(pendingFiles).union(awaitedFiles).union(missingFiles).union(savedFiles)
        missingFiles += expectedFiles.filter { !accountedFor.contains($0) }
    }

    /// So far nothing was known but what is in the directory. Now there is a manifest after all, and `recorded` is the clip
    /// as it says. Whatever only the manifest knows is taken over; what has become of the files since then is known here.
    mutating func complete(from recorded: ProtectedClip) {
        let known = self
        self = recorded
        isUndeleted = known.isUndeleted || recorded.isUndeleted
        savedFiles += known.savedFiles.filter { !savedFiles.contains($0) }
        pendingFiles.removeAll(where: savedFiles.contains)
        awaitedFiles.removeAll(where: savedFiles.contains)
        missingFiles.removeAll(where: savedFiles.contains)
        adopt(known.expectedFiles)
        update(found: files)
    }

    private mutating func list(_ name: String) {
        if !expectedFiles.contains(name) { expectedFiles.append(name) }
        missingFiles.removeAll { $0 == name }
    }

    private func isHere(_ name: String) -> Bool { files.contains { $0.lastPathComponent == name } }
}

/// A segment that belongs to a clip, when it is handed over to `ProtectedFootage`.
public enum ClipPart: Equatable, Sendable {
    /// Finished, and still in the loop's directory.
    case file(URL)
    /// Still being recorded or finished by the writer, into this file. It is reported as something else later.
    case awaited(URL)
    /// Its writer failed: there is no file.
    case lost(String)
    /// It ended before anything was recorded into it.
    case empty(String)

    var filename: String {
        switch self {
        case .file(let file), .awaited(let file): return file.lastPathComponent
        case .lost(let name), .empty(let name): return name
        }
    }
}
