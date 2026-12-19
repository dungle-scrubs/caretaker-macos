import Foundation

public struct IncidentWriteDetails: Sendable, Equatable, Codable {
    public let process: IncidentProcess
    public var openingEvidence: [WriteEvidence]
    public var latestEvidence: [WriteEvidence]
    public var condition: IncidentCondition
}

public struct DiskFloorEvidence: Sendable, Equatable, Codable {
    public let opening: VolumeStats
    public var latest: VolumeStats
    public var thresholdPercent: Double
    public var clearBelowPercent: Double
    /// Last observed condition; reminders require a fresh sample at or above the threshold.
    public var sampledAt: Date
    public var reminderNumber: Int = 0
}

/// The evidence a public-runner finding keeps: the runners found, and what could not be determined.
public struct PublicRunnerEvidence: Sendable, Equatable, Codable {
    /// The public runners when the incident opened.
    public let opening: [PublicRunner]
    /// The public runners in the latest probe.
    public var latest: [PublicRunner]
    /// Repositories whose visibility the latest probe could not determine.
    public var unknownVisibility: [UnknownRunnerVisibility]
    /// Runner directories whose registration could not be read.
    public var unreadableRegistrations: [UnreadableRunner]
    /// When the latest probe ran.
    public var sampledAt: Date
    /// How many reminders this incident has asked for.
    public var reminderNumber: Int = 0
}

/// Process episodes, volume pressure and public runners have different evidence, but share
/// retention and delivery.
public enum IncidentDetails: Sendable, Equatable {
    case sustainedWrites(IncidentWriteDetails)
    case diskFloor(DiskFloorEvidence)
    case publicRunner(PublicRunnerEvidence)
}

extension IncidentDetails: Codable {
    private enum Keys: String, CodingKey { case kind, disk, publicRunner }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .sustainedWrites(let writes):
            try c.encode("sustained-writes", forKey: .kind)
            try writes.encode(to: encoder)
        case .diskFloor(let disk):
            try c.encode("disk-floor", forKey: .kind)
            try c.encode(disk, forKey: .disk)
        case .publicRunner(let runner):
            try c.encode("public-runner", forKey: .kind)
            try c.encode(runner, forKey: .publicRunner)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        // Before disk-floor, schema 1 had only process episodes and no kind field.
        switch try c.decodeIfPresent(String.self, forKey: .kind) ?? "sustained-writes" {
        case "sustained-writes": self = .sustainedWrites(try IncidentWriteDetails(from: decoder))
        case "disk-floor": self = .diskFloor(try c.decode(DiskFloorEvidence.self, forKey: .disk))
        case "public-runner": self = .publicRunner(try c.decode(PublicRunnerEvidence.self, forKey: .publicRunner))
        default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown incident kind"))
        }
    }
}
