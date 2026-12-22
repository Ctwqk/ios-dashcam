import Foundation

/// The on-disk home of protected footage: one directory per clip, holding its segment files and a small manifest.
///
/// Protecting is a rename on the same volume. It needs no space for the footage, takes effect at once and
/// survives a crash at any point: every file is either still in the loop's directory (and recovered at the next
/// launch) or already here. The manifest is a convenience; a clip without one is still found and usable.
///
/// Nothing in here deletes footage except `remove(_:from:)` and `discard(_:)`.
public struct ProtectedClipStore: Sendable {
    public struct ProtectResult: Equatable, Sendable {
        /// The clip as it is on disk now; `nil` if no file could be moved.
        public var clip: ProtectedClip?
        /// Files that are still at their old location.
        public var unmoved: [URL]
    }

    private struct Manifest: Codable {
        var trigger: ClipMetadata.Trigger
        var startDate: Date
        var location: ClipLocation?
        /// File names in playback order.
        var files: [String]
    }

    static let manifestName = "clip.json"
    private static let videoExtensions: Set<String> = [SegmentNaming.segmentExtension, SegmentNaming.clipExtension]

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    // MARK: - Launch

    /// Creates the directory and clears clip directories that hold no footage (a crash right after creating one, or
    /// right after removing the last exported file).
    public func prepare() {
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        for clipDirectory in clipDirectories() {
            guard let names = try? fileManager.contentsOfDirectory(atPath: clipDirectory.path),
                  names.allSatisfy({ $0 == Self.manifestName }) else { continue }
            try? fileManager.removeItem(at: clipDirectory)
        }
    }

    /// Moves every segment an earlier session left behind in `source` (crash, flat battery, force quit) into one
    /// clip. Call it before recording starts, while no file in there is being written.
    @discardableResult
    public func recoverSegments(from source: URL) -> ProtectedClip? {
        let files = videoFiles(in: source)
        guard let first = files.first else { return nil }
        return protect(files, metadata: recoveredMetadata(first: first, count: files.count)).clip
    }

    /// Video files directly in the store are merged clips from app versions that kept them there while saving. They may
    /// be the only copy, so each becomes a clip of its own.
    @discardableResult
    public func adoptLooseFiles() -> [ProtectedClip] {
        videoFiles(in: directory).compactMap { file in
            protect([file], metadata: recoveredMetadata(first: file, count: 1)).clip
        }
    }

    // MARK: - Clips

    /// All clips on disk, oldest footage first.
    public func clips() -> [ProtectedClip] {
        clipDirectories().compactMap(load).sorted {
            ($0.startDate, $0.id) < ($1.startDate, $1.id)
        }
    }

    /// Moves `files` (in playback order) into a new clip.
    public func protect(
        _ files: [URL],
        metadata: ClipMetadata,
        location: ClipLocation? = nil
    ) -> ProtectResult {
        guard !files.isEmpty else { return ProtectResult(clip: nil, unmoved: []) }
        let clipDirectory = directory.appendingPathComponent(metadata.directoryName(), isDirectory: true)
        do {
            try fileManager.createDirectory(at: clipDirectory, withIntermediateDirectories: true)
        } catch {
            return ProtectResult(clip: nil, unmoved: files)
        }
        let manifest = Manifest(
            trigger: metadata.trigger, startDate: metadata.startDate, location: location, files: []
        )
        let result = move(files, into: clipDirectory, manifest: manifest)
        if result.clip == nil {
            // Fails, as it should, if there is anything in it after all.
            _ = rmdir(clipDirectory.path)
        }
        return result
    }

    /// Moves later footage of the same event to the end of an existing clip.
    public func add(_ files: [URL], to clip: ProtectedClip) -> ProtectResult {
        let manifest = Manifest(
            trigger: clip.trigger, startDate: clip.startDate, location: clip.location,
            files: clip.files.map(\.lastPathComponent)
        )
        return move(files, into: clip.directory, manifest: manifest)
    }

    /// Deletes the given files of a clip once they are safe elsewhere, and the clip itself when none are left.
    public func remove(_ files: [URL], from clip: ProtectedClip) throws {
        for file in files where fileManager.fileExists(atPath: file.path) {
            try fileManager.removeItem(at: file)
        }
        if load(clip.directory) == nil {
            try discard(clip)
        }
    }

    /// Deletes a clip with everything in it.
    public func discard(_ clip: ProtectedClip) throws {
        guard fileManager.fileExists(atPath: clip.directory.path) else { return }
        try fileManager.removeItem(at: clip.directory)
    }

    // MARK: - Private

    private var fileManager: FileManager { .default }

    /// The footage comes first: the manifest is only written after the files were moved, and may fail.
    private func move(_ files: [URL], into clipDirectory: URL, manifest: Manifest) -> ProtectResult {
        var manifest = manifest
        var unmoved: [URL] = []
        for file in files {
            do {
                try fileManager.moveItem(at: file, to: clipDirectory.appendingPathComponent(file.lastPathComponent))
                manifest.files.append(file.lastPathComponent)
            } catch {
                unmoved.append(file)
            }
        }
        if unmoved.count < files.count, let data = try? JSONEncoder().encode(manifest) {
            try? data.write(to: clipDirectory.appendingPathComponent(Self.manifestName), options: .atomic)
        }
        return ProtectResult(clip: load(clipDirectory), unmoved: unmoved)
    }

    private func load(_ clipDirectory: URL) -> ProtectedClip? {
        let found = videoFiles(in: clipDirectory)
        guard let first = found.first else { return nil }

        let manifest = (try? Data(contentsOf: clipDirectory.appendingPathComponent(Self.manifestName)))
            .flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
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
            files: listed + found.filter { !listed.contains($0) }
        )
    }

    private func clipDirectories() -> [URL] {
        contents(of: directory).filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
    }

    /// Video files in recording order. The modification time (when the last frames were written) decides, because the
    /// local time in the file name jumps when a drive crosses into another time zone.
    private func videoFiles(in directory: URL) -> [URL] {
        contents(of: directory)
            .filter { Self.videoExtensions.contains($0.pathExtension.lowercased()) }
            .map { (url: $0, modified: modificationDate(of: $0)) }
            .sorted { ($0.modified, $0.url.lastPathComponent) < ($1.modified, $1.url.lastPathComponent) }
            .map(\.url)
    }

    private func contents(of directory: URL) -> [URL] {
        (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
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
