import Foundation

// Fleet's app contract (fleet RFC-01 section 7.2): `version` and `health` each put exactly one JSON
// object on stdout. Fleet reads `version` in its verify step and `health` in its health gate, which
// retries it for 60 seconds. Everything here is pure so the tests drive it without a monitor.

/// The fleet manifest contract version this executable speaks.
public let fleetContractVersion = 1

// MARK: - version

/// `caretaker fleet version`: `{"commit":"<revision>","contract":1,"version":"v<version>"}`.
/// Fleet requires `version` to equal its release tag, so the tag form `v<version>` is reported.
public struct FleetVersionDocument: Sendable, Equatable, Encodable {
    public let commit: String
    public let contract: Int
    public let version: String
}

public enum FleetVersionResult: Sendable, Equatable {
    case document(FleetVersionDocument)
    /// The stderr line for an executable with no clean release identity (exit 1).
    case refused(String)
}

/// Only a clean release build has an identity fleet can verify; development and legacy builds are
/// refused rather than reported with invented facts.
public func fleetVersion(for report: RuntimeReport) -> FleetVersionResult {
    guard report.kind == .release, let version = report.version, let revision = report.revision else {
        return .refused("caretaker fleet version: this executable has no clean release identity "
            + "(kind \(report.kind.rawValue))")
    }
    return .document(FleetVersionDocument(commit: revision, contract: fleetContractVersion, version: "v" + version))
}

// MARK: - health

public enum FleetCheckStatus: String, Sendable, Equatable, Encodable {
    case pass
    /// Reported, never failing (notification readiness).
    case warn
    case fail
    /// The check does not apply on this Mac.
    case skipped
}

/// The monitor check. A skipped check carries only `status`; any other carries every field, with
/// explicit nulls for what could not be determined.
public struct FleetMonitorCheck: Sendable, Equatable, Encodable {
    public let status: FleetCheckStatus
    public let health: MonitorHealth?
    public let reasons: [String]?
    public let heartbeatAgeSeconds: Double?
    /// Nil when it cannot be determined: no monitor state, or this executable has no release identity.
    public let runsThisRelease: Bool?

    private enum CodingKeys: String, CodingKey {
        case status, health, reasons, heartbeatAgeSeconds, runsThisRelease
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        guard status != .skipped, let health, let reasons else { return }
        try container.encode(health, forKey: .health)
        try container.encode(reasons, forKey: .reasons)
        try container.encode(heartbeatAgeSeconds, forKey: .heartbeatAgeSeconds)
        try container.encode(runsThisRelease, forKey: .runsThisRelease)
    }
}

public struct FleetNotificationsCheck: Sendable, Equatable, Encodable {
    public let status: FleetCheckStatus
    /// The `ReadinessState` raw value; nil (null) when there is no monitor state to read it from.
    public let readiness: String?

    private enum CodingKeys: String, CodingKey { case status, readiness }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        try container.encode(readiness, forKey: .readiness)
    }
}

public struct FleetDiskFloorCheck: Sendable, Equatable, Encodable {
    public let status: FleetCheckStatus
    public let activeIncidents: Int
}

/// The public-runner probe's finding. It never fails the gate; fleet reports it as a warning.
public struct FleetPublicRunnerCheck: Sendable, Equatable, Encodable {
    public let status: FleetCheckStatus
    public let activeIncidents: Int
}

public struct FleetChecks: Sendable, Equatable, Encodable {
    public let diskFloor: FleetDiskFloorCheck
    public let monitor: FleetMonitorCheck
    public let notifications: FleetNotificationsCheck
    public let publicRunner: FleetPublicRunnerCheck
}

public struct FleetHealthDocument: Sendable, Equatable, Encodable {
    public enum Status: String, Sendable, Equatable, Encodable {
        case healthy
        case unhealthy
    }

    public let status: Status
    public let checks: FleetChecks

    /// Fleet's contract: 0 healthy, anything else unhealthy.
    public var exitCode: Int32 { status == .healthy ? 0 : 1 }
}

/// The services named by `FLEET_SERVICES` (comma separated), or nil when the variable is unset,
/// which checks every service.
public func fleetServices(environment: [String: String]) -> Set<String>? {
    guard let value = environment["FLEET_SERVICES"] else { return nil }
    return Set(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
}

/// The revision `health` compares the live monitor against: this executable's own, but only when it is
/// a clean release build. Nil waives the comparison.
public func ownReleaseRevision(of report: RuntimeReport) -> String? {
    report.kind == .release ? report.revision : nil
}

/// Maps a status report to fleet's health document.
///
/// - The monitor check passes when the monitor is live and fresh (`healthy`, or `degraded` for a cause
///   the monitor reports itself) and runs this release. A monitor from another release must not let
///   fleet's gate pass on the wrong process.
/// - Notification readiness is reported as `pass` or `warn`, never `fail`.
public func assessFleetHealth(_ report: StatusReport, ownRevision: String?, services: Set<String>?) -> FleetHealthDocument {
    let readiness = report.state?.notificationReadiness.state
    let notifications = FleetNotificationsCheck(status: readiness == .ready ? .pass : .warn,
                                                readiness: readiness?.rawValue)
    let monitor: FleetMonitorCheck
    if let services, !services.contains("monitor") {
        monitor = FleetMonitorCheck(status: .skipped, health: nil, reasons: nil, heartbeatAgeSeconds: nil,
                                    runsThisRelease: nil)
    } else {
        let runsThisRelease: Bool? = switch (report.state, ownRevision) {
        case (.some(let state), .some(let own)): state.monitor.runtime?.revision == own
        default: nil
        }
        let live = report.health == .healthy || report.health == .degraded
        monitor = FleetMonitorCheck(status: live && runsThisRelease != false ? .pass : .fail,
                                    health: report.health, reasons: report.reasons,
                                    heartbeatAgeSeconds: report.heartbeatAgeSeconds,
                                    runsThisRelease: runsThisRelease)
    }
    let activeDisk = report.state?.activeDiskFloorIncidents ?? 0
    let disk = FleetDiskFloorCheck(status: activeDisk > 0 ? .warn : .pass, activeIncidents: activeDisk)
    let activePublicRunner = report.state?.activePublicRunnerIncidents ?? 0
    let publicRunner = FleetPublicRunnerCheck(status: activePublicRunner > 0 ? .warn : .pass,
                                               activeIncidents: activePublicRunner)
    return FleetHealthDocument(status: monitor.status == .fail ? .unhealthy : .healthy,
                               checks: FleetChecks(diskFloor: disk, monitor: monitor, notifications: notifications,
                                                   publicRunner: publicRunner))
}
