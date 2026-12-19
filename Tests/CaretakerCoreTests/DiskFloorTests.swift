import Darwin
import Foundation
import Testing
@testable import CaretakerCore

private let ready = NativeNotificationSettings(authorizationStatus: .authorized, alertSetting: .enabled,
                                               notificationCenterSetting: .enabled)
private let unreadableVolume: Metric<VolumeStats> = .unavailable(
    MetricError(api: "statfs(home)", kind: .errno, code: EIO, message: "fixture I/O error"))

private func volume(_ used: UInt64) -> Metric<VolumeStats> {
    .available(VolumeStats(volume: "/System/Volumes/Data", totalBytes: 1000, availableBytes: 1000 - used * 10)!)
}

private final class DiskHarness {
    var clock = SnapshotClock()
    let directory: StateDirectory
    let notifier: FakeNotifier
    let policy: WritePolicy
    var messages: [String] = []
    var session: MonitorSession!

    init(notifier: FakeNotifier = FakeNotifier(.settings(ready)), policy: WritePolicy = .defaults) throws {
        directory = try StateDirectory.prepare(temporaryDirectory())
        self.notifier = notifier
        self.policy = policy
        try restart()
    }

    deinit { try? FileManager.default.removeItem(atPath: directory.path) }

    func restart() throws {
        let identity = ProcessIdentity(pid: 7, startSeconds: 1, startMicroseconds: 0, startAbsoluteTicks: 1)
        session = try MonitorSession(policy: policy, directory: directory, notifier: notifier,
            instance: MonitorInstance(instanceId: UUID(), pid: 7, processIdentity: identity, startedAt: clock.date),
            now: { [unowned self] in self.clock.date }, log: { [unowned self] in self.messages.append($0) })
    }

    func step(_ reading: Metric<VolumeStats>, after seconds: UInt64 = 10) async throws {
        try await session.sample(clock.next([], seconds: seconds, homeVolume: reading))
    }
}

@Test func diskCrossingOpensOneIncidentAndNotification() async throws {
    let h = try DiskHarness()
    try await h.step(volume(84))
    #expect(h.session.state.incidents.isEmpty)
    try await h.step(volume(85))
    try await h.step(volume(90))
    #expect(h.session.state.incidents.count == 1)
    #expect(h.notifier.submitted.count == 1)
    let incident = try #require(h.session.state.incidents.first)
    #expect(incident.disk?.opening.usedPercent == 85)
    #expect(incident.disk?.latest.usedPercent == 90)
    #expect(incident.disk?.opening.availableBytes == 150)
    #expect(incident.disk?.thresholdPercent == 85)
    #expect(incident.disk?.clearBelowPercent == 83)
    #expect(h.notifier.submitted[0].body.contains("85.0% used"))
    #expect(h.notifier.submitted[0].identifier == incident.notificationID)
    #expect(try h.directory.readState()?.incidents.count == 1)

    let data = Data(try jsonDocument(IncidentsDocument(incidents: h.session.state.incidents)))
    let document = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let incidents = try #require(document["incidents"] as? [[String: Any]])
    #expect(incidents[0]["kind"] as? String == "disk-floor")
    let disk = try #require(incidents[0]["disk"] as? [String: Any])
    let opening = try #require(disk["opening"] as? [String: Any])
    #expect(opening["used_percent"] as? Double == 85)
    #expect(opening["volume"] as? String == "/System/Volumes/Data")
    #expect(incidents[0]["process"] == nil)
}

@Test func diskRemindersRespectSixHoursAndRestart() async throws {
    let h = try DiskHarness()
    try await h.step(volume(85))
    let id = h.session.state.incidents[0].id
    try h.restart()
    try await h.step(volume(90), after: 21_599)
    #expect(h.notifier.submitted.count == 1)
    try await h.step(volume(90), after: 1)
    #expect(h.notifier.submitted.count == 2)
    #expect(h.session.state.incidents[0].id == id)
    #expect(h.notifier.submitted[0].identifier != h.notifier.submitted[1].identifier)
    try await h.step(volume(90), after: 21_599)
    #expect(h.notifier.submitted.count == 2)
    try h.restart()
    try await h.step(volume(90), after: 1)
    #expect(h.notifier.submitted.count == 3)
}

@Test func diskHysteresisAndNoRemindersBelowFloor() async throws {
    let h = try DiskHarness()
    try await h.step(volume(85))
    try await h.step(volume(84), after: 21_600)
    #expect(h.session.state.incidents[0].status == .active)
    #expect(h.notifier.submitted.count == 1)
    try await h.step(volume(83))
    #expect(h.session.state.incidents[0].status == .active)
    try await h.step(volume(82))
    #expect(h.session.state.incidents[0].status == .resolved)
    #expect(h.notifier.submitted.count == 1)
    try await h.step(volume(85), after: 60)
    #expect(h.session.state.incidents.count == 2)
    #expect(h.notifier.submitted.count == 2)
}

@Test func unreadableVolumeLogsOnceAndDoesNotOpenOrResolve() async throws {
    let h = try DiskHarness()
    try await h.step(unreadableVolume)
    try await h.step(unreadableVolume)
    #expect(h.session.state.incidents.isEmpty)
    #expect(h.messages.count == 1)
    #expect(h.session.state.lastError?.kind == "disk_stat_failed")
    #expect(h.session.state.degradedReasons.contains("disk_stat_failed"))
    try await h.step(volume(85))
    #expect(!h.session.state.degradedReasons.contains("disk_stat_failed"))
    try await h.step(unreadableVolume, after: 21_600)
    #expect(h.session.state.incidents[0].status == .active)
    #expect(h.notifier.submitted.count == 1)
    #expect(h.messages.count == 2)
    try await h.step(volume(85))
    #expect(h.notifier.submitted.count == 2)
}

@Test func diskHealthWarnsWhileOpenIncludingHysteresisBand() async throws {
    let h = try DiskHarness()
    func health() -> FleetHealthDocument {
        let report = assessStatus(.present(h.session.state, lockHeld: true, processMatches: true), now: h.clock.date)
        return assessFleetHealth(report, ownRevision: nil, services: nil)
    }
    try await h.step(volume(85))
    #expect(health().checks.diskFloor.status == .warn)
    #expect(health().checks.diskFloor.activeIncidents == 1)
    #expect(health().status == .healthy)
    try await h.step(volume(84))
    #expect(health().checks.diskFloor.status == .warn)
    try await h.step(volume(82))
    #expect(health().checks.diskFloor.status == .pass)
    #expect(health().checks.diskFloor.activeIncidents == 0)
}

@Test func diskThresholdOverrideUsesExistingConfigAndValidates() async throws {
    let policy = try parsePolicy(Array(#"{"disk_used_threshold_percent":40,"disk_hysteresis_percent":5}"#.utf8))
    let h = try DiskHarness(policy: policy)
    try await h.step(volume(40))
    #expect(h.session.state.incidents[0].status == .active)
    try await h.step(volume(35))
    #expect(h.session.state.incidents[0].status == .active)
    try await h.step(volume(34))
    #expect(h.session.state.incidents[0].status == .resolved)
    for text in [#"{"disk_used_threshold_percent":101}"#, #"{"disk_used_threshold_percent":0}"#,
                 #"{"disk_hysteresis_percent":0}"#, #"{"disk_hysteresis_percent":85}"#,
                 #"{"disk_used_threshold_percent":true}"#] {
        #expect(throws: ConfigError.self) { try parsePolicy(Array(text.utf8)) }
    }
}

@Test func pendingDiskAlertIsNotSentAfterRecovery() async throws {
    let h = try DiskHarness()
    // Global spacing holds this crossing pending until the next sample.
    var state = h.session.state
    state.lastNotificationAttemptAt = h.clock.date
    try h.directory.writeState(state, durability: .full)
    try h.restart()
    try await h.step(volume(85))
    #expect(h.notifier.submitted.isEmpty)
    try await h.step(volume(82), after: 60)
    #expect(h.session.state.incidents[0].status == .resolved)
    #expect(h.notifier.submitted.isEmpty)
}

@Test func diskUnknownAttemptWaitsSixHoursAfterRestart() async throws {
    let h = try DiskHarness()
    try await h.step(volume(85))
    var state = try #require(try h.directory.readState())
    let attempted = h.clock.date
    state.incidents[0].notification = .inFlight(attemptedAt: attempted)
    try h.directory.writeState(state, durability: .full)
    try h.restart()
    #expect(h.session.state.incidents[0].notification == .unknownAfterRestart(attemptedAt: attempted))
    try await h.step(volume(85), after: 21_599)
    #expect(h.notifier.submitted.count == 1)
    try await h.step(volume(85), after: 1)
    #expect(h.notifier.submitted.count == 2)
}

@Test func nativeHomeVolumeReportsDataAndUnreadablePathIsUnavailable() throws {
    let stats = try #require(collectHomeVolumeStats().value)
    #expect(stats.volume == "/System/Volumes/Data")
    #expect(stats.totalBytes > 0)
    #expect(stats.availableBytes <= stats.totalBytes)
    #expect(collectHomeVolumeStats(home: "/nonexistent-caretaker-volume").value == nil)
    #expect(VolumeStats(volume: "x", totalBytes: 0, availableBytes: 0) == nil)
    #expect(VolumeStats(volume: "x", totalBytes: 10, availableBytes: 11) == nil)
}

@Test func legacyStateWithoutDiskPolicyOrIncidentKindStillLoads() throws {
    var series = Series(policy: .defaults)
    var row = Row(pid: 10)
    series.step([row])
    for _ in 0..<60 { row.disk += 3_000_000; series.step([row]) }
    let incident = try #require(series.tracker.incidents.first)
    let encoded = Data(try jsonDocument(incident))
    var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    object.removeValue(forKey: "kind")
    let old = try stateDecoder().decode(Incident.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(old == incident)
    let oldPolicy = Data(#"{"sample_interval_seconds":10,"sustained_window_seconds":600,"write_threshold_bytes_per_second":250000}"#.utf8)
    #expect(try stateDecoder().decode(WritePolicy.self, from: oldPolicy) == .defaults)
}

@Test func diskAndWritesShareCapacityAndEvictOnlyInactiveHistory() async throws {
    let policy = try WritePolicy(sampleIntervalSeconds: 10, sustainedWindowSeconds: 30,
                                 writeThresholdBytesPerSecond: 1000)
    var series = Series(policy: policy)
    var rows = (0..<100).map { Row(pid: Int32(100 + $0)) }
    series.step(rows)
    for _ in 0..<3 {
        for index in rows.indices { rows[index].disk += 10_000 }
        series.step(rows)
    }
    #expect(series.tracker.incidents.count == 100)
    let h = try DiskHarness(policy: policy)
    var state = h.session.state
    state.incidents = series.tracker.incidents
    try h.directory.writeState(state, durability: .full)
    try h.restart()
    try await h.step(volume(85))
    #expect(h.session.state.incidents.count == 100)
    #expect(h.session.state.incidents.allSatisfy { $0.disk == nil })
    #expect(h.session.state.detector.episodesDeferred == 1)
    state = h.session.state
    let evicted = state.incidents[0].id
    state.incidents[0].status = .resolved
    state.incidents[0].closedAt = h.clock.date
    try h.directory.writeState(state, durability: .full)
    try h.restart()
    try await h.step(volume(85))
    #expect(h.session.state.incidents.count == 100)
    #expect(h.session.state.incidents.contains { $0.disk != nil && $0.status == .active })
    #expect(!h.session.state.incidents.contains { $0.id == evicted })
}

@Test func volumeUsageMatchesDfWithReservedOrSharedSpace() throws {
    let stats = try #require(VolumeStats(volume: "fixture", totalBytes: 1000, availableBytes: 150, usedBytes: 600))
    #expect(stats.usedPercent == 80)
    #expect(stats.availableBytes == 150)
    #expect(VolumeStats(volume: "fixture", totalBytes: 1000, availableBytes: 0, usedBytes: 1000)?.usedPercent == 100)
}
