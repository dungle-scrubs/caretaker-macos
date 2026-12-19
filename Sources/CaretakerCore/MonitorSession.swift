import Foundation

/// One monitor instance: detection, bounded persistence and at-most-once notification.
/// Not thread-safe; drive it from one task. The caller holds the MonitorLock.
public final class MonitorSession {
    public private(set) var state: MonitorState
    private let policy: WritePolicy
    private var tracker: EpisodeTracker
    private var previous: Snapshot?
    private var collectionFailing = false
    private var diskFailing = false
    private let log: (String) -> Void
    private var lastWriteAt: Date?
    private let directory: StateDirectory
    private let notifier: any Notifier
    private let now: () -> Date
    /// The public-runner probe, when this monitor runs one.
    private let probe: PublicRunnerProbe?
    /// When the next probe is due.
    private var nextProbeAt: Date?
    /// Whether the last probe could not determine every repository's visibility.
    private var probeIncomplete = false

    /// Loads prior state, marks interrupted notification attempts unknown, and records startup durably.
    /// A malformed or future-schema state file is an error and is left unchanged.
    public init(policy: WritePolicy, directory: StateDirectory, notifier: any Notifier, instance: MonitorInstance,
                probe: PublicRunnerProbe? = nil,
                now: @escaping () -> Date = Date.init,
                log: @escaping (String) -> Void = { try? FileHandle.standardError.write(contentsOf: Data(($0 + "\n").utf8)) }) throws(StoreError) {
        self.directory = directory
        self.notifier = notifier
        self.now = now
        self.log = log
        self.probe = probe
        self.policy = policy
        let startedAt = now()
        let prior = try directory.readState()
        var state = MonitorState(monitor: instance, policy: policy, at: startedAt)
        state.lastNotificationAttemptAt = prior?.lastNotificationAttemptAt
        state.incidents = (prior?.incidents ?? []).map { incident in
            var incident = incident
            if case .inFlight(let attempted) = incident.notification {
                incident.notification = .unknownAfterRestart(attemptedAt: attempted)
            }
            return incident
        }
        tracker = EpisodeTracker(policy: policy, restoring: state.incidents)
        state.detector = tracker.coverage
        state.stage.lastStarted = StageMark(name: .startup, at: startedAt)
        self.state = state
        try persist(.full)
        complete(.startup)
    }

    /// Processes one snapshot: derive, detect, persist, then notify.
    public func sample(_ snapshot: Snapshot) async throws(StoreError) {
        begin(.detect)
        let sequence = state.sampleSequence + 1
        let observation = derive(previous: previous, current: snapshot, sequence: sequence)
        previous = snapshot
        let transitions = tracker.observe(observation)
        let wasDiskFailing = diskFailing
        if case .unavailable(let error) = snapshot.system.homeVolume {
            diskFailing = true
            if !wasDiskFailing {
                state.lastError = TypedError(kind: "disk_stat_failed", message: error.message, stage: .collect, at: now())
                log("caretaker: statfs(home) failed: \(error.message)")
            }
        } else {
            diskFailing = false
        }
        state.sampleSequence = sequence
        state.lastCompletedSampleAt = snapshot.timestamp
        state.collection = CollectionSummary(snapshot)
        collectionFailing = false
        syncTracker()
        complete(.detect)
        var probeTransitions = EpisodeTransitions()
        var probeChanged = false
        if let probe, probeDue(at: snapshot.timestamp) {
            let outcome = await probe.run(at: snapshot.timestamp)
            nextProbeAt = snapshot.timestamp.addingTimeInterval(policy.publicRunnerProbeIntervalSeconds)
            probeTransitions = tracker.observePublicRunner(outcome)
            probeChanged = state.publicRunnerProbe != outcome
            state.publicRunnerProbe = outcome
            if outcome.complete {
                probeIncomplete = false
            } else {
                if !probeIncomplete {
                    log("caretaker: public runner probe could not determine every repository's visibility: "
                        + "\(outcome.unknownVisibility.count) unknown, "
                        + "\(outcome.unreadableRegistrations.count) unreadable")
                }
                probeIncomplete = true
                state.lastError = TypedError(kind: "public_runner_probe_incomplete",
                                             message: "visibility unknown for \(outcome.unknownVisibility.count) runner(s)",
                                             stage: .detect, at: now())
            }
            syncTracker()
        }
        if !transitions.isEmpty || !probeTransitions.isEmpty {
            try persist(.full)
        } else if probeChanged || wasDiskFailing != diskFailing {
            try persist(.normal)
        } else {
            try heartbeatIfDue()
        }
        try await notify()
    }

    /// The probe runs on its own cadence, not on the sampling cadence.
    private func probeDue(at date: Date) -> Bool {
        guard let nextProbeAt else { return true }
        return date >= nextProbeAt
    }

    /// Records a failed collection; the next successful sample re-baselines.
    public func collectionFailed(_ message: String) throws(StoreError) {
        previous = nil
        collectionFailing = true
        state.lastError = TypedError(kind: "collection_failed", message: message, stage: .collect, at: now())
        syncTracker()
        try persist(.normal)
    }

    public func begin(_ stage: MonitorStage) {
        state.stage.lastStarted = StageMark(name: stage, at: now())
    }

    public func complete(_ stage: MonitorStage) {
        state.stage.lastCompleted = StageMark(name: stage, at: now())
    }

    /// Writes a heartbeat once the last write is half the 60-second heartbeat budget old. Publishing at
    /// half the budget leaves margin for the caller's wait steps and ordinary scheduler delay; it is not a
    /// hard real-time guarantee.
    public func heartbeatIfDue() throws(StoreError) {
        guard let last = lastWriteAt, now().timeIntervalSince(last) < MonitorLimits.heartbeatSeconds / 2 else {
            try persist(.normal)
            return
        }
    }

    public func stop() throws(StoreError) {
        begin(.shutdown)
        state.stoppedAt = now()
        complete(.shutdown)
        try persist(.full)
    }

    private func syncTracker() {
        state.incidents = tracker.incidents
        state.detector = tracker.coverage
        var reasons: [String] = []
        if state.notificationReadiness.state != .ready {
            reasons.append("notifications_\(state.notificationReadiness.state.rawValue)")
        }
        if collectionFailing { reasons.append("collection_failed") }
        if diskFailing { reasons.append("disk_stat_failed") }
        if let collection = state.collection, !collection.inventoryComplete { reasons.append("inventory_incomplete") }
        if probeIncomplete { reasons.append("public_runner_probe_incomplete") }
        if state.detector.candidatesDropped > 0 { reasons.append("candidate_capacity_full") }
        if state.detector.episodesDeferred > 0 { reasons.append("incident_capacity_full") }
        if state.detector.evidenceCapacityLimited > 0 { reasons.append("evidence_interval_capacity") }
        state.degradedReasons = reasons
    }

    private func persist(_ durability: Durability) throws(StoreError) {
        let at = now()
        state.lastHeartbeatAt = at
        do {
            try directory.writeState(state, durability: durability)
        } catch {
            state.lastError = TypedError(kind: "persist_failed", message: error.description, stage: .persist, at: at)
            throw error
        }
        lastWriteAt = at
    }

    /// Asks the notifier; a changed readiness is persisted so `status` does not lag a heartbeat.
    private func refreshReadiness() async throws(StoreError) -> NotificationReadiness {
        begin(.notificationReadiness)
        let readiness = NotificationReadiness(await notifier.availability(), checkedAt: now())
        let changed = readiness.state != state.notificationReadiness.state
            || readiness.settings != state.notificationReadiness.settings
        state.notificationReadiness = readiness
        complete(.notificationReadiness)
        syncTracker()
        if changed { try persist(.normal) }
        return readiness
    }

    /// Updates every pending incident's reason; persists only when something changed.
    private func setPending(_ reason: PendingReason) throws(StoreError) {
        var changed = false
        for incident in tracker.incidents where incident.notification.isPending && incident.notification != .pending(reason) {
            tracker.setNotification(.pending(reason), for: incident.id)
            changed = true
        }
        syncTracker()
        if changed { try persist(.normal) }
    }

    private func notify() async throws(StoreError) {
        var current = state.notificationReadiness
        var fresh = false
        if current.checkedAt.map({ now().timeIntervalSince($0) >= MonitorLimits.heartbeatSeconds }) ?? true {
            current = try await refreshReadiness()
            fresh = true
        }
        guard let incident = tracker.incidents.first(where: { $0.notification.isPending && tracker.notificationEligible($0) }) else { return }
        if let last = state.lastNotificationAttemptAt,
           now().timeIntervalSince(last) < MonitorLimits.notificationSpacingSeconds {
            try setPending(.spacing)
            return
        }
        // Unready settings are re-checked at heartbeat cadence; ready ones are re-checked right before sending.
        if current.state == .ready && !fresh { current = try await refreshReadiness() }
        guard current.state == .ready else {
            try setPending(.notReady(current.state))
            return
        }
        begin(.notificationSubmit)
        let attempted = now()
        tracker.setNotification(.inFlight(attemptedAt: attempted), for: incident.id)
        state.lastNotificationAttemptAt = attempted
        syncTracker()
        try persist(.full) // the intent is durable before the service is called
        let outcome = await notifier.submit(notificationRequest(for: incident))
        let completed = now()
        switch outcome {
        case .accepted:
            tracker.setNotification(.accepted(attemptedAt: attempted, completedAt: completed), for: incident.id)
        case .failed(let reason):
            tracker.setNotification(.failed(attemptedAt: attempted, completedAt: completed, reason: reason),
                                    for: incident.id)
        case .timedOut:
            tracker.setNotification(.unknownTimeout(attemptedAt: attempted, completedAt: completed), for: incident.id)
        case .unavailable(let why):
            // The service was never called, so the incident stays pending.
            tracker.setNotification(.pending(.notReady(CaretakerCore.readiness(.unavailable(why)))), for: incident.id)
        }
        complete(.notificationSubmit)
        syncTracker()
        try persist(.full)
        try setPending(.spacing)
    }
}
