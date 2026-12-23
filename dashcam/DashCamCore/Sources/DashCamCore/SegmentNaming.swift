import Foundation

/// File naming for recorded segments and exported clips.
///
/// Names are built with a fixed POSIX locale and Gregorian calendar so that they
/// are stable regardless of the user's region or calendar settings.
public enum SegmentNaming {
    public static let segmentPrefix = "seg_"
    /// Segments are QuickTime movies: that container supports movie fragments, which keep a segment playable when
    /// recording is cut off (see `SegmentWriter`). Earlier versions recorded .mp4 segments.
    public static let segmentExtension = "mov"
    /// Merged clips, as saved to Photos.
    public static let clipExtension = "mp4"

    private static let utc = TimeZone(secondsFromGMT: 0)!

    private static func makeFormatter(timeZone: TimeZone, format: String = "yyyyMMdd_HHmmss") -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        formatter.isLenient = false
        return formatter
    }

    /// `seg_20260319_142355123Z_AB12CD34.mov`
    ///
    /// The start of the recording in UTC, to the millisecond. If all else is lost, the names still tell the order of the
    /// segments, whatever time zones the drive went through and in whatever order their writers finished.
    public static func segmentFilename(startTime: Date, id: UUID) -> String {
        let stamp = makeFormatter(timeZone: utc, format: exactFormat).string(from: startTime)
        return "\(segmentPrefix)\(stamp)_\(shortID(id)).\(segmentExtension)"
    }

    private static let exactFormat = "yyyyMMdd_HHmmssSSS'Z'"

    /// The names in the order their segments were started in. `nil` if the names alone do not tell: earlier versions wrote
    /// the local time, which jumps when a drive crosses into another time zone.
    public static func recordingOrder(of filenames: [String]) -> [String]? {
        let starts = filenames.compactMap { name in
            isExact(name) ? parseSegmentFilename(name).map { (name: name, start: $0.startTime) } : nil
        }
        guard starts.count == filenames.count, Set(starts.map(\.start)).count == starts.count else { return nil }
        return starts.sorted { $0.start < $1.start }.map(\.name)
    }

    private static func isExact(_ filename: String) -> Bool {
        filename.split(separator: "_").dropFirst(2).first?.hasSuffix("Z") == true
    }

    /// Extracts the start time and short id from a name produced by `segmentFilename`, now or by an
    /// earlier version. `timeZone` is only for the latter, whose names are in local time.
    public static func parseSegmentFilename(
        _ filename: String,
        timeZone: TimeZone = .current
    ) -> (startTime: Date, shortID: String)? {
        guard filename.hasPrefix(segmentPrefix),
              let suffix = [segmentExtension, clipExtension].map({ ".\($0)" }).first(where: filename.hasSuffix)
        else { return nil }
        let stem = filename
            .dropFirst(segmentPrefix.count)
            .dropLast(suffix.count)
        let parts = stem.split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].count == 8,
              parts[2].allSatisfy({ $0.isHexDigit }) else { return nil }
        let formatter = isExact(filename)
            ? makeFormatter(timeZone: utc, format: exactFormat)
            : makeFormatter(timeZone: timeZone)
        guard let date = formatter.date(from: "\(parts[0])_\(parts[1])") else { return nil }
        return (date, String(parts[2]))
    }

    public static func isSegmentFilename(_ filename: String, timeZone: TimeZone = .current) -> Bool {
        parseSegmentFilename(filename, timeZone: timeZone) != nil
    }

    /// `dashcam_collision_20260319_142355_AB12CD34.mp4`
    ///
    /// `label` is reduced to ASCII letters and digits so it is always safe in a file name.
    public static func exportFilename(
        label: String,
        date: Date,
        id: UUID,
        timeZone: TimeZone = .current
    ) -> String {
        let safeLabel = label.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let stamp = makeFormatter(timeZone: timeZone).string(from: date)
        let name = safeLabel.isEmpty ? "clip" : safeLabel.lowercased()
        return "dashcam_\(name)_\(stamp)_\(shortID(id)).\(clipExtension)"
    }

    static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }
}
