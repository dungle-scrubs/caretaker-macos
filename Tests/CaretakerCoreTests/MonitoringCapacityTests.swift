import Foundation
import Testing
@testable import CaretakerCore

@Test func exitedCandidatesFreeSlotsBeforePreviouslyIdleWritersStart() throws {
    let policy = try WritePolicy(sampleIntervalSeconds: 10, sustainedWindowSeconds: 30,
                                 writeThresholdBytesPerSecond: 1_000)
    var tracker = EpisodeTracker(policy: policy)
    var clock = SnapshotClock()
    var oldWriters = (0..<512).map { Row(pid: Int32(1_000 + $0)) }
    var idle = (0..<400).map { Row(pid: Int32(2_000 + $0)) }
    let baseline = clock.next(oldWriters + idle)
    _ = tracker.observe(derive(previous: nil, current: baseline, sequence: 1))
    for i in oldWriters.indices { oldWriters[i].disk = 1 }
    let writing = clock.next(oldWriters + idle)
    _ = tracker.observe(derive(previous: baseline, current: writing, sequence: 2))
    #expect(tracker.coverage.candidates == 512)
    #expect(tracker.coverage.candidatesDropped == 0)
    oldWriters = Array(oldWriters.suffix(112))
    for i in oldWriters.indices { oldWriters[i].disk = 2 }
    for i in idle.indices { idle[i].disk = 1 }
    let replacement = clock.next(oldWriters + idle)
    _ = tracker.observe(derive(previous: writing, current: replacement, sequence: 3))
    #expect(tracker.coverage.candidates == 512)
    #expect(tracker.coverage.candidatesDropped == 0)
    #expect(tracker.incidents.isEmpty)
}

// Seam (machine-made): public derive -> EpisodeTracker.observe under candidate-table pressure.

private let pressurePolicy = try! WritePolicy(sampleIntervalSeconds: 10, sustainedWindowSeconds: 30,
                                              writeThresholdBytesPerSecond: 1_000)

/// Opens one active incident for pid 42 in a separate tracker and returns it for restoring.
private func activeIncidentFor42() throws -> Incident {
    var series = Series(policy: pressurePolicy)
    var row = Row(pid: 42)
    series.step([row])
    _ = series.writes(&row, disk: [10_000, 10_000, 10_000])
    return try #require(series.active.first)
}

@Test func thirteenSimultaneousWritersStillDropExactlyOne() {
    var series = Series(policy: pressurePolicy)
    var rows = (0..<513).map { Row(pid: Int32(5_000 + $0)) }
    series.step(rows)
    for index in rows.indices { rows[index].disk += 1 }
    series.step(rows)
    #expect(series.tracker.coverage.candidates == 512)
    #expect(series.tracker.coverage.candidatesDropped == 1)
}

@Test func protectedActiveIdentityIsAdmittedBeforeOrdinaryWriters() throws {
    let incident = try activeIncidentFor42()
    var series = Series(policy: pressurePolicy, restoring: [incident])
    var active = Row(pid: 42)
    var others = (0..<512).map { Row(pid: Int32(6_000 + $0)) }
    series.step(others) // baseline for the ordinary writers; the restored identity is not yet observed
    // 512 ordinary writers and the restored active identity arrive together, the active one listed last.
    var opened: [UUID] = []
    for _ in 0..<4 {
        active.disk += 10_000
        for index in others.indices { others[index].disk += 1 }
        opened += series.step(others + [active]).opened
        #expect(series.tracker.coverage.candidates == 512)
        #expect(series.tracker.coverage.candidatesDropped == 1) // one ordinary writer, never the active one
    }
    #expect(opened.isEmpty) // deduplicated by the restored incident
    #expect(series.tracker.incidents.map(\.id) == [incident.id])
    #expect(series.tracker.incidents[0].status == .active)
    #expect(series.tracker.incidents[0].writes?.condition == .writing)
    // Its window survived pressure: 3 measured 10,000 B intervals after its own baseline.
    #expect(series.tracker.incidents[0].writes?.latestEvidence.first?.accountedBytes == 30_000)
}

@Test func displacementEvictsTheSmallestSingleMetricVolumeAndIsExposed() throws {
    let incident = try activeIncidentFor42()
    var series = Series(policy: pressurePolicy, restoring: [incident])
    // X writes 100 B of each metric (sum 200, largest 100); Y writes 150 B disk only (sum 150, largest 150).
    var x = Row(pid: 100)
    var y = Row(pid: 101)
    var others = (0..<510).map { Row(pid: Int32(7_000 + $0)) }
    series.step([x, y] + others)
    x.disk += 100
    x.logical += 100
    y.disk += 150
    for index in others.indices { others[index].disk += 1_000 }
    series.step([x, y] + others)
    #expect(series.tracker.coverage.candidates == 512)

    // The active identity appears while the table is full and displaces one candidate.
    var active = Row(pid: 42)
    series.step([active, x, y] + others)
    #expect(series.tracker.coverage.candidates == 512)
    #expect(series.tracker.coverage.candidatesDropped == 1) // displaced coverage is reported, not hidden

    // X and Y now both write at the threshold. Only the retained one can complete a window.
    for _ in 0..<3 {
        active.disk += 1
        x.disk += 10_000
        y.disk += 10_000
        for index in others.indices { others[index].disk += 1 }
        series.step([active, x, y] + others)
    }
    let pids = series.tracker.incidents.filter { $0.status == .active }.compactMap(\.writes?.process.identity.pid).sorted()
    #expect(pids == [42, 101])
}
