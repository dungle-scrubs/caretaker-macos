import Foundation

public enum MonitorHealth: String, Sendable, Equatable, Encodable {
    /// Live, fresh, and ready to warn.
    case healthy
    case missing
    case unreadable
    case stopped
    /// State names a process that is not the live lock holder's identity.
    case notLive = "not_live"
    case stale
    case degraded
}

public enum StatusInput: Sendable {
    case missing
    case unreadable(StoreError)
    case present(MonitorState, lockHeld: Bool, processMatches: Bool?)
}

/// Everything `status` shows except incident history.
public struct StateSummary: Sendable, Equatable, Encodable {
    public let schemaVersion: Int
    public let activeDiskFloorIncidents: Int
    public let activePublicRunnerIncidents: Int
    public let monitor: MonitorInstance
    public let sampleSequence: Int
    public let stage: StageRecord
    public let lastHeartbeatAt: Date
    @ExplicitNull public var lastCompletedSampleAt: Date?
    @ExplicitNull public var stoppedAt: Date?
    public let policy: WritePolicy
    @ExplicitNull public var collection: CollectionSummary?
    public let detector: DetectorCoverage
    public let degradedReasons: [String]
    public let notificationReadiness: NotificationReadiness
    @ExplicitNull public var lastNotificationAttemptAt: Date?
    @ExplicitNull public var lastError: TypedError?
    /// The latest public-runner probe, so an unknown visibility is visible without an incident.
    @ExplicitNull public var publicRunnerProbe: PublicRunnerProbeOutcome?

    init(_ state: MonitorState) {
        schemaVersion = state.schemaVersion
        activeDiskFloorIncidents = state.incidents.count { $0.status == .active && $0.disk != nil }
        activePublicRunnerIncidents = state.incidents.count { $0.status == .active && $0.publicRunner != nil }
        monitor = state.monitor
        sampleSequence = state.sampleSequence
        stage = state.stage
        lastHeartbeatAt = state.lastHeartbeatAt
        lastCompletedSampleAt = state.lastCompletedSampleAt
        stoppedAt = state.stoppedAt
        policy = state.policy
        collection = state.collection
        detector = state.detector
        degradedReasons = state.degradedReasons
        notificationReadiness = state.notificationReadiness
        lastNotificationAttemptAt = state.lastNotificationAttemptAt
        lastError = state.lastError
        publicRunnerProbe = state.publicRunnerProbe
    }
}

public struct StatusReport: Sendable, Equatable, Encodable {
    public let health: MonitorHealth
    public let reasons: [String]
    public let checkedAt: Date
    @ExplicitNull public var lockHeld: Bool?
    @ExplicitNull public var processIdentityMatches: Bool?
    @ExplicitNull public var heartbeatAgeSeconds: Double?
    @ExplicitNull public var stateError: String?
    @ExplicitNull public var state: StateSummary?

    public var exitCode: Int32 { health == .healthy ? 0 : 1 }
}

public func assessStatus(_ input: StatusInput, now: Date) -> StatusReport {
    switch input {
    case .missing:
        return StatusReport(health: .missing, reasons: ["no_state_file"], checkedAt: now, lockHeld: nil,
                            processIdentityMatches: nil, heartbeatAgeSeconds: nil, stateError: nil, state: nil)
    case .unreadable(let error):
        return StatusReport(health: .unreadable, reasons: ["state_unreadable"], checkedAt: now, lockHeld: nil,
                            processIdentityMatches: nil, heartbeatAgeSeconds: nil, stateError: error.description,
                            state: nil)
    case .present(let state, let lockHeld, let matches):
        let age = now.timeIntervalSince(state.lastHeartbeatAt)
        let health: MonitorHealth
        let reasons: [String]
        if state.stoppedAt != nil {
            (health, reasons) = (.stopped, ["stopped_cleanly"])
        } else if !lockHeld {
            (health, reasons) = (.stopped, ["lock_not_held"])
        } else if matches != true {
            (health, reasons) = (.notLive, [matches == nil ? "process_identity_unverified" : "process_identity_mismatch"])
        } else if age > MonitorLimits.staleAfterSeconds || age < -MonitorLimits.staleAfterSeconds {
            (health, reasons) = (.stale, ["heartbeat_stale"])
        } else if !state.degradedReasons.isEmpty {
            (health, reasons) = (.degraded, state.degradedReasons)
        } else {
            (health, reasons) = (.healthy, [])
        }
        return StatusReport(health: health, reasons: reasons, checkedAt: now, lockHeld: lockHeld,
                            processIdentityMatches: matches, heartbeatAgeSeconds: age, stateError: nil,
                            state: StateSummary(state))
    }
}

// MARK: - Rendering

public func jsonDocument<T: Encodable>(_ value: T) throws -> [UInt8] {
    var data = try stateEncoder().encode(value)
    data.append(0x0A)
    return Array(data)
}

private func optionalTime(_ date: Date?) -> String { date.map(timestampText) ?? "none" }

private func rateLine(_ bytesPerSecond: Double) -> String {
    "\(bytesText(bytesPerSecond))/s (\(String(format: "%.0f", bytesPerSecond)) B/s)"
}

public func statusText(_ report: StatusReport) -> String {
    var lines = ["caretaker monitor: \(report.health.rawValue)"
        + (report.reasons.isEmpty ? "" : " (\(report.reasons.joined(separator: ", ")))")]
    if let error = report.stateError { lines.append("state: \(error)") }
    guard let state = report.state else { return lines.joined(separator: "\n") + "\n" }
    let lock = report.lockHeld.map { $0 ? "held" : "not held" } ?? "unknown"
    let identity = report.processIdentityMatches.map { $0 ? "matches" : "does not match" } ?? "unverified"
    lines.append("instance: \(state.monitor.instanceId.uuidString.lowercased()), pid \(state.monitor.pid), "
        + "started \(timestampText(state.monitor.startedAt)); lock \(lock); process identity \(identity)")
    lines.append("runtime: " + (state.monitor.runtime.map { $0.summaryText }
        ?? "unknown (legacy state or unbundled monitor)"))
    lines.append("heartbeat: \(timestampText(state.lastHeartbeatAt))"
        + (report.heartbeatAgeSeconds.map { String(format: " (%.1f s ago)", $0) } ?? "")
        + "; last sample #\(state.sampleSequence) at \(optionalTime(state.lastCompletedSampleAt))"
        + (state.stoppedAt.map { "; stopped \(timestampText($0))" } ?? ""))
    func mark(_ mark: StageMark?) -> String { mark.map { "\($0.name.rawValue) at \(timestampText($0.at))" } ?? "none" }
    lines.append("stage: last started \(mark(state.stage.lastStarted)); last completed \(mark(state.stage.lastCompleted))")
    lines.append("policy: sample every \(state.policy.sampleIntervalSeconds) s, sustained window "
        + "\(state.policy.sustainedWindowSeconds) s, threshold \(rateLine(state.policy.writeThresholdBytesPerSecond)) "
        + "(experimental, not calibrated)")
    lines.append("disk policy: alert at \(state.policy.diskUsedThresholdPercent)% used, "
        + "clear below \(state.policy.diskUsedThresholdPercent - state.policy.diskHysteresisPercent)%; "
        + "open disk-floor incidents: \(state.activeDiskFloorIncidents)")
    if let probe = state.publicRunnerProbe {
        // "passed" only when every repository's visibility was determined and none is public.
        let verdict = !probe.passed ? "FAILED" : probe.complete ? "passed" : "incomplete"
        lines.append("public runner probe: \(verdict) at \(timestampText(probe.sampledAt)); "
            + "runners \(probe.runnerCount), public \(probe.publicRunners.count), "
            + "unknown \(probe.unknownVisibility.count), unreadable \(probe.unreadableRegistrations.count); "
            + "open public-runner incidents: \(state.activePublicRunnerIncidents)")
    } else {
        lines.append("public runner probe: not run yet; every \(Int(state.policy.publicRunnerProbeIntervalSeconds)) s; "
            + "open public-runner incidents: \(state.activePublicRunnerIncidents)")
    }
    if let c = state.collection {
        lines.append("coverage: enumerated \(c.enumerated), sampled \(c.sampled), other-user skipped "
            + "\(c.skippedOtherUser), inaccessible \(c.inaccessible), vanished \(c.vanished), identity race "
            + "\(c.identityRace), other errors \(c.otherErrors), "
            + (c.inventoryComplete ? "inventory complete" : "INVENTORY INCOMPLETE (capacity \(c.pidCapacity) PIDs)"))
        lines.append("native collection call only: wall "
            + (c.nativeCollectionWallMilliseconds.map { String(format: "%.3f ms", $0) } ?? "unavailable"))
    }
    let d = state.detector
    lines.append("detector: candidates \(d.candidates)/\(d.candidateCapacity) (dropped \(d.candidatesDropped)), "
        + "incidents \(d.incidents)/\(d.incidentCapacity) (active \(d.activeIncidents), deferred \(d.episodesDeferred)), "
        + "windows at interval cap \(d.evidenceCapacityLimited)")
    let readiness = state.notificationReadiness
    var notification = "notifications: \(readiness.state.rawValue)"
    if let settings = readiness.settings {
        notification += " (\(settings.summaryText))"
    }
    notification += "; checked \(optionalTime(readiness.checkedAt)); last attempt \(optionalTime(state.lastNotificationAttemptAt))"
    lines.append(notification)
    lines.append("last error: " + (state.lastError.map {
        "\($0.kind) in \($0.stage.rawValue) at \(timestampText($0.at)): \($0.message)"
    } ?? "none"))
    return lines.joined(separator: "\n") + "\n"
}

public struct IncidentsDocument: Sendable, Encodable {
    public let schemaVersion = MonitorState.currentSchemaVersion
    public let quantityNote = "disk-floor measures user-available volume space; sustained-writes measures process accounting, not file growth, SSD wear, or abandonment; public-runner reports repository visibility"
    public let incidentCapacity = MonitorLimits.maxIncidents
    public let incidents: [Incident]

    public init(incidents: [Incident]) { self.incidents = incidents }
}

private func notificationText(_ outcome: NotificationOutcome) -> String {
    switch outcome {
    case .pending(let reason): return "pending (\(reason.text))"
    case .inFlight(let at): return "in flight since \(timestampText(at))"
    case .accepted(let at, _): return "accepted by the service at \(timestampText(at)) (not proof the banner was seen)"
    case .failed(let at, _, let reason): return "failed at \(timestampText(at)): \(reason)"
    case .unknownAfterRestart(let at): return "unknown: monitor stopped during the attempt at \(timestampText(at)); not resubmitted"
    case .unknownTimeout(let at, _): return "unknown: no answer before the deadline at \(timestampText(at)); not resubmitted"
    }
}

private func conditionText(_ condition: IncidentCondition) -> String {
    switch condition {
    case .writing: return "writing"
    case .quiet(let seconds): return String(format: "quiet for %.0f measured s", seconds)
    case .observationGap(let reason): return "observation gap (\(reason.rawValue))"
    case .notObserved(let seconds): return String(format: "not observed for %.0f measured s", seconds)
    }
}

private func evidenceText(_ evidence: WriteEvidence) -> String {
    "\(evidence.metric.rawValue): average \(rateLine(evidence.averageBytesPerSecond)) over "
        + String(format: "%.1f s", evidence.measuredSeconds)
        + " (\(evidence.accountedBytes) B accounted, " + String(format: "%.1f s", evidence.activeSeconds)
        + " active, \(evidence.intervalCount) intervals, \(timestampText(evidence.windowStart)) to "
        + "\(timestampText(evidence.windowEnd)))"
}

public func incidentsText(_ incidents: [Incident]) -> String {
    var lines = ["incidents: \(incidents.count) of at most \(MonitorLimits.maxIncidents) retained "
        + "(disk-floor: volume availability; sustained-writes: process accounting; "
        + "public-runner: repository visibility)"]
    for incident in incidents.reversed() {
        lines.append("")
        if let disk = incident.disk {
            lines.append("\(incident.id.uuidString.lowercased())  \(incident.status.rawValue)  disk-floor")
            lines.append("  volume: \(sanitizedName(disk.latest.volume)); \(disk.latest.usedPercent)% used; "
                + "\(disk.latest.availableBytes) B available; threshold \(disk.thresholdPercent)%; clear below \(disk.clearBelowPercent)%")
            lines.append("  opened \(timestampText(incident.openedAt)); closed \(optionalTime(incident.closedAt))")
            lines.append("  notification: " + notificationText(incident.notification))
            continue
        }
        if let runner = incident.publicRunner {
            lines.append("\(incident.id.uuidString.lowercased())  \(incident.status.rawValue)  public-runner")
            for entry in runner.latest {
                lines.append("  runner: \(sanitizedName(entry.directoryName)) serves \(sanitizedName(entry.fullName))")
            }
            for entry in runner.unknownVisibility {
                lines.append("  unknown: \(sanitizedName(entry.directoryName)) serves "
                    + "\(sanitizedName(entry.owner + "/" + entry.repository)): \(sanitizedName(entry.reason))")
            }
            for entry in runner.unreadableRegistrations {
                lines.append("  unreadable: \(sanitizedName(entry.directoryName)): \(entry.problem.rawValue)")
            }
            lines.append("  sampled \(timestampText(runner.sampledAt)); closed \(optionalTime(incident.closedAt))")
            lines.append("  notification: " + notificationText(incident.notification))
            continue
        }
        guard let writes = incident.writes else { continue }
        let p = writes.process
        lines.append("\(incident.id.uuidString.lowercased())  \(incident.status.rawValue)  \(conditionText(writes.condition))")
        lines.append("  process: \(sanitizedName(p.name)) (PID \(p.identity.pid), start "
            + "\(p.identity.startSeconds).\(String(format: "%06llu", p.identity.startMicroseconds)))")
        lines.append("  opened \(timestampText(incident.openedAt)); closed \(optionalTime(incident.closedAt))")
        for evidence in writes.openingEvidence { lines.append("  opening " + evidenceText(evidence)) }
        for evidence in writes.latestEvidence where !writes.openingEvidence.contains(evidence) {
            lines.append("  latest " + evidenceText(evidence))
        }
        lines.append("  notification: " + notificationText(incident.notification))
    }
    return lines.joined(separator: "\n") + "\n"
}
