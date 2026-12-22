import Foundation

extension ProtectedClipStore {
    /// Time stamps of files may be coarser than those in names.
    private static let clockTolerance: TimeInterval = 1

    /// The files in the order they were recorded in, and whether that is certain.
    ///
    /// The names tell, if all of them are in UTC, and none is later than the last change of its file, which would mean that
    /// the clock was set back.
    ///
    /// Names of an earlier version never do. They are in local time, which jumps at a time zone border and when daylight
    /// saving time ends. The modification time is no proof either, because a slow writer may finish after the next one. Even
    /// if both agree, both can be wrong. Such files are in the order in which they were finished, as the best guess.
    func inRecordingOrder(_ files: [URL]) -> (files: [URL], isCertain: Bool) {
        guard files.count > 1 else { return (files, true) }
        if let names = SegmentNaming.recordingOrder(of: files.map(\.lastPathComponent)) {
            let ordered = names.compactMap { name in files.first { $0.lastPathComponent == name } }
            return (ordered, ordered.allSatisfy { startDate(of: $0) <= modificationDate(of: $0) + Self.clockTolerance })
        }
        let finished = files.map { (url: $0, modified: modificationDate(of: $0)) }
            .sorted { ($0.modified, $0.url.lastPathComponent) < ($1.modified, $1.url.lastPathComponent) }
        return (finished.map(\.url), false)
    }

    private func modificationDate(of file: URL) -> Date {
        (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    func startDate(of file: URL) -> Date {
        SegmentNaming.parseSegmentFilename(file.lastPathComponent)?.startTime ?? modificationDate(of: file)
    }

    /// For footage that nothing is known about, except the files themselves.
    func recoveredMetadata(of files: [URL]) -> ClipMetadata {
        ClipMetadata(
            trigger: .recovered, startDate: files.map(startDate(of:)).min() ?? .distantPast,
            segmentCount: files.count, duration: 0
        )
    }
}
