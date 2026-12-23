import Foundation

/// The file operations that can fail while footage is protected or deleted. Tests replace them.
public struct ClipFileSystem: Sendable {
    /// Everything in a directory except hidden files. The URLs may be under another path than the directory was given by
    /// (see `entries(in:)`), so only their last components say which files they are.
    public var contents: @Sendable (URL) throws -> [URL]
    public var isDirectory: @Sendable (URL) throws -> Bool
    public var move: @Sendable (_ file: URL, _ destination: URL) throws -> Void
    /// Replaces a file as a whole, or not at all.
    public var write: @Sendable (_ data: Data, _ file: URL) throws -> Void
    public var read: @Sendable (_ file: URL) throws -> Data
    public var remove: @Sendable (_ file: URL) throws -> Void
    /// Throws if there is anything in it, and unless it is certainly gone.
    public var removeDirectory: @Sendable (_ directory: URL) throws -> Void

    public init(
        contents: @escaping @Sendable (URL) throws -> [URL] = ClipFileSystem.live.contents,
        isDirectory: @escaping @Sendable (URL) throws -> Bool = ClipFileSystem.live.isDirectory,
        move: @escaping @Sendable (URL, URL) throws -> Void = ClipFileSystem.live.move,
        write: @escaping @Sendable (Data, URL) throws -> Void = ClipFileSystem.live.write,
        read: @escaping @Sendable (URL) throws -> Data = ClipFileSystem.live.read,
        remove: @escaping @Sendable (URL) throws -> Void = ClipFileSystem.live.remove,
        removeDirectory: @escaping @Sendable (URL) throws -> Void = ClipFileSystem.live.removeDirectory
    ) {
        self.contents = contents
        self.isDirectory = isDirectory
        self.move = move
        self.write = write
        self.read = read
        self.remove = remove
        self.removeDirectory = removeDirectory
    }

    public static let live = ClipFileSystem(
        contents: {
            try FileManager.default.contentsOfDirectory(
                at: $0,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        },
        isDirectory: {
            guard let isDirectory = try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else {
                throw CocoaError(.fileReadUnknown)
            }
            return isDirectory
        },
        move: { try FileManager.default.moveItem(at: $0, to: $1) },
        write: { try $0.write(to: $1, options: .atomic) },
        read: { try Data(contentsOf: $0) },
        remove: { try FileManager.default.removeItem(at: $0) },
        removeDirectory: {
            guard rmdir($0.path) != 0, errno != ENOENT else { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    )

    /// What `contents` lists, each as a child of `directory` as it was given.
    ///
    /// `FileManager` resolves symbolic links in what it lists, and `/var` is one on iOS and macOS: what is in `/var/…` comes
    /// back as `/private/var/…`. That would not be equal to a URL made from `directory`, although it is the same file.
    func entries(in directory: URL) throws -> [URL] {
        try contents(directory).map {
            directory.appendingPathComponent($0.lastPathComponent, isDirectory: $0.hasDirectoryPath)
        }
    }

    /// `nil` only if there certainly is no such file.
    func readIfPresent(_ file: URL) throws -> Data? {
        guard try contents(file.deletingLastPathComponent()).contains(where: {
            $0.lastPathComponent == file.lastPathComponent
        }) else { return nil }
        return try read(file)
    }

    func removeIfPresent(_ file: URL) throws {
        do { try remove(file) } catch { if try exists(file) { throw error } }
    }

    /// Throws if that cannot be told, say, for lack of permission. `FileManager` does not always tell that from a missing file.
    func exists(_ file: URL) throws -> Bool {
        var info = stat()
        guard lstat(file.path, &info) != 0 else { return true }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return false
    }
}
