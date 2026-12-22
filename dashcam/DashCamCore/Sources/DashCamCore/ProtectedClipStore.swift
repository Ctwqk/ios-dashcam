import Foundation

/// The file operations of `ProtectedClipStore` that can fail halfway through a save. Tests replace them.
public struct ClipFileSystem: Sendable {
    /// Everything in a directory except hidden files.
    public var contents: @Sendable (URL) throws -> [URL]
    public var move: @Sendable (_ file: URL, _ destination: URL) throws -> Void

    public init(
        contents: @escaping @Sendable (URL) throws -> [URL],
        move: @escaping @Sendable (URL, URL) throws -> Void
    ) {
        self.contents = contents
        self.move = move
    }

    public static let live = ClipFileSystem(
        contents: {
            try FileManager.default.contentsOfDirectory(
                at: $0,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        },
        move: { try FileManager.default.moveItem(at: $0, to: $1) }
    )
}

/// The on-disk home of protected footage: one directory per clip, holding its segment files and a small manifest.
///
/// Protecting is a rename on the same volume. It needs no space for the footage, takes effect at once and
/// survives a crash at any point: every file is either still in the loop's directory (and recovered at the next
/// launch) or already here. The manifest is a convenience; a clip without one is still found and usable.
///
/// Nothing in here deletes footage except `remove(_:from:)` and `discard(_:)`. A directory that cannot be read is an
/// error, never an empty one: what is in it is unknown, so it must not be treated as finished.
public struct ProtectedClipStore: Sendable {
    public struct ProtectResult: Equatable, Sendable {
        /// The clip as it is on disk now; `nil` if there is no file in it.
        public var clip: ProtectedClip?
        /// Files that are still at their old location.
        public var unmoved: [URL]
    }

    public struct Listing: Equatable, Sendable {
        /// Oldest footage first.
        public var clips: [ProtectedClip]
        /// Clips whose directory could not be read just now.
        public var unreadable: [String]
    }

    private struct Manifest: Codable {
        var trigger: ClipMetadata.Trigger
        var startDate: Date
        var location: ClipLocation?
        /// File names in playback order, including the pending ones.
        var files: [String]
        /// Files that could not be moved here yet. Missing in manifests of older versions.
        var pending: [String]?
    }

    static let manifestName = "clip.json"
    private static let videoExtensions: Set<String> = [SegmentNaming.segmentExtension, SegmentNaming.clipExtension]

    public let directory: URL
    private let fileSystem: ClipFileSystem

    public init(directory: URL, fileSystem: ClipFileSystem = .live) {
        self.directory = directory
        self.fileSystem = fileSystem
    }

    // MARK: - Launch

    /// Creates the directory and clears clip directories that hold no footage (a crash right after creating one, or
    /// right after removing the last exported file).
    public func prepare() {
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        for clipDirectory in (try? clipDirectories()) ?? [] {
            // Not readable: leave it alone, the next launch looks again.
            _ = try? removeIfEmpty(clipDirectory)
        }
    }

    /// Moves every segment an earlier session left behind in `source` (crash, flat battery, force quit) into protected
    /// storage. Segments that a clip is still waiting for join that clip, the others become one new clip. Call it before
    /// recording starts, while no file in there is being written.
    ///
    /// Returns one result per clip that got, or still lacks, files.
    @discardableResult
    public func recoverSegments(from source: URL) throws -> [ProtectResult] {
        var files = try videoFiles(in: source)
        var results: [ProtectResult] = []
        for clip in try list().clips where !clip.pendingFiles.isEmpty {
            let awaited = files.filter { clip.pendingFiles.contains($0.lastPathComponent) }
            files.removeAll { awaited.contains($0) }
            // Also without any: the files are gone, and the clip must not wait for them any longer.
            results.append(add(awaited, to: clip, replacingPending: true))
        }
        if let first = files.first {
            results.append(protect(files, metadata: recoveredMetadata(first: first, count: files.count)))
        }
        return results
    }

    /// Video files directly in the store are merged clips from app versions that kept them there while saving. They may
    /// be the only copy, so each becomes a clip of its own.
    @discardableResult
    public func adoptLooseFiles() throws -> [ProtectedClip] {
        try videoFiles(in: directory).compactMap { file in
            protect([file], metadata: recoveredMetadata(first: file, count: 1)).clip
        }
    }

    // MARK: - Clips

    /// All clips on disk. Throws if the store itself cannot be read.
    public func list() throws -> Listing {
        var listing = Listing(clips: [], unreadable: [])
        for clipDirectory in try clipDirectories() {
            do {
                if let clip = try load(clipDirectory) { listing.clips.append(clip) }
            } catch {
                listing.unreadable.append(clipDirectory.lastPathComponent)
            }
        }
        listing.clips.sort { ($0.startDate, $0.id) < ($1.startDate, $1.id) }
        return listing
    }

    /// Moves `files` (in playback order) into a new clip. With `id`, into the clip of that name if it exists already.
    public func protect(
        _ files: [URL],
        metadata: ClipMetadata,
        location: ClipLocation? = nil,
        id: String? = nil
    ) -> ProtectResult {
        guard !files.isEmpty else { return ProtectResult(clip: nil, unmoved: []) }
        let clipDirectory = directory.appendingPathComponent(id ?? metadata.directoryName(), isDirectory: true)
        do {
            try fileManager.createDirectory(at: clipDirectory, withIntermediateDirectories: true)
        } catch {
            return ProtectResult(clip: nil, unmoved: files)
        }
        let manifest = readManifest(in: clipDirectory) ?? Manifest(
            trigger: metadata.trigger, startDate: metadata.startDate, location: location, files: []
        )
        let result = move(files, into: clipDirectory, manifest: manifest)
        if result.clip == nil {
            // Fails, as it should, if there is anything in it after all.
            _ = rmdir(clipDirectory.path)
        }
        return result
    }

    /// Moves further footage of the same event into an existing clip: new files to its end, pending ones to their place.
    public func add(_ files: [URL], to clip: ProtectedClip) -> ProtectResult {
        add(files, to: clip, replacingPending: false)
    }

    /// Deletes the given files of a clip once they are safe elsewhere, and its directory when nothing else is in it.
    /// Any other file stays, and so does the directory if it cannot be read.
    public func remove(_ files: [URL], from clip: ProtectedClip) throws {
        for file in files where fileManager.fileExists(atPath: file.path) {
            try fileManager.removeItem(at: file)
        }
        try removeIfEmpty(clip.directory)
    }

    /// Deletes a clip with everything in it. Only for footage the user does not want.
    public func discard(_ clip: ProtectedClip) throws {
        guard fileManager.fileExists(atPath: clip.directory.path) else { return }
        try fileManager.removeItem(at: clip.directory)
    }

    // MARK: - Private

    private var fileManager: FileManager { .default }

    private func add(_ files: [URL], to clip: ProtectedClip, replacingPending: Bool) -> ProtectResult {
        var manifest = readManifest(in: clip.directory) ?? Manifest(
            trigger: clip.trigger, startDate: clip.startDate, location: clip.location,
            files: clip.files.map(\.lastPathComponent)
        )
        if replacingPending { manifest.pending = nil }
        return move(files, into: clip.directory, manifest: manifest)
    }

    /// The footage comes first: the manifest is only written after the files were moved, and may fail.
    private func move(_ files: [URL], into clipDirectory: URL, manifest: Manifest) -> ProtectResult {
        var manifest = manifest
        var unmoved: [URL] = []
        var pending = manifest.pending ?? []
        for file in files {
            let name = file.lastPathComponent
            // The order is that of the recording, whenever a file makes it here.
            if !manifest.files.contains(name) { manifest.files.append(name) }
            do {
                try fileSystem.move(file, clipDirectory.appendingPathComponent(name))
                pending.removeAll { $0 == name }
            } catch {
                unmoved.append(file)
                if !pending.contains(name) { pending.append(name) }
            }
        }
        manifest.pending = pending.isEmpty ? nil : pending

        let clip: ProtectedClip?
        do {
            clip = try load(clipDirectory, manifest: manifest)
        } catch {
            // Cannot be read back right now, but what was moved is known.
            let present = manifest.files.filter { !pending.contains($0) }
            clip = present.isEmpty ? nil : ProtectedClip(
                id: clipDirectory.lastPathComponent, directory: clipDirectory, trigger: manifest.trigger,
                startDate: manifest.startDate, location: manifest.location,
                files: present.map(clipDirectory.appendingPathComponent), pendingFiles: pending
            )
        }
        if clip != nil, let data = try? JSONEncoder().encode(manifest) {
            try? data.write(to: clipDirectory.appendingPathComponent(Self.manifestName), options: .atomic)
        }
        return ProtectResult(clip: clip, unmoved: unmoved)
    }

    private func readManifest(in clipDirectory: URL) -> Manifest? {
        (try? Data(contentsOf: clipDirectory.appendingPathComponent(Self.manifestName)))
            .flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
    }

    /// `nil` if there is no footage in the directory; throws if that cannot be told.
    private func load(_ clipDirectory: URL) throws -> ProtectedClip? {
        try load(clipDirectory, manifest: readManifest(in: clipDirectory))
    }

    private func load(_ clipDirectory: URL, manifest: Manifest?) throws -> ProtectedClip? {
        let found = try videoFiles(in: clipDirectory)
        guard let first = found.first else { return nil }

        let listed = (manifest?.files ?? []).compactMap { name in
            found.first { $0.lastPathComponent == name }
        }
        let name = clipDirectory.lastPathComponent
        return ProtectedClip(
            id: name,
            directory: clipDirectory,
            trigger: manifest?.trigger ?? ClipMetadata.trigger(fromDirectoryName: name) ?? .recovered,
            startDate: manifest?.startDate ?? startDate(of: first),
            location: manifest?.location,
            // Files the manifest does not know yet (a crash before it was rewritten) are the newest ones.
            files: listed + found.filter { !listed.contains($0) },
            pendingFiles: (manifest?.pending ?? []).filter { name in !found.contains { $0.lastPathComponent == name } }
        )
    }

    /// Removes a clip directory that holds nothing but the manifest. Never removes anything else: `rmdir` refuses
    /// a directory that is not empty after all.
    private func removeIfEmpty(_ clipDirectory: URL) throws {
        guard fileManager.fileExists(atPath: clipDirectory.path) else { return }
        guard try fileSystem.contents(clipDirectory).allSatisfy({ $0.lastPathComponent == Self.manifestName }) else { return }
        try? fileManager.removeItem(at: clipDirectory.appendingPathComponent(Self.manifestName))
        _ = rmdir(clipDirectory.path)
    }

    private func clipDirectories() throws -> [URL] {
        try fileSystem.contents(directory).filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
    }

    /// Video files in recording order. The modification time (when the last frames were written) decides, because the
    /// local time in the file name jumps when a drive crosses into another time zone.
    private func videoFiles(in directory: URL) throws -> [URL] {
        try fileSystem.contents(directory)
            .filter { Self.videoExtensions.contains($0.pathExtension.lowercased()) }
            .map { (url: $0, modified: modificationDate(of: $0)) }
            .sorted { ($0.modified, $0.url.lastPathComponent) < ($1.modified, $1.url.lastPathComponent) }
            .map(\.url)
    }

    private func modificationDate(of file: URL) -> Date {
        (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    private func startDate(of file: URL) -> Date {
        SegmentNaming.parseSegmentFilename(file.lastPathComponent)?.startTime ?? modificationDate(of: file)
    }

    private func recoveredMetadata(first: URL, count: Int) -> ClipMetadata {
        ClipMetadata(trigger: .recovered, startDate: startDate(of: first), segmentCount: count, duration: 0)
    }
}
