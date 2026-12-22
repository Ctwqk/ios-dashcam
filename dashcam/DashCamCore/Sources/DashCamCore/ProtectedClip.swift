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
    /// Names of all segments that belong to the clip, in playback order: here, pending, missing or saved already.
    public internal(set) var expectedFiles: [String]
    /// Expected segments that are not here yet: still being recorded, or they could not be moved so far.
    public internal(set) var pendingFiles: [String]
    /// Expected segments that are gone for good. Never forgotten, so that the rest does not pass for the whole clip.
    public internal(set) var missingFiles: [String]
    /// Segments that are in Photos already.
    public internal(set) var savedFiles: [String]
    /// Whether `expectedFiles` is known to be the full list. It is not while the clip is being put together, nor if the
    /// app was killed before that was finished or the manifest is lost.
    public internal(set) var isSealed: Bool

    /// Whether nothing is missing. Only such a clip may be saved without asking the user.
    public var isComplete: Bool { isSealed && pendingFiles.isEmpty && missingFiles.isEmpty }

    /// Whether there is footage in it, or some may still come.
    var isWorthKeeping: Bool { !files.isEmpty || !pendingFiles.isEmpty }

    public init(
        id: String,
        directory: URL,
        trigger: ClipMetadata.Trigger,
        startDate: Date,
        location: ClipLocation?,
        files: [URL],
        expectedFiles: [String]? = nil,
        pendingFiles: [String] = [],
        missingFiles: [String] = [],
        savedFiles: [String] = [],
        isSealed: Bool = true
    ) {
        self.id = id
        self.directory = directory
        self.trigger = trigger
        self.startDate = startDate
        self.location = location
        self.files = files
        self.expectedFiles = expectedFiles ?? files.map(\.lastPathComponent) + pendingFiles
        self.pendingFiles = pendingFiles
        self.missingFiles = missingFiles
        self.savedFiles = savedFiles
        self.isSealed = isSealed
    }

    // MARK: - Segments

    /// The segment belongs to the clip, and is on its way. One that is listed already keeps its place.
    mutating func expect(_ name: String) {
        if !expectedFiles.contains(name) { expectedFiles.append(name) }
        missingFiles.removeAll { $0 == name }
        if !pendingFiles.contains(name), !files.contains(where: { $0.lastPathComponent == name }) { pendingFiles.append(name) }
    }

    /// The segment belongs to the clip, but there will never be a file.
    mutating func miss(_ name: String) {
        expect(name)
        guard pendingFiles.contains(name) else { return }
        pendingFiles.removeAll { $0 == name }
        missingFiles.append(name)
    }

    /// Nothing was recorded into the segment, so nothing is missing without it.
    mutating func forget(_ name: String) {
        guard pendingFiles.contains(name) else { return }
        pendingFiles.removeAll { $0 == name }
        expectedFiles.removeAll { $0 == name }
    }

    /// The files are in Photos, and can be deleted.
    mutating func markSaved(_ saved: [URL]) {
        files.removeAll(where: saved.contains)
        savedFiles += saved.map(\.lastPathComponent).filter { !savedFiles.contains($0) }
    }

    /// Takes over what was found in the directory. Files that were not expected come last. One that was expected there
    /// but is neither found nor known to be saved has gone missing.
    mutating func update(found: [URL]) {
        let found = found.filter { !savedFiles.contains($0.lastPathComponent) }
        let listed = expectedFiles.compactMap { name in found.first { $0.lastPathComponent == name } }
        files = listed + found.filter { !listed.contains($0) }
        let names = Set(files.map(\.lastPathComponent))
        expectedFiles += files.map(\.lastPathComponent).filter { !expectedFiles.contains($0) }
        pendingFiles.removeAll(where: names.contains)
        missingFiles.removeAll(where: names.contains)
        let accountedFor = names.union(pendingFiles).union(missingFiles).union(savedFiles)
        missingFiles += expectedFiles.filter { !accountedFor.contains($0) }
    }
}

/// A segment that belongs to a clip, when it is handed over to `ProtectedFootage`.
public enum ClipPart: Equatable, Sendable {
    /// Finished, and still in the loop's directory.
    case file(URL)
    /// Still being recorded or finished by the writer. It is reported as something else later.
    case awaited(String)
    /// Its writer failed: there is no file.
    case lost(String)
    /// It ended before anything was recorded into it.
    case empty(String)
}
