import Foundation

/// The names of segments the user has deleted although their files may still be in the loop's directory, or may come back
/// there: because a writer is still busy with them, or because deleting them failed.
///
/// The list is on disk, next to the loop's directory. Otherwise the next launch would take such a file for footage of an
/// earlier session and recover it. A name leaves the list only when its file is certainly gone.
///
/// Every method reads the list again, so any number of values can share it, on one thread.
public struct SegmentTombstones: Sendable {
    static let filename = "deleted-segments.json"

    private let loopDirectory: URL
    private let fileSystem: ClipFileSystem
    private var list: URL { loopDirectory.deletingLastPathComponent().appendingPathComponent(Self.filename) }

    public init(loopDirectory: URL, fileSystem: ClipFileSystem = .live) {
        self.loopDirectory = loopDirectory
        self.fileSystem = fileSystem
    }

    /// Remembers that these files are unwanted, whatever is written to them from now on.
    public func add(_ names: [String]) throws {
        try update { $0.formUnion(names) }
    }

    /// The files belong to somebody after all. Does nothing to them.
    func withdraw(_ names: [String]) throws {
        try update { $0.subtract(names) }
    }

    /// The names on the list. Throws if it cannot be read right now.
    func names() throws -> Set<String> { try read() }

    /// Deletes the files of segments that no writer is busy with any more. They are gone when this returns. If it throws,
    /// those that are not are on the list, unless that could not be written, either.
    public func delete(_ names: [String]) throws {
        var firstError: Error?
        var remaining: Set<String> = []
        for name in names {
            do {
                try remove(name)
            } catch {
                firstError = firstError ?? error
                remaining.insert(name)
            }
        }
        try update { $0 = $0.subtracting(names).union(remaining) }
        if let firstError { throw firstError }
    }

    /// Deletes everything on the list. Call at launch, when there are no writers. Returns the names of the files that are
    /// still there, which must not be taken for footage. Throws if the list cannot be read right now.
    public func purge() throws -> Set<String> {
        let names = try read()
        try? delete(names.sorted())
        return names.filter { !isGone($0) }
    }

    // MARK: - Private

    private func file(_ name: String) -> URL { loopDirectory.appendingPathComponent(name) }

    private func remove(_ name: String) throws {
        do {
            try fileSystem.remove(file(name))
        } catch {
            guard isGone(name) else { throw error }
        }
    }

    /// Whether there certainly is no such file. Any other reason for not finding it proves nothing.
    private func isGone(_ name: String) -> Bool {
        var info = stat()
        return lstat(file(name).path, &info) != 0 && errno == ENOENT
    }

    /// A damaged list tells nothing. Then it is better to offer deleted footage again than to lose any other.
    private func read() throws -> Set<String> {
        guard let data = try fileSystem.readIfPresent(list) else { return [] }
        return (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    private func update(_ change: (inout Set<String>) -> Void) throws {
        let before = try read()
        var names = before
        change(&names)
        guard names != before else { return }
        if names.isEmpty {
            try fileSystem.remove(list)
        } else {
            try fileSystem.write(JSONEncoder().encode(names.sorted()), list)
        }
    }
}
