import Foundation
@testable import DashCamCore

let utc = TimeZone(identifier: "UTC")!

/// 2026-03-19 14:23:55 UTC
let referenceDate = Date(timeIntervalSince1970: 1_773_930_235)

func makeSegment(
    startingAt offset: TimeInterval,
    duration: TimeInterval? = 60,
    id: UUID = UUID()
) -> Segment {
    var segment = Segment(startTime: referenceDate.addingTimeInterval(offset), id: id)
    if let duration {
        segment.endTime = segment.startTime.addingTimeInterval(duration)
    }
    return segment
}

func makeSegments(_ count: Int) -> [Segment] {
    (0..<count).map { makeSegment(startingAt: TimeInterval($0) * 60) }
}

/// A new directory for one test, by its real path. The temporary directory of macOS is behind a symbolic link (`/var`),
/// and `FileManager` lists what is in it under `/private/var`. `resolvingSymlinksInPath()` would not do here: on Apple's
/// platforms it takes `/private` off again.
func makeTemporaryDirectory(_ name: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    guard let path = realpath(directory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path), isDirectory: true)
}
