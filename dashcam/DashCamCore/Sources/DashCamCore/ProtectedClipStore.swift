import Foundation

/// The on-disk home of protected footage: one directory per clip, holding its segment files and a small manifest.
///
/// Protecting is a rename on the same volume, so it needs no space for the footage and takes effect at once. The manifest
/// comes first: it lists every segment that belongs to the clip *before* any of them is moved, and nothing is moved if it
/// cannot be written. A crash at any point therefore leaves each file either here or in the loop's directory, and a
/// clip that lacks some of its segments cannot be taken for a whole one at the next launch.
///
/// A clip whose manifest is lost is still found, but nobody can tell whether it is complete (`ProtectedClip.isSealed`). A
/// damaged manifest is found even if no segment has been moved yet, because there must be some that belong to it. So is a
/// directory with neither manifest nor footage that cannot be removed: what was in it may have named others.
///
/// Nothing in here deletes footage except `remove(_:from:)` (which `prepare()` finishes if need be), `discard(_:)` and
/// `removeDeleted()`.
/// A directory that cannot be read is an error, never an empty one: what is in it is unknown, so it must not be treated as
/// finished.
public struct ProtectedClipStore: Sendable {
    public struct ProtectResult: Equatable, Sendable {
        /// The clip as it is now, including segments that are pending or turned out to be missing.
        public var clip: ProtectedClip
        /// Files that are still at their old location, and worth another try.
        public var unmoved: [URL]
        /// Whether the manifest says the same as `clip`.
        public var isRecorded: Bool
    }

    public struct Listing: Equatable, Sendable {
        /// Oldest footage first.
        public var clips: [ProtectedClip]
        /// What could not be read just now, and is or may be the directory of a clip.
        public var unreadable: [String]
        /// Those of `clips` that have no usable manifest. Nobody knows which segments elsewhere belong to them, and only
        /// `ProtectedClip.hasKnownOrder` tells whether their files are in the order they were recorded in.
        public var unrecorded: [String]
        /// Those not among `clips` because a usable manifest says that nothing is left to save.
        public var finished: [String] = []
        /// Those not among `clips` because nothing is left of them but a directory that could not be removed. There is no
        /// manifest that says what else belongs to them.
        public var vacant: [ProtectedClip] = []
    }

    private struct Manifest: Codable {
        var trigger: ClipMetadata.Trigger
        var startDate: Date
        var location: ClipLocation?
        /// All file names in playback order, including the pending, the awaited and the missing ones.
        var files: [String]
        /// Whether that order is certain. Not in manifests written by older versions, which got it from the recorder.
        var ordered: Bool?
        var pending: [String]?
        /// Those that no writer has confirmed. Older versions put them under `pending`, together with finished ones.
        var awaited: [String]?
        var missing: [String]?
        var saved: [String]?
        /// Whether `files` is the full list. Not in manifests written by older versions, which did not know.
        var sealed: Bool?
        /// Whether the user has tried to delete the clip. Not in manifests written by older versions.
        var undeleted: Bool?

        /// The segments it does not know the fate of.
        var unsettled: Set<String> {
            Set(files).union(pending ?? []).union(awaited ?? []).subtracting(missing ?? []).subtracting(saved ?? [])
        }
    }

    private enum Record {
        /// There is no manifest.
        case none
        /// There is one, but it makes no sense.
        case damaged
        case manifest(Manifest)

        var manifest: Manifest? {
            if case .manifest(let manifest) = self { return manifest }
            return nil
        }
    }

    static let manifestName = "clip.json"
    /// Of the hidden name of a manifest while its directory is being removed.
    private static let asideSuffix = ".\(manifestName)"
    private static let videoExtensions: Set<String> = [SegmentNaming.segmentExtension, SegmentNaming.clipExtension]

    public let directory: URL
    let fileSystem: ClipFileSystem
    /// Names of segments the user has deleted. They are no footage, wherever their files are: no clip has them.
    var deleted: Set<String> = []

    public init(directory: URL, fileSystem: ClipFileSystem = .live) {
        self.directory = directory
        self.fileSystem = fileSystem
    }

    // MARK: - Launch

    /// Creates the directory and clears clip directories that hold no footage and wait for none (a crash right after
    /// removing the last exported file). Files that were exported, but could not be deleted then, are deleted now.
    public func prepare() {
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        removeStaleManifests()
        for clipDirectory in (try? clipDirectories().readable) ?? [] {
            // Not readable: leave it alone, the next launch looks again.
            try? removeLeftovers(in: clipDirectory)
        }
    }

    /// Video files directly in `directory`, in recording order as far as that can be told.
    public func videoFiles(in directory: URL) throws -> [URL] {
        inRecordingOrder(
            try fileSystem.entries(in: directory).filter { Self.videoExtensions.contains($0.pathExtension.lowercased()) }
        ).files
    }

    /// Video files directly in the store are merged clips from app versions that kept them there while saving. They may
    /// be the only copy, so each becomes a clip of its own.
    @discardableResult
    public func adoptLooseFiles() throws -> [ProtectedClip] {
        try videoFiles(in: directory)
            .map { protect([$0], metadata: recoveredMetadata(of: [$0])).clip }
            .filter { !$0.files.isEmpty }
    }

    // MARK: - Clips

    /// All clips on disk. Throws if the store itself cannot be read.
    public func list() throws -> Listing {
        let directories = try clipDirectories()
        var listing = Listing(clips: [], unreadable: directories.unreadable.map(\.lastPathComponent), unrecorded: [])
        for clipDirectory in directories.readable {
            do {
                let record = try readManifest(in: clipDirectory)
                if let clip = try load(clipDirectory, record) {
                    listing.clips.append(clip)
                    if record.manifest == nil { listing.unrecorded.append(clip.id) }
                } else if record.manifest != nil {
                    listing.finished.append(clipDirectory.lastPathComponent)
                } else {
                    listing.vacant.append(vacantClip(clipDirectory))
                }
            } catch {
                listing.unreadable.append(clipDirectory.lastPathComponent)
            }
        }
        listing.clips.sort { ($0.startDate, $0.id) < ($1.startDate, $1.id) }
        return listing
    }

    /// Moves `files` (in playback order) into a new clip, which is complete with them.
    public func protect(_ files: [URL], metadata: ClipMetadata, location: ClipLocation? = nil) -> ProtectResult {
        add(files, to: newClip(metadata, location: location))
    }

    /// A clip that is not on disk yet.
    func newClip(_ metadata: ClipMetadata, location: ClipLocation?) -> ProtectedClip {
        let id = metadata.directoryName()
        return ProtectedClip(
            id: id, directory: directory.appendingPathComponent(id, isDirectory: true),
            trigger: metadata.trigger, startDate: metadata.startDate, location: location, files: []
        )
    }

    /// Records `clip` and moves `files` into it: new ones to its end, expected ones to their place.
    ///
    /// `clip` is what the caller knows, and that counts: if the manifest has been damaged meanwhile, it is replaced
    /// without losing the order, the pending or the missing segments.
    public func add(_ files: [URL], to clip: ProtectedClip) -> ProtectResult {
        var clip = clip
        // Something the caller does not know was there before the new files.
        clip.adopt(((try? segments(in: clip.directory)) ?? []).map(\.lastPathComponent))
        for file in files { clip.expect(file.lastPathComponent) }
        guard clip.isWorthKeeping else { return dropped(clip) }
        do {
            try fileManager.createDirectory(at: clip.directory, withIntermediateDirectories: true)
            try write(clip)
        } catch {
            clip = refreshed(clip)
            // If there is nothing in it, nobody could tell later what it was for.
            try? fileSystem.removeDirectory(clip.directory)
            return ProtectResult(clip: clip, unmoved: files, isRecorded: false)
        }

        let recorded = clip
        let unmoved = move(files, into: &clip)
        guard clip.isWorthKeeping else { return dropped(clip) }
        do {
            if clip.pendingFiles != recorded.pendingFiles || clip.missingFiles != recorded.missingFiles { try write(clip) }
            return ProtectResult(clip: clip, unmoved: unmoved, isRecorded: true)
        } catch {
            return ProtectResult(clip: clip, unmoved: unmoved, isRecorded: false)
        }
    }

    /// Deletes the given files of a clip once they are safe elsewhere, with those that were saved before and are still there,
    /// and its directory when nothing else is in it or missing, apart from the missing segments in `accepted`. Any other
    /// file stays, and so does the directory if it cannot be read.
    ///
    /// Throws unless there is a manifest that says what was saved, or the directory is certainly gone afterwards.
    /// With `isGuessed`, `clip` is only what was found without a manifest. If there may be a usable one by now, that stays,
    /// too: it may be all that names some segments. With `isTooEarly`, one may still come back, so only files are deleted, and
    /// this throws unless the directory is gone.
    public func remove(
        _ files: [URL], from clip: ProtectedClip, accepting accepted: [String] = [], isGuessed: Bool = false,
        isTooEarly: Bool = false
    ) throws {
        let isThere = Result { try fileSystem.exists(clip.directory) }
        if case .success(false) = isThere { return }
        let isReplaceable = Result {
            guard try isTooEarly || isGuessed && readManifest(in: clip.directory).manifest != nil else { return }
            throw CocoaError(.fileWriteFileExists)
        }
        var clip = clip
        clip.markSaved(files, accepting: accepted)
        // First, so that they are neither saved again nor reported missing if the app is killed now. On a full disk this
        // can fail, but then the files have to go all the more.
        let record = isReplaceable.flatMap { Result { try write(clip) } }
        let earlier = clip.savedFiles.map { clip.directory.appendingPathComponent($0) }.filter { !files.contains($0) }
        for file in files + earlier { try fileSystem.removeIfPresent(file) }
        _ = try isThere.get()
        try isReplaceable.get()
        guard try holdsNoFootage(clip.directory), !clip.isWorthKeeping else { return try record.get() }
        let isRecorded = (try? record.get()) != nil
        try clear(clip, isRecorded: isRecorded || hasFinishedManifest(clip.directory))
    }

    /// Removes the directory of a clip of which nothing else is left. Throws unless it is certainly gone afterwards. What it
    /// was for is not known, so no manifest is written in its place.
    func removeVacant(_ clip: ProtectedClip) throws { try fileSystem.removeDirectory(clip.directory) }

    /// Deletes a clip with everything in it. Only for footage the user does not want.
    public func discard(_ clip: ProtectedClip) throws {
        guard fileManager.fileExists(atPath: clip.directory.path) else { return }
        try fileManager.removeItem(at: clip.directory)
    }

    /// Deletes what the user had deleted, but an earlier version moved into a clip all the same. The clip's manifest says
    /// first that it is missing. What does not work now can be tried again. The clips in `excluded` are left alone. Those in
    /// `unfinished` keep their directories, even if nothing else is left: the caller is about to clear them away.
    func removeDeleted(except excluded: Set<String> = [], keepingDirectoriesOf unfinished: Set<String> = []) {
        guard !deleted.isEmpty else { return }
        for clipDirectory in (try? clipDirectories().readable) ?? [] {
            let id = clipDirectory.lastPathComponent
            guard !excluded.contains(id), (try? removeDeletedFiles(from: clipDirectory)) == true else { continue }
            if !unfinished.contains(id) { try? removeLeftovers(in: clipDirectory) }
        }
    }

    /// The deleted segments whose files are still in the store, or that a manifest does not list as missing yet. All of them
    /// if that cannot be told right now, or if a clip has no usable manifest: should that come back, it may name any of them.
    func deletedInUse() -> Set<String> {
        do {
            let directories = try clipDirectories()
            guard directories.unreadable.isEmpty else { return deleted }
            return try directories.readable.reduce(into: Set<String>()) { names, clipDirectory in
                names.formUnion(try fileSystem.entries(in: clipDirectory).map(\.lastPathComponent))
                names.formUnion(try readManifest(in: clipDirectory).manifest?.unsettled ?? deleted)
            }.intersection(deleted)
        } catch {
            return deleted
        }
    }

    /// Makes the manifest say the same as `clip`.
    func write(_ clip: ProtectedClip) throws {
        let manifest = Manifest(
            trigger: clip.trigger, startDate: clip.startDate, location: clip.location, files: clip.expectedFiles,
            ordered: clip.hasKnownOrder, pending: clip.pendingFiles, awaited: clip.awaitedFiles, missing: clip.missingFiles,
            saved: clip.savedFiles, sealed: clip.isSealed, undeleted: clip.isUndeleted
        )
        try write(manifest, in: clip.directory)
    }

    // MARK: - Private

    private var fileManager: FileManager { .default }

    /// The video files of a clip, in recording order as far as that can be told.
    private func segments(in clipDirectory: URL) throws -> [URL] {
        try videoFiles(in: clipDirectory).filter { !deleted.contains($0.lastPathComponent) }
    }

    /// Returns whether there were any, so that the directory may be empty now.
    private func removeDeletedFiles(from clipDirectory: URL) throws -> Bool {
        let record = try readManifest(in: clipDirectory)
        if let manifest = record.manifest, !manifest.unsettled.isDisjoint(with: deleted),
           var clip = try load(clipDirectory, record) {
            for name in clip.expectedFiles where deleted.contains(name) { clip.delete(name) }
            try? write(clip)
        }
        let files = try fileSystem.entries(in: clipDirectory).filter { deleted.contains($0.lastPathComponent) }
        for file in files { try? fileSystem.remove(file) }
        return !files.isEmpty
    }

    /// Returns the files that could not be moved, but may be another time.
    private func move(_ files: [URL], into clip: inout ProtectedClip) -> [URL] {
        var unmoved: [URL] = []
        var arrived: [URL] = []
        for file in files {
            let destination = clip.directory.appendingPathComponent(file.lastPathComponent)
            do {
                try fileSystem.move(file, destination)
                arrived.append(destination)
            } catch {
                if !isGone(file) {
                    unmoved.append(file)
                } else if !fileManager.fileExists(atPath: destination.path) {
                    clip.miss(file.lastPathComponent)
                }
            }
        }
        clip = refreshed(clip, arrived: arrived)
        return unmoved
    }

    /// The clip with what is in its directory now. If that cannot be read, what was moved there is still known.
    private func refreshed(_ clip: ProtectedClip, arrived: [URL] = []) -> ProtectedClip {
        var clip = clip
        clip.update(found: (try? segments(in: clip.directory)) ?? clip.files + arrived)
        return clip
    }

    /// Whether a file certainly does not exist. If its directory cannot be read, that is not certain.
    private func isGone(_ file: URL) -> Bool {
        guard let siblings = try? fileSystem.entries(in: file.deletingLastPathComponent()) else { return false }
        return !siblings.contains { $0.lastPathComponent == file.lastPathComponent }
    }

    /// Leaves nothing behind of a clip without footage, or else a manifest that says so. Until either is certain, the clip is
    /// not on record, and this has to be tried again.
    ///
    /// A manifest that says anything else is out of date, and so may be one that cannot be read right now. It is replaced, but
    /// never deleted before its directory is gone: on a full disk nothing else would tell later what the clip was.
    private func dropped(_ clip: ProtectedClip) -> ProtectResult {
        var isRecorded = (try? hasFinishedManifest(clip.directory)) == true
        if !isRecorded, hasNoManifest(clip.directory) {
            // Without a manifest, a directory with nothing in it needs no space to go. If it stays, that is not tried again now.
            let isRemoved = (try? fileSystem.removeDirectory(clip.directory)) != nil
            isRecorded = isRemoved || (try? write(clip)) != nil || (try? fileSystem.exists(clip.directory)) == false
            return ProtectResult(clip: clip, unmoved: [], isRecorded: isRecorded)
        }
        if !isRecorded { isRecorded = (try? fileSystem.exists(clip.directory)) != false && (try? write(clip)) != nil }
        removeFinished(clip.directory)
        isRecorded = isRecorded || (try? fileSystem.exists(clip.directory)) == false
        return ProtectResult(clip: clip, unmoved: [], isRecorded: isRecorded)
    }

    /// Whether there certainly is no manifest of the clip, damaged or not, in its directory or next to it.
    private func hasNoManifest(_ clipDirectory: URL) -> Bool {
        guard let record = try? readManifest(in: clipDirectory), case .none = record else { return false }
        return (try? fileSystem.exists(clipDirectory.appendingPathComponent(Self.manifestName))) == false
    }

    private func vacantClip(_ clipDirectory: URL) -> ProtectedClip {
        let name = clipDirectory.lastPathComponent
        return ProtectedClip(
            id: name, directory: clipDirectory, trigger: ClipMetadata.trigger(fromDirectoryName: name) ?? .recovered,
            startDate: .distantPast, location: nil, files: [], isSealed: false
        )
    }

    /// Throws if it cannot be read right now, or if nobody can tell whether there is one.
    private func readManifest(in clipDirectory: URL) throws -> Record {
        let manifest = clipDirectory.appendingPathComponent(Self.manifestName)
        guard let data = try fileSystem.readIfPresent(manifest) ?? readAside(clipDirectory) else { return .none }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return .damaged }
        return .manifest(manifest)
    }

    /// `nil` if there is no footage in the directory, none is expected and none is missing; throws if that cannot be told.
    /// Without a usable manifest that is not certain as long as a deleted segment is there because it cannot be deleted.
    private func load(_ clipDirectory: URL, _ record: Record) throws -> ProtectedClip? {
        let manifest = record.manifest
        let videos = try videoFiles(in: clipDirectory)
        let found = inRecordingOrder(videos.filter { !deleted.contains($0.lastPathComponent) })
        let name = clipDirectory.lastPathComponent
        var clip = ProtectedClip(
            id: name,
            directory: clipDirectory,
            trigger: manifest?.trigger ?? ClipMetadata.trigger(fromDirectoryName: name) ?? .recovered,
            startDate: manifest?.startDate ?? found.files.map(startDate(of:)).min() ?? .distantPast,
            location: manifest?.location,
            files: [],
            expectedFiles: manifest?.files ?? found.files.map(\.lastPathComponent),
            hasKnownOrder: manifest.map { $0.ordered ?? true } ?? found.isCertain,
            pendingFiles: manifest?.pending ?? [],
            awaitedFiles: manifest?.awaited ?? manifest?.pending ?? [],
            missingFiles: manifest?.missing ?? [],
            savedFiles: manifest?.saved ?? [],
            isSealed: manifest?.sealed ?? false,
            isUndeleted: manifest?.undeleted ?? false
        )
        clip.update(found: found.files)
        // The manifest comes before the first segment. If it is damaged, there may be some in the loop's directory.
        if case .damaged = record { return clip }
        if case .none = record, !videos.isEmpty { return clip }
        return clip.isWorthKeeping ? clip : nil
    }

    /// Finishes `remove(_:from:)`, and removes the directory if there is nothing in it that `list()` would find. If that does
    /// not work, a manifest stays, too: without it, nobody would know any more that nothing is missing.
    private func removeLeftovers(in clipDirectory: URL) throws {
        let record = try readManifest(in: clipDirectory)
        for name in record.manifest?.saved ?? [] {
            try fileSystem.removeIfPresent(clipDirectory.appendingPathComponent(name))
        }
        guard try load(clipDirectory, record) == nil, try holdsNoFootage(clipDirectory) else { return }
        if record.manifest != nil { removeFinished(clipDirectory) } else { try fileSystem.removeDirectory(clipDirectory) }
    }

    /// Whether there is a manifest that says that nothing is left to save.
    private func hasFinishedManifest(_ clipDirectory: URL) throws -> Bool {
        let record = try readManifest(in: clipDirectory)
        return try record.manifest != nil && load(clipDirectory, record) == nil
    }

    /// Removes what is left of a clip whose footage is saved and deleted. If that does not work, there has to be a manifest that
    /// makes sense. With `isRecorded` there is one already, and it stays. Any other one names files that are gone, and could not
    /// be replaced just now. It goes, so that they are not reported missing, and this throws unless a new one can be written.
    private func clear(_ clip: ProtectedClip, isRecorded: Bool) throws {
        if isRecorded {
            removeFinished(clip.directory)
        } else {
            do { try removeManifestAndDirectory(clip.directory) } catch { try write(clip) }
        }
    }

    /// Removes a directory with nothing in it but the manifest of a clip of which nothing is left, or else leaves both.
    ///
    /// The manifest is not deleted before the directory is gone: on a full disk it could not be written again. Until then it is
    /// next to the directory. Moving it takes no space, but the same permission as removing the directory.
    private func removeFinished(_ clipDirectory: URL) {
        // There may be hidden files.
        guard (try? fileManager.contentsOfDirectory(atPath: clipDirectory.path)) == [Self.manifestName] else { return }
        let manifest = clipDirectory.appendingPathComponent(Self.manifestName)
        let aside = aside(clipDirectory)
        guard (try? fileSystem.move(manifest, aside)) != nil else { return }
        guard (try? fileSystem.removeDirectory(clipDirectory)) != nil else {
            // If this fails, too, `readAside(_:)` tries it again.
            try? fileSystem.move(aside, manifest)
            return
        }
        try? fileSystem.remove(aside)
    }

    /// The manifest if it is still next to its directory: the app was killed, or `removeFinished(_:)` could not move it back.
    /// That is tried again whenever somebody asks for the manifest, but it counts wherever it is.
    private func readAside(_ clipDirectory: URL) throws -> Data? {
        let aside = aside(clipDirectory)
        guard try fileSystem.exists(aside) else { return nil }
        let manifest = clipDirectory.appendingPathComponent(Self.manifestName)
        let isBack = (try? fileSystem.move(aside, manifest)) != nil
        return try fileSystem.read(isBack ? manifest : aside)
    }

    private func aside(_ clipDirectory: URL) -> URL {
        directory.appendingPathComponent(".\(clipDirectory.lastPathComponent)\(Self.asideSuffix)")
    }

    /// Deletes manifests next to directories that are gone, or that have a manifest again.
    private func removeStaleManifests() {
        for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix(".") && name.hasSuffix(Self.asideSuffix) {
            let clipDirectory = directory.appendingPathComponent(String(name.dropFirst().dropLast(Self.asideSuffix.count)))
            let manifest = clipDirectory.appendingPathComponent(Self.manifestName)
            guard (try? !fileSystem.exists(clipDirectory) || fileSystem.exists(manifest)) == true else { continue }
            try? fileSystem.remove(aside(clipDirectory))
        }
    }

    private func holdsNoFootage(_ clipDirectory: URL) throws -> Bool {
        try fileSystem.entries(in: clipDirectory).allSatisfy { $0.lastPathComponent == Self.manifestName }
    }

    private func write(_ manifest: Manifest, in clipDirectory: URL) throws {
        try fileSystem.write(JSONEncoder().encode(manifest), clipDirectory.appendingPathComponent(Self.manifestName))
        // One that could not be moved back is out of date now.
        if (try? fileSystem.exists(aside(clipDirectory))) == true { try? fileSystem.remove(aside(clipDirectory)) }
    }

    /// Never removes anything else. Throws unless both are gone.
    private func removeManifestAndDirectory(_ clipDirectory: URL) throws {
        try fileSystem.removeIfPresent(clipDirectory.appendingPathComponent(Self.manifestName))
        try fileSystem.removeDirectory(clipDirectory)
    }

    /// What cannot even be told to be a directory may be that of a clip.
    private func clipDirectories() throws -> (readable: [URL], unreadable: [URL]) {
        var directories: (readable: [URL], unreadable: [URL]) = ([], [])
        for url in try fileSystem.entries(in: directory) {
            do {
                if try fileSystem.isDirectory(url) { directories.readable.append(url) }
            } catch {
                directories.unreadable.append(url)
            }
        }
        return directories
    }
}
