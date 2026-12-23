import XCTest
@testable import DashCamCore

/// The directories of the app are behind a symbolic link on a device: `/var` is one. `FileManager` lists what is in
/// such a directory under the path the link leads to (`/private/var`), whatever it was asked for. The same file would
/// then have two URLs that are not equal, one from a listing and one made from the directory.
final class SymbolicLinkTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    /// Leads to `root`.
    private var link: URL { root.appendingPathComponent("link") }
    private var loop: URL { link.appendingPathComponent("segments") }
    private var store: ProtectedClipStore {
        ProtectedClipStore(directory: link.appendingPathComponent("protected"), fileSystem: Self.resolving)
    }

    /// Lists as `FileManager` does behind `/var`, on every platform.
    private static let resolving = ClipFileSystem(contents: { directory in
        try ClipFileSystem.live.contents(directory.resolvingSymlinksInPath())
    })

    override func setUpWithError() throws {
        root = try makeTemporaryDirectory("symlink")
        let segments = root.appendingPathComponent("segments")
        try FileManager.default.createDirectory(at: segments, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        store.prepare()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testTheFileSystemListsBehindALinkUnderAnotherPath() throws {
        let file = try writeSegments(1)[0]
        let listed = try XCTUnwrap(Self.resolving.contents(loop).first)
        XCTAssertEqual(listed.lastPathComponent, file.lastPathComponent)
        XCTAssertNotEqual(listed, file, "or else the tests here would prove nothing")
        XCTAssertEqual(try Self.resolving.entries(in: loop), [file])
    }

    func testAClipBehindALinkIsTheSameWhereverItComesFrom() throws {
        let files = try writeSegments(3)
        let result = store.protect(Array(files[0..<2]), metadata: metadata)

        XCTAssertEqual(result.unmoved, [])
        let clip = result.clip
        XCTAssertEqual(clip.directory, store.directory.appendingPathComponent(clip.id, isDirectory: true))
        XCTAssertEqual(clip.files, files[0..<2].map { clip.directory.appendingPathComponent($0.lastPathComponent) })
        XCTAssertEqual(try store.list().clips, [clip], "the next launch finds the same clip")
        XCTAssertEqual(try store.videoFiles(in: loop), [files[2]], "what is left in the loop is as the recorder named it")

        let extended = store.add([files[2]], to: clip).clip
        XCTAssertEqual(extended.files, files.map { extended.directory.appendingPathComponent($0.lastPathComponent) })
        XCTAssertEqual(try store.list().clips, [extended])
    }

    func testFootageBehindALinkIsSavedAndClearedAway() throws {
        let files = try writeSegments(2)
        var footage = ProtectedFootage(
            store: store, backoff: RetryBackoff(base: 30, cap: 1800), incompleteMessage: "incomplete", now: referenceDate
        )
        let parts = files.map(ClipPart.file)
        let id = try XCTUnwrap(footage.protect(parts, metadata: metadata, location: nil, now: referenceDate))
        let offered = try XCTUnwrap(footage.next(now: referenceDate))
        XCTAssertEqual(offered.files, files.map { offered.directory.appendingPathComponent($0.lastPathComponent) })

        try footage.saved(offered.files, of: offered, unreadable: nil, now: referenceDate)
        XCTAssertNil(footage.condition(of: id))
        XCTAssertEqual(footage.waitingClips, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), [])
    }

    private var metadata: ClipMetadata {
        ClipMetadata(trigger: .collision, startDate: referenceDate, segmentCount: 1, duration: 60)
    }

    private func writeSegments(_ count: Int) throws -> [URL] {
        try makeSegments(count).enumerated().map { index, segment in
            let url = loop.appendingPathComponent(segment.filename)
            try Data("\(index)".utf8).write(to: url)
            return url
        }
    }
}
