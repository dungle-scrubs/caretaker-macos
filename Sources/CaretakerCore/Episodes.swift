import Foundation

/// The two write quantities. They are never added together.
public enum WriteMetric: String, Sendable, Equatable, Codable, CaseIterable {
    case diskIO = "disk_io_writes"
    case logical = "logical_writes"

    var label: String {
        switch self {
        case .diskIO: return "process-accounted disk writes"
        case .logical: return "internal-storage logical write accounting"
        }
    }
}

/// Measured write accounting over one retained window of whole sample intervals.
public struct WriteEvidence: Sendable, Equatable, Codable {
    public let metric: WriteMetric
    public let accountedBytes: UInt64
    public let measuredSeconds: Double
    /// Duration of the intervals that had positive accounted writes.
    public let activeSeconds: Double
    public let averageBytesPerSecond: Double
    public let intervalCount: Int
    public let windowStart: Date
    public let windowEnd: Date
}

public enum IncidentStatus: String, Sendable, Equatable, Codable {
    case active
    /// Closed after the quiet period was measured.
    case resolved
    /// The identity went unobserved for a full window while sampling continued. Not "recovered", not
    /// "exited".
    case observationEnded = "observation_ended"
}

/// What the latest sample said about an active incident's process.
public enum IncidentCondition: Sendable, Equatable {
    case writing
    /// Both current metric rates measured below threshold for this long.
    case quiet(measuredSeconds: Double)
    /// Rates were unavailable; nothing is concluded.
    case observationGap(RateReason)
    /// The identity was absent from successful samples for this long.
    case notObserved(measuredSeconds: Double)
}

public struct IncidentProcess: Sendable, Equatable, Codable {
    public let identity: ProcessIdentity
    /// Sanitized and bounded.
    public let name: String
}

public struct Incident: Sendable, Equatable, Codable {
    public let id: UUID
    public internal(set) var details: IncidentDetails
    public internal(set) var status: IncidentStatus
    public let openedAt: Date
    @ExplicitNull public internal(set) var closedAt: Date?
    public internal(set) var notification: NotificationOutcome

    public internal(set) var writes: IncidentWriteDetails? {
        get { if case .sustainedWrites(let value) = details { value } else { nil } }
        set { if let newValue { details = .sustainedWrites(newValue) } }
    }

    public internal(set) var disk: DiskFloorEvidence? {
        get { if case .diskFloor(let value) = details { value } else { nil } }
        set { if let newValue { details = .diskFloor(newValue) } }
    }

    public internal(set) var publicRunner: PublicRunnerEvidence? {
        get { if case .publicRunner(let value) = details { value } else { nil } }
        set { if let newValue { details = .publicRunner(newValue) } }
    }

    public var notificationID: String {
        let base = "\(productBundleIdentifier).incident.\(id.uuidString.lowercased())"
        let reminder = disk?.reminderNumber ?? publicRunner?.reminderNumber ?? 0
        guard reminder > 0 else { return base }
        return base + ".reminder.\(reminder)"
    }

    init(id: UUID, details: IncidentDetails, status: IncidentStatus, openedAt: Date, closedAt: Date?,
         notification: NotificationOutcome) {
        self.id = id
        self.details = details
        self.status = status
        self.openedAt = openedAt
        self.closedAt = closedAt
        self.notification = notification
    }

    private enum Keys: String, CodingKey { case id, status, openedAt, closedAt, notification }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(status, forKey: .status)
        try c.encode(openedAt, forKey: .openedAt)
        try c.encode(closedAt, forKey: .closedAt)
        try c.encode(notification, forKey: .notification)
        try details.encode(to: encoder)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), details: try IncidentDetails(from: decoder),
                  status: try c.decode(IncidentStatus.self, forKey: .status),
                  openedAt: try c.decode(Date.self, forKey: .openedAt), closedAt: try c.decodeIfPresent(Date.self, forKey: .closedAt),
                  notification: try c.decode(NotificationOutcome.self, forKey: .notification))
    }
}

/// Detector capacity and limits after the latest sample.
public struct DetectorCoverage: Sendable, Equatable, Codable {
    public var candidates = 0
    public var candidateCapacity = MonitorLimits.maxCandidates
    /// Writing identities not tracked in the latest sample because the candidate table was full.
    public var candidatesDropped = 0
    public var incidents = 0
    public var activeIncidents = 0
    public var incidentCapacity = MonitorLimits.maxIncidents
    /// Qualifying episodes not opened in the latest sample because every retained incident is active.
    public var episodesDeferred = 0
    /// Metric windows that hit the interval cap before covering the sustained duration.
    public var evidenceCapacityLimited = 0
}

public struct EpisodeTransitions: Sendable, Equatable {
    public var opened: [UUID] = []
    public var resolved: [UUID] = []
    public var observationEnded: [UUID] = []
    /// Inactive incidents removed to make room.
    public var evicted: [UUID] = []

    public var isEmpty: Bool { opened.isEmpty && resolved.isEmpty && observationEnded.isEmpty && evicted.isEmpty }
}

/// One sample interval of one metric for one identity.
struct MeasuredInterval: Sendable {
    let bytes: UInt64
    let nanoseconds: UInt64
    let end: Date
}

/// Whole recent intervals covering at least the sustained duration, and no more than needed.
struct EvidenceWindow: Sendable {
    private(set) var intervals: [MeasuredInterval] = []
    /// The interval cap was hit before the window covered the sustained duration.
    private(set) var capacityLimited = false

    var nanoseconds: UInt64 { intervals.reduce(0) { saturatingAdd($0, $1.nanoseconds) } }
    var bytes: UInt64 { intervals.reduce(0) { saturatingAdd($0, $1.bytes) } }
    var activeNanoseconds: UInt64 {
        intervals.reduce(0) { $1.bytes > 0 ? saturatingAdd($0, $1.nanoseconds) : $0 }
    }
    var hasActivity: Bool { intervals.contains { $0.bytes > 0 } }

    mutating func append(_ interval: MeasuredInterval, targetNanoseconds target: UInt64) {
        intervals.append(interval)
        // Drop the oldest only while what remains still covers the target.
        while intervals.count > 1, nanoseconds - intervals[0].nanoseconds >= target {
            intervals.removeFirst()
        }
        if intervals.count > MonitorLimits.maxIntervalsPerMetric {
            intervals.removeFirst(intervals.count - MonitorLimits.maxIntervalsPerMetric)
            capacityLimited = nanoseconds < target
        } else {
            capacityLimited = false
        }
    }

    mutating func clear() {
        intervals.removeAll()
        capacityLimited = false
    }

    /// Evidence when the window is sustained: covers the target, averages at least the threshold, and is
    /// active for at least the fixed fraction of its measured duration.
    func qualifyingEvidence(_ metric: WriteMetric, policy: WritePolicy, targetNanoseconds target: UInt64) -> WriteEvidence? {
        let duration = nanoseconds
        guard duration >= target, duration > 0, let first = intervals.first, let last = intervals.last else { return nil }
        let average = Double(bytes) * 1e9 / Double(duration)
        guard average >= policy.writeThresholdBytesPerSecond,
              Double(activeNanoseconds) / Double(duration) >= MonitorLimits.activeFraction
        else { return nil }
        return WriteEvidence(metric: metric, accountedBytes: bytes, measuredSeconds: Double(duration) / 1e9,
                             activeSeconds: Double(activeNanoseconds) / 1e9, averageBytesPerSecond: average,
                             intervalCount: intervals.count,
                             windowStart: first.end.addingTimeInterval(-Double(first.nanoseconds) / 1e9),
                             windowEnd: last.end)
    }
}

private func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? .max : sum
}

/// Per-identity evidence windows, kept apart per metric.
struct Candidate: Sendable {
    var windows: [WriteMetric: EvidenceWindow] = [.diskIO: EvidenceWindow(), .logical: EvidenceWindow()]

    var hasActivity: Bool { windows.values.contains { $0.hasActivity } }
    /// Eviction rank: the larger single metric. Disk and logical accounting are never added together.
    var largestMetricBytes: UInt64 { windows.values.map(\.bytes).max() ?? 0 }

    mutating func clear() {
        for metric in WriteMetric.allCases { windows[metric]?.clear() }
    }
}

/// In-memory progress of an active incident. Rebuilt from scratch after a restart.
struct EpisodeProgress: Sendable {
    var quietNanoseconds: UInt64 = 0
    var absentNanoseconds: UInt64 = 0
}

extension ProcessObservation {
    func delta(_ metric: WriteMetric) -> CounterDelta {
        metric == .diskIO ? diskWrite : logicalWrite
    }
}

/// Detects sustained writes and disk pressure in one bounded incident history.
public struct EpisodeTracker: Sendable {
    public let policy: WritePolicy
    public private(set) var incidents: [Incident]
    public private(set) var coverage = DetectorCoverage()
    private var candidates: [ProcessIdentity: Candidate] = [:]
    private var progress: [UUID: EpisodeProgress] = [:]
    private let targetNanoseconds: UInt64
    private var diskReadableAboveThreshold = false
    private var publicRunnerFound = false

    /// Restored active incidents keep their identity for deduplication; their evidence re-baselines.
    public init(policy: WritePolicy, restoring incidents: [Incident] = []) {
        self.policy = policy
        self.incidents = incidents
        targetNanoseconds = UInt64(policy.sustainedWindowSeconds * 1e9)
        for incident in incidents where incident.status == .active { progress[incident.id] = EpisodeProgress() }
        refreshCounts()
    }

    public mutating func observe(_ observation: Observation) -> EpisodeTransitions {
        var transitions = observeDisk(observation.snapshot.system.homeVolume, at: observation.snapshot.timestamp)
        let now = observation.snapshot.timestamp
        var activeIndex: [ProcessIdentity: Int] = [:]
        for (index, incident) in incidents.enumerated() where incident.status == .active {
            if let writes = incident.writes { activeIndex[writes.process.identity] = index }
        }

        // Evidence windows, in two phases over the complete current row set.
        // Phase 1: update existing candidates, then purge absent and expired inactive ones, so capacity
        // decisions below see only slots that are actually in use now.
        var rows: [ProcessIdentity: ProcessObservation] = [:]
        for row in observation.processes {
            rows[row.sample.identity] = row
            if candidates[row.sample.identity] != nil { append(row, at: now) }
        }
        candidates = candidates.filter { identity, candidate in
            rows[identity] != nil && (candidate.hasActivity || activeIndex[identity] != nil)
        }
        // Phase 2: admit missing protected active identities first, then other newly writing identities.
        // Each admitted row's current interval is appended exactly once, here.
        coverage.candidatesDropped = 0
        let newcomers = observation.processes.filter { candidates[$0.sample.identity] == nil }
        let protected = newcomers.filter { activeIndex[$0.sample.identity] != nil }
        let writers = newcomers.filter { row in
            activeIndex[row.sample.identity] == nil && WriteMetric.allCases.contains {
                if case .measured(let bytes, _) = row.delta($0) { return bytes > 0 }
                return false
            }
        }
        for row in protected + writers {
            let identity = row.sample.identity
            if candidates.count >= MonitorLimits.maxCandidates {
                // Only an active incident's identity may displace a candidate, never the reverse. The
                // displaced writer's lost coverage is still reported as a drop.
                let victim = activeIndex[identity] == nil ? nil : candidates
                    .filter { activeIndex[$0.key] == nil }
                    .min { $0.value.largestMetricBytes < $1.value.largestMetricBytes }?.key
                coverage.candidatesDropped += 1
                guard let victim else { continue }
                candidates[victim] = nil
            }
            candidates[identity] = Candidate()
            append(row, at: now)
        }
        coverage.evidenceCapacityLimited = candidates.values.reduce(0) { count, candidate in
            count + candidate.windows.values.filter(\.capacityLimited).count
        }

        // Active incidents: keep, resolve on measured quiet, or end observation.
        let awake: UInt64? = if case .measured(let awake, _) = observation.interval { awake } else { nil }
        for (identity, index) in activeIndex {
            let id = incidents[index].id
            var state = progress[id] ?? EpisodeProgress()
            if let row = rows[identity] {
                state.absentNanoseconds = 0
                let evidence = qualifying(identity)
                if !evidence.isEmpty {
                    let latest = merged(incidents[index].writes?.latestEvidence ?? [], evidence)
                    incidents[index].writes?.latestEvidence = latest
                }
                // Quiet depends on the current interval only; old retained evidence does not delay it.
                switch quietInterval(row) {
                case .quiet(let nanoseconds):
                    state.quietNanoseconds = saturatingAdd(state.quietNanoseconds, nanoseconds)
                    incidents[index].writes?.condition = .quiet(measuredSeconds: Double(state.quietNanoseconds) / 1e9)
                case .gap(let reason):
                    state.quietNanoseconds = 0
                    incidents[index].writes?.condition = .observationGap(reason)
                case .writing:
                    state.quietNanoseconds = 0
                    incidents[index].writes?.condition = .writing
                }
                if Double(state.quietNanoseconds) >= MonitorLimits.quietRecoverySeconds * 1e9 {
                    incidents[index].status = .resolved
                    incidents[index].closedAt = now
                    candidates[identity]?.clear()
                    transitions.resolved.append(id)
                }
            } else {
                state.quietNanoseconds = 0
                if let awake { state.absentNanoseconds = saturatingAdd(state.absentNanoseconds, awake) }
                incidents[index].writes?.condition = .notObserved(measuredSeconds: Double(state.absentNanoseconds) / 1e9)
                if state.absentNanoseconds >= targetNanoseconds {
                    incidents[index].status = .observationEnded
                    incidents[index].closedAt = now
                    transitions.observationEnded.append(id)
                }
            }
            progress[id] = incidents[index].status == .active ? state : nil
        }

        // New episodes.
        let stillActive = Set(incidents.filter { $0.status == .active }.compactMap { $0.writes?.process.identity })
        for identity in candidates.keys.sorted(by: identityOrder) where !stillActive.contains(identity) {
            let evidence = qualifying(identity)
            guard !evidence.isEmpty, let row = rows[identity] else { continue }
            if incidents.count >= MonitorLimits.maxIncidents {
                guard let oldest = incidents.firstIndex(where: { $0.status != .active }) else {
                    coverage.episodesDeferred += 1
                    continue
                }
                transitions.evicted.append(incidents.remove(at: oldest).id)
            }
            let name = sanitizedName(String(String.UnicodeScalarView(
                row.sample.name.unicodeScalars.prefix(MonitorLimits.maxProcessNameScalars))))
            let writes = IncidentWriteDetails(process: IncidentProcess(identity: identity, name: name),
                                               openingEvidence: evidence, latestEvidence: evidence, condition: .writing)
            let incident = Incident(id: UUID(), details: .sustainedWrites(writes), status: .active,
                                    openedAt: now, closedAt: nil, notification: .pending(.queued))
            incidents.append(incident)
            progress[incident.id] = EpisodeProgress()
            transitions.opened.append(incident.id)
        }
        refreshCounts()
        return transitions
    }

    private mutating func observeDisk(_ reading: Metric<VolumeStats>, at now: Date) -> EpisodeTransitions {
        var transitions = EpisodeTransitions()
        coverage.episodesDeferred = 0
        diskReadableAboveThreshold = false
        guard let stats = reading.value else { return transitions }
        diskReadableAboveThreshold = stats.usedPercent >= policy.diskUsedThresholdPercent
        if let index = incidents.firstIndex(where: { $0.status == .active && $0.disk != nil }) {
            incidents[index].disk?.latest = stats
            incidents[index].disk?.sampledAt = now
            incidents[index].disk?.thresholdPercent = policy.diskUsedThresholdPercent
            incidents[index].disk?.clearBelowPercent = policy.diskUsedThresholdPercent - policy.diskHysteresisPercent
            if stats.usedPercent < policy.diskUsedThresholdPercent - policy.diskHysteresisPercent {
                incidents[index].status = .resolved
                incidents[index].closedAt = now
                transitions.resolved.append(incidents[index].id)
            } else if diskReadableAboveThreshold, !incidents[index].notification.isPending,
                      let attempted = incidents[index].notification.attemptedAt,
                      now.timeIntervalSince(attempted) >= MonitorLimits.diskReminderSeconds {
                incidents[index].disk?.reminderNumber += 1
                incidents[index].notification = .pending(.queued)
            }
            return transitions
        }
        guard diskReadableAboveThreshold else { return transitions }
        if incidents.count >= MonitorLimits.maxIncidents {
            guard let oldest = incidents.firstIndex(where: { $0.status != .active }) else {
                coverage.episodesDeferred += 1
                return transitions
            }
            transitions.evicted.append(incidents.remove(at: oldest).id)
        }
        let evidence = DiskFloorEvidence(opening: stats, latest: stats,
                                         thresholdPercent: policy.diskUsedThresholdPercent,
                                         clearBelowPercent: policy.diskUsedThresholdPercent - policy.diskHysteresisPercent,
                                         sampledAt: now)
        let incident = Incident(id: UUID(), details: .diskFloor(evidence), status: .active,
                                openedAt: now, closedAt: nil, notification: .pending(.queued))
        incidents.append(incident)
        transitions.opened.append(incident.id)
        return transitions
    }

    /// Applies one public-runner probe.
    ///
    /// A public runner opens one incident and keeps it open while any public runner is found. A probe
    /// that found no public runner resolves the incident only when it determined every repository's
    /// visibility: an unknown repository might still be public.
    public mutating func observePublicRunner(_ outcome: PublicRunnerProbeOutcome) -> EpisodeTransitions {
        var transitions = EpisodeTransitions()
        publicRunnerFound = !outcome.publicRunners.isEmpty
        if let index = incidents.firstIndex(where: { $0.status == .active && $0.publicRunner != nil }) {
            incidents[index].publicRunner?.latest = outcome.publicRunners
            incidents[index].publicRunner?.unknownVisibility = outcome.unknownVisibility
            incidents[index].publicRunner?.unreadableRegistrations = outcome.unreadableRegistrations
            incidents[index].publicRunner?.sampledAt = outcome.sampledAt
            if outcome.publicRunners.isEmpty, outcome.complete {
                incidents[index].status = .resolved
                incidents[index].closedAt = outcome.sampledAt
                transitions.resolved.append(incidents[index].id)
                refreshCounts()
                return transitions
            }
            if !outcome.publicRunners.isEmpty, !incidents[index].notification.isPending,
               let attempted = incidents[index].notification.attemptedAt,
               outcome.sampledAt.timeIntervalSince(attempted) >= MonitorLimits.publicRunnerReminderSeconds {
                incidents[index].publicRunner?.reminderNumber += 1
                incidents[index].notification = .pending(.queued)
            }
            return transitions
        }
        guard !outcome.publicRunners.isEmpty else { return transitions }
        if incidents.count >= MonitorLimits.maxIncidents {
            guard let oldest = incidents.firstIndex(where: { $0.status != .active }) else {
                coverage.episodesDeferred += 1
                return transitions
            }
            transitions.evicted.append(incidents.remove(at: oldest).id)
        }
        let evidence = PublicRunnerEvidence(opening: outcome.publicRunners, latest: outcome.publicRunners,
                                            unknownVisibility: outcome.unknownVisibility,
                                            unreadableRegistrations: outcome.unreadableRegistrations,
                                            sampledAt: outcome.sampledAt)
        let incident = Incident(id: UUID(), details: .publicRunner(evidence), status: .active,
                                openedAt: outcome.sampledAt, closedAt: nil, notification: .pending(.queued))
        incidents.append(incident)
        transitions.opened.append(incident.id)
        refreshCounts()
        return transitions
    }

    /// A queued disk alert waits for a current high reading; recovery never sends a stale alert.
    /// A public-runner alert waits for a current probe that still finds a public runner.
    public func notificationEligible(_ incident: Incident) -> Bool {
        if incident.disk != nil { return incident.status == .active && diskReadableAboveThreshold }
        if incident.publicRunner != nil { return incident.status == .active && publicRunnerFound }
        return true
    }

    public mutating func setNotification(_ outcome: NotificationOutcome, for id: UUID) {
        guard let index = incidents.firstIndex(where: { $0.id == id }) else { return }
        incidents[index].notification = outcome
    }

    /// Adds this row's current interval to its candidate's windows, per metric.
    private mutating func append(_ row: ProcessObservation, at now: Date) {
        let identity = row.sample.identity
        for metric in WriteMetric.allCases {
            switch row.delta(metric) {
            case .measured(let bytes, let nanoseconds):
                candidates[identity]?.windows[metric]?.append(
                    MeasuredInterval(bytes: bytes, nanoseconds: nanoseconds, end: now),
                    targetNanoseconds: targetNanoseconds)
            case .unavailable:
                // A fresh baseline, decrease or clock gap: this metric's continuity restarts.
                candidates[identity]?.windows[metric]?.clear()
            }
        }
    }

    private func qualifying(_ identity: ProcessIdentity) -> [WriteEvidence] {
        guard let candidate = candidates[identity] else { return [] }
        return WriteMetric.allCases.compactMap { metric in
            candidate.windows[metric]?.qualifyingEvidence(metric, policy: policy, targetNanoseconds: targetNanoseconds)
        }
    }

    private enum QuietCheck {
        case quiet(UInt64)
        case gap(RateReason)
        case writing
    }

    /// Quiet needs both current metric rates measured below threshold.
    private func quietInterval(_ row: ProcessObservation) -> QuietCheck {
        var elapsed: UInt64 = 0
        for metric in WriteMetric.allCases {
            switch row.delta(metric) {
            case .unavailable(let reason): return .gap(reason)
            case .measured(_, let nanoseconds):
                guard let rate = row.delta(metric).rate.value else { return .gap(.conversionOverflow) }
                if rate >= policy.writeThresholdBytesPerSecond { return .writing }
                elapsed = nanoseconds
            }
        }
        return .quiet(elapsed)
    }

    private mutating func refreshCounts() {
        coverage.candidates = candidates.count
        coverage.incidents = incidents.count
        coverage.activeIncidents = incidents.filter { $0.status == .active }.count
    }
}

private func merged(_ existing: [WriteEvidence], _ update: [WriteEvidence]) -> [WriteEvidence] {
    WriteMetric.allCases.compactMap { metric in
        update.first { $0.metric == metric } ?? existing.first { $0.metric == metric }
    }
}

private func identityOrder(_ a: ProcessIdentity, _ b: ProcessIdentity) -> Bool {
    (a.pid, a.startSeconds, a.startMicroseconds, a.startAbsoluteTicks)
        < (b.pid, b.startSeconds, b.startMicroseconds, b.startAbsoluteTicks)
}

extension ProcessIdentity: Codable {
    private enum Keys: String, CodingKey { case pid, startSeconds, startMicroseconds, startMachTicks }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(pid, forKey: .pid)
        try container.encode(startSeconds, forKey: .startSeconds)
        try container.encode(startMicroseconds, forKey: .startMicroseconds)
        try container.encode(startAbsoluteTicks, forKey: .startMachTicks)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        self.init(pid: try container.decode(Int32.self, forKey: .pid),
                  startSeconds: try container.decode(UInt64.self, forKey: .startSeconds),
                  startMicroseconds: try container.decode(UInt64.self, forKey: .startMicroseconds),
                  startAbsoluteTicks: try container.decode(UInt64.self, forKey: .startMachTicks))
    }
}

extension IncidentCondition: Codable {
    private enum Keys: String, CodingKey { case kind, measuredSeconds, reason }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        let (kind, seconds, reason): (String, Double?, RateReason?)
        switch self {
        case .writing: (kind, seconds, reason) = ("writing", nil, nil)
        case .quiet(let measured): (kind, seconds, reason) = ("quiet", measured, nil)
        case .observationGap(let why): (kind, seconds, reason) = ("observation_gap", nil, why)
        case .notObserved(let measured): (kind, seconds, reason) = ("not_observed", measured, nil)
        }
        try container.encode(kind, forKey: .kind)
        try encodeOrNull(seconds, .measuredSeconds, &container)
        try encodeOrNull(reason, .reason, &container)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        let seconds = try container.decodeIfPresent(Double.self, forKey: .measuredSeconds)
        let reason = try container.decodeIfPresent(String.self, forKey: .reason).flatMap(RateReason.init(rawValue:))
        switch (kind, seconds, reason) {
        case ("writing", _, _): self = .writing
        case ("quiet", .some(let measured), _): self = .quiet(measuredSeconds: measured)
        case ("observation_gap", _, .some(let why)): self = .observationGap(why)
        case ("not_observed", .some(let measured), _): self = .notObserved(measuredSeconds: measured)
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid incident condition"))
        }
    }
}
