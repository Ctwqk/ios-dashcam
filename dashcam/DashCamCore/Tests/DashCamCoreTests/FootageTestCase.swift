import XCTest
@testable import DashCamCore

/// `ProtectedFootage` on real directories, with a file system that fails on demand.
class FootageTestCase: XCTestCase {
    /// Which files cannot be moved, and which directories cannot be listed, at the moment.
    final class Faults: @unchecked Sendable {
        var unmovable: Set<String> = []
        var unlistable: Set<String> = []
        /// Of these nobody can tell whether they are directories.
        var unidentifiable: Set<String> = []
        var undeletable: Set<String> = []
        /// Decides about each listing of a directory, for one that cannot be read for a while only.
        var refusesToList: (String) -> Bool = { _ in false }
        var isDiskFull = false
        /// The disk is full after this many manifests.
        var writesUntilFull = Int.max
        /// The app is killed after this many moves: nothing on disk changes any more.
        var movesUntilKilled = Int.max
        var isManifestUnreadable = false
    }

    var root = URL(fileURLWithPath: "/")
    let faults = Faults()
    var loop: URL { root.appendingPathComponent("segments") }
    var protected: URL { root.appendingPathComponent("protected") }
    /// The list of deleted segments.
    var list: URL { root.appendingPathComponent(SegmentTombstones.filename) }
    var tombstones: SegmentTombstones { SegmentTombstones(loopDirectory: loop, fileSystem: makeFileSystem()) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("footage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: loop, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func protect(
        _ files: [URL], in footage: inout ProtectedFootage, startingAt offset: TimeInterval = 0, isOpen: Bool = false
    ) -> String? {
        footage.protect(
            files.map(ClipPart.file), metadata: metadata(startingAt: offset), location: nil, isOpen: isOpen, now: time(0)
        )
    }

    /// The clip as the next launch will find it.
    func reloaded(_ id: String) throws -> ProtectedClip {
        try XCTUnwrap(try ProtectedClipStore(directory: protected).list().clips.first { $0.id == id })
    }

    /// A new value finds everything on disk, as after a relaunch.
    func makeFootage(
        backoff: RetryBackoff = RetryBackoff(base: 30, cap: 1800), now: TimeInterval = 0
    ) -> ProtectedFootage {
        let store = ProtectedClipStore(directory: protected, fileSystem: makeFileSystem())
        return ProtectedFootage(store: store, backoff: backoff, incompleteMessage: "incomplete", now: time(now))
    }

    func makeFileSystem() -> ClipFileSystem {
        let faults = faults
        return ClipFileSystem(
            contents: { url in
                let name = url.lastPathComponent
                if faults.unlistable.contains(name) || faults.refusesToList(name) { throw CocoaError(.fileReadUnknown) }
                return try ClipFileSystem.live.contents(url)
            },
            isDirectory: { url in
                if faults.unidentifiable.contains(url.lastPathComponent) { throw CocoaError(.fileReadUnknown) }
                return try ClipFileSystem.live.isDirectory(url)
            },
            move: { file, destination in
                if faults.unmovable.contains(file.lastPathComponent) { throw CocoaError(.fileWriteUnknown) }
                if faults.movesUntilKilled == 0 { throw CocoaError(.fileWriteUnknown) }
                faults.movesUntilKilled -= 1
                try ClipFileSystem.live.move(file, destination)
            },
            write: { data, file in
                if faults.isDiskFull || faults.writesUntilFull == 0 { throw CocoaError(.fileWriteOutOfSpace) }
                faults.writesUntilFull -= 1
                // The dead do not write. The first one of a clip comes before any move.
                if faults.movesUntilKilled == 0, FileManager.default.fileExists(atPath: file.path) {
                    throw CocoaError(.fileWriteUnknown)
                }
                try ClipFileSystem.live.write(data, file)
            },
            read: { file in
                if faults.isManifestUnreadable { throw CocoaError(.fileReadNoPermission) }
                return try ClipFileSystem.live.read(file)
            },
            remove: { file in
                if faults.undeletable.contains(file.lastPathComponent) { throw CocoaError(.fileWriteUnknown) }
                try ClipFileSystem.live.remove(file)
            }
        )
    }

    func manifest(of id: String) -> URL {
        protected.appendingPathComponent(id).appendingPathComponent(ProtectedClipStore.manifestName)
    }

    func metadata(startingAt offset: TimeInterval = 0) -> ClipMetadata {
        ClipMetadata(
            trigger: .collision, startDate: referenceDate.addingTimeInterval(offset), segmentCount: 1, duration: 60
        )
    }

    func time(_ offset: TimeInterval) -> Date { referenceDate.addingTimeInterval(offset) }

    func writeSegments(_ count: Int) throws -> [URL] {
        try makeSegments(count).enumerated().map { index, segment in
            let url = loop.appendingPathComponent(segment.filename)
            try Data("\(index)".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: segment.startTime], ofItemAtPath: url.path)
            return url
        }
    }

    /// A file that a writer has not finished, or not even begun.
    func recording(_ name: String) -> URL { loop.appendingPathComponent(name) }

    func names(_ files: [URL]) -> [String] { files.map(\.lastPathComponent) }

    func contents(of directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    // MARK: - Clips of an earlier session

    /// A clip with both files, of which the second is on the list of deleted ones.
    func makeClipOfAnEarlierVersion(_ files: [URL], isAwaited: Bool) throws -> String {
        var footage = makeFootage()
        let id = try XCTUnwrap(footage.protect(
            [.file(files[0]), isAwaited ? .awaited(files[1]) : .file(files[1])], metadata: metadata(), location: nil, now: time(0)
        ))
        if isAwaited {
            let directory = protected.appendingPathComponent(id)
            try FileManager.default.moveItem(at: files[1], to: directory.appendingPathComponent(files[1].lastPathComponent))
        }
        try tombstones.add(names([files[1]]))
        return id
    }

    /// A clip whose second segment could not be moved so far, or is not finished, and its manifest.
    func makeClip(_ files: [URL], isAwaited: Bool) throws -> (id: String, manifest: Data) {
        var footage = makeFootage()
        faults.unmovable = Set(names([files[1]]))
        defer { faults.unmovable = [] }
        let id = try XCTUnwrap(footage.protect(
            files.map { isAwaited && $0 == files[1] ? .awaited($0) : .file($0) },
            metadata: metadata(), location: nil, now: time(0)
        ))
        return (id, try Data(contentsOf: manifest(of: id)))
    }

    func manifestEntry(_ key: String, of id: String) throws -> [String] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest(of: id))) as? [String: Any]
        return try XCTUnwrap(json?[key] as? [String])
    }

    func damageManifest(of id: String, _ content: String?) throws {
        if let content {
            try Data(content.utf8).write(to: manifest(of: id))
        } else {
            try FileManager.default.removeItem(at: manifest(of: id))
        }
    }

    // MARK: - Saved clips that cannot be cleared away

    /// For the next round.
    func cleanUp() throws {
        (faults.isDiskFull, faults.writesUntilFull, faults.undeletable) = (false, .max, [])
        for name in try contents(of: root) { try FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: loop, withIntermediateDirectories: true)
    }

    /// What keeps the directory of a clip from being removed.
    enum Obstacle: CaseIterable { case hiddenFile, permission }

    func block(_ directory: URL, _ obstacle: Obstacle) throws {
        switch obstacle {
        case .hiddenFile: try Data().write(to: directory.appendingPathComponent(".hidden"))
        case .permission: try setPermissions(0o555)
        }
    }

    func unblock(_ directory: URL, _ obstacle: Obstacle) throws {
        switch obstacle {
        case .hiddenFile: try FileManager.default.removeItem(at: directory.appendingPathComponent(".hidden"))
        case .permission: try setPermissions(0o755)
        }
    }

    private func setPermissions(_ permissions: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: protected.path)
    }

    func assertNothingIsLetGo(
        _ footage: inout ProtectedFootage, _ file: URL, deleted: [URL], now: TimeInterval = 0, line: UInt = #line
    ) throws {
        XCTAssertNil(footage.next(now: time(now)), line: line)
        XCTAssertEqual(footage.recoveredSegments, 0, line: line)
        try footage.discardRecovered(now: time(now))
        XCTAssertEqual(try contents(of: loop), names([file]), "it may belong to the clip", line: line)
        XCTAssertEqual(try tombstones.names(), Set(names(deleted)), "the manifest may name them", line: line)
    }

    func approvedClip(in footage: inout ProtectedFootage) throws -> ProtectedClip {
        try footage.recoverSegments(from: loop, now: time(0))
        footage.approveIncomplete()
        return try XCTUnwrap(footage.next(now: time(0)))
    }

    func makeClip(
        _ files: [URL], unmoved: [URL], damage: String?, deleted: [URL]
    ) throws -> (id: String, manifest: Data) {
        faults.unmovable = Set(names(unmoved))
        defer { faults.unmovable = [] }
        var footage = makeFootage()
        let id = try XCTUnwrap(protect(files, in: &footage))
        let manifest = try Data(contentsOf: manifest(of: id))
        try damageManifest(of: id, damage)
        try tombstones.add(names(deleted))
        return (id, manifest)
    }
}
