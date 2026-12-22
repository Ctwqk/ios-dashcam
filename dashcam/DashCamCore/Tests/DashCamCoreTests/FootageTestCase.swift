import XCTest
@testable import DashCamCore

/// `ProtectedFootage` on real directories, with a file system that fails on demand.
class FootageTestCase: XCTestCase {
    /// Which files cannot be moved, and which directories cannot be listed, at the moment.
    final class Faults: @unchecked Sendable {
        var unmovable: Set<String> = []
        var unlistable: Set<String> = []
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
    func makeFootage(backoff: RetryBackoff = RetryBackoff(base: 30, cap: 1800)) -> ProtectedFootage {
        let faults = faults
        let store = ProtectedClipStore(directory: protected, fileSystem: ClipFileSystem(
            contents: { url in
                let name = url.lastPathComponent
                if faults.unlistable.contains(name) || faults.refusesToList(name) { throw CocoaError(.fileReadUnknown) }
                return try ClipFileSystem.live.contents(url)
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
            }
        ))
        return ProtectedFootage(store: store, backoff: backoff, incompleteMessage: "incomplete")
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
}
