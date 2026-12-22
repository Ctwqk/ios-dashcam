import Foundation

/// Where a clip was recorded. A Codable stand-in for CLLocation, which DashCamCore does not import.
public struct ClipLocation: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var horizontalAccuracy: Double
    public var verticalAccuracy: Double
    public var timestamp: Date

    public init(
        latitude: Double,
        longitude: Double,
        altitude: Double,
        horizontalAccuracy: Double,
        verticalAccuracy: Double,
        timestamp: Date
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.verticalAccuracy = verticalAccuracy
        self.timestamp = timestamp
    }
}

/// Footage that left the rolling loop and stays on disk until it is in Photos or the user discards it.
public struct ProtectedClip: Identifiable, Equatable, Sendable {
    /// Name of the clip's directory; unique and stable across launches.
    public let id: String
    public let directory: URL
    public let trigger: ClipMetadata.Trigger
    public let startDate: Date
    public let location: ClipLocation?
    /// Segment files in playback order. Never empty.
    public let files: [URL]
}
