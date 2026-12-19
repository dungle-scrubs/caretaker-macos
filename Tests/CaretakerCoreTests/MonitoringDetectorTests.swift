import Foundation
import Testing
@testable import CaretakerCore

// Seam (machine-made): EpisodeTracker.observe fed by the public derive() over literal snapshots.
// Policy for worked cases: 10 s samples, 30 s sustained window, 1,000 B/s threshold. Every expected
// value below is worked by hand from these numbers.

private let policy = try! WritePolicy(sampleIntervalSeconds: 10, sustainedWindowSeconds: 30,
                                      writeThresholdBytesPerSecond: 1_000)

/// Derives consecutive literal snapshots like the monitor does and feeds the tracker.
struct Series {
    var tracker: EpisodeTracker
    var clock = SnapshotClock()
    var previous: Snapshot?

    init(policy: WritePolicy = policy, restoring: [Incident] = []) {
        tracker = EpisodeTracker(policy: policy, restoring: restoring)
    }

    @discardableResult
    mutating func step(_ rows: [Row], seconds: UInt64 = 10, slept: UInt64 = 0) -> EpisodeTransitions {
        let snapshot = clock.next(rows, seconds: seconds, slept: slept)
        let observation = derive(previous: previous, current: snapshot, sequence: clock.sequence)
        previous = snapshot
        return tracker.observe(observation)
    }

    /// Steps one process whose counters grow by the given amounts per interval.
    mutating func writes(_ row: inout Row, disk: [UInt64], logical: [UInt64]? = nil) -> [EpisodeTransitions] {
        var results: [EpisodeTransitions] = []
        for (index, amount) in disk.enumerated() {
            row.disk += amount
            row.logical += logical?[index] ?? 0
            results.append(step([row]))
        }
        return results
    }

    var active: [Incident] { tracker.incidents.filter { $0.status == .active } }
}

@Test func steadyWritesQualifyOnlyAfterTheFullWindow() throws {
    var series = Series()
    var row = Row(pid: 42)
    series.step([row]) // baseline
    // 10,000 B per 10 s = 1,000 B/s, exactly the threshold.
    let results = series.writes(&row, disk: [10_000, 10_000, 10_000])
    #expect(results[0].opened.isEmpty && results[1].opened.isEmpty) // 10 s, 20 s: too short
    #expect(results[2].opened.count == 1)                          // 30 s covered
    let incident = try #require(series.tracker.incidents.first)
    #expect(incident.status == .active)
    #expect(incident.writes?.process.identity.pid == 42)
    #expect(incident.writes?.process.name == "writer?")
    #expect(incident.notification == .pending(.queued))
    let evidence = try #require(incident.writes?.openingEvidence.first)
    #expect(incident.writes?.openingEvidence.count == 1)
    #expect(evidence.metric == .diskIO)
    #expect(evidence.accountedBytes == 30_000)
    #expect(evidence.measuredSeconds == 30)
    #expect(evidence.activeSeconds == 30)
    #expect(evidence.averageBytesPerSecond == 1_000)
    #expect(evidence.intervalCount == 3)
    #expect(evidence.windowEnd.timeIntervalSince(evidence.windowStart) == 30)

    // Ongoing writes keep the one incident; the latest window trims to whole intervals >= 30 s.
    let more = series.writes(&row, disk: [20_000, 20_000])
    #expect(more.allSatisfy { $0.opened.isEmpty })
    #expect(series.tracker.incidents.count == 1)
    let latest = try #require(series.tracker.incidents[0].writes?.latestEvidence.first)
    #expect(latest.accountedBytes == 50_000) // 10,000 + 20,000 + 20,000 over the last 3 intervals
    #expect(latest.intervalCount == 3)
    #expect(series.tracker.incidents[0].writes?.condition == .writing)
}

@Test func belowThresholdNeverQualifies() {
    var series = Series()
    var row = Row(pid: 42)
    series.step([row])
    // 9,990 B per 10 s = 999 B/s.
    _ = series.writes(&row, disk: Array(repeating: 9_990, count: 8))
    #expect(series.tracker.incidents.isEmpty)
}

@Test func burstThenSilenceIsNotSustained() {
    var series = Series()
    var row = Row(pid: 42)
    series.step([row])
    // 40,000 B in one interval then silence: 30 s average 1,333 B/s, but only 10 of 30 s active.
    _ = series.writes(&row, disk: [40_000, 0, 0, 0, 0])
    #expect(series.tracker.incidents.isEmpty)
    // Two of three intervals active (20 of 30 s) with 1,333 B/s does qualify.
    var other = Series()
    var row2 = Row(pid: 43)
    other.step([row2])
    let results = other.writes(&row2, disk: [20_000, 20_000, 0])
    #expect(results[2].opened.count == 1)
}

@Test func measuredZeroCountsAsQuietButUnavailableIsAGap() throws {
    var series = Series()
    var row = Row(pid: 42, logical: 1_000)
    series.step([row])
    _ = series.writes(&row, disk: [10_000, 10_000, 10_000])
    let id = try #require(series.active.first?.id)
    // Five measured zero intervals: 50 s quiet, not yet 60.
    let quiet = series.writes(&row, disk: [0, 0, 0, 0, 0])
    #expect(quiet.allSatisfy { $0.resolved.isEmpty })
    #expect(series.tracker.incidents[0].writes?.condition == .quiet(measuredSeconds: 50))
    // The logical counter goes backwards: unavailable, so nothing is concluded and the quiet run restarts.
    row.logical = 500
    #expect(series.step([row]).resolved.isEmpty)
    #expect(series.tracker.incidents[0].writes?.condition == .observationGap(.counterDecreased))
    #expect(series.tracker.incidents[0].status == .active)
    // Six fresh measured quiet intervals (60 s) close it.
    let closing = series.writes(&row, disk: [0, 0, 0, 0, 0, 0])
    #expect(closing[4].resolved.isEmpty)
    #expect(closing[5].resolved == [id])
    #expect(series.tracker.incidents[0].status == .resolved)
    #expect(series.tracker.incidents[0].closedAt != nil)
}

@Test func quietCloseClearsWindowsSoOldEvidenceCannotReopen() {
    var series = Series()
    var row = Row(pid: 42)
    series.step([row])
    // Two big intervals (80,000 B) then six quiet ones close the incident.
    _ = series.writes(&row, disk: [40_000, 40_000, 10_000])
    _ = series.writes(&row, disk: [0, 0, 0, 0, 0, 0])
    #expect(series.tracker.incidents.map(\.status) == [.resolved])
    // Without clearing, one new 30,000 B interval plus retained zeros could look sustained again.
    let resumed = series.writes(&row, disk: [10_000, 10_000])
    #expect(resumed.allSatisfy { $0.opened.isEmpty })
    let third = series.writes(&row, disk: [10_000])
    #expect(third[0].opened.count == 1)
    #expect(series.tracker.incidents.map(\.status) == [.resolved, .active])
}

@Test func reusedPIDStartsAFreshBaseline() {
    var series = Series()
    var old = Row(pid: 42, start: 7)
    series.step([old])
    _ = series.writes(&old, disk: [10_000, 10_000]) // 20 s of evidence for the old identity
    var reused = Row(pid: 42, start: 8, disk: old.disk + 10_000)
    series.step([reused]) // new identity: baseline, no rate
    let results = series.writes(&reused, disk: [10_000, 10_000])
    #expect(results.allSatisfy { $0.opened.isEmpty }) // only 20 s for the new identity
    let third = series.writes(&reused, disk: [10_000])
    #expect(third[0].opened.count == 1)
    #expect(series.tracker.incidents.map(\.writes?.process.identity.startMicroseconds) == [8])
}

@Test func sleepGapRestartsContinuity() {
    var series = Series()
    var row = Row(pid: 42)
    series.step([row])
    _ = series.writes(&row, disk: [10_000, 10_000])
    row.disk += 10_000
    series.step([row], slept: 120) // sleep gap: suppressed, evidence cleared
    let results = series.writes(&row, disk: [10_000, 10_000])
    #expect(results.allSatisfy { $0.opened.isEmpty })
    #expect(series.writes(&row, disk: [10_000])[0].opened.count == 1)
}

@Test func logicalDecreaseClearsOnlyItsOwnWindow() throws {
    var series = Series()
    var row = Row(pid: 42)
    series.step([row])
    _ = series.writes(&row, disk: [10_000, 10_000], logical: [10_000, 10_000])
    row.disk += 10_000
    row.logical = 5 // decreased
    let third = series.step([row])
    #expect(third.opened.count == 1)
    let incident = try #require(series.tracker.incidents.first)
    #expect(incident.writes?.openingEvidence.map(\.metric) == [.diskIO])

    // Both metrics qualifying at once produce one incident with two separate quantities.
    var both = Series()
    var row2 = Row(pid: 43)
    both.step([row2])
    _ = both.writes(&row2, disk: [10_000, 10_000, 10_000], logical: [20_000, 20_000, 20_000])
    let combined = try #require(both.tracker.incidents.first)
    #expect(both.tracker.incidents.count == 1)
    #expect(combined.writes?.openingEvidence.map(\.metric) == [.diskIO, .logical])
    #expect(combined.writes?.openingEvidence.map(\.accountedBytes) == [30_000, 60_000])
}

@Test func absenceIsAGapThenObservationEndedAfterAWindow() throws {
    var series = Series()
    var row = Row(pid: 42)
    let bystander = Row(pid: 7)
    series.step([row, bystander])
    for _ in 0..<3 {
        row.disk += 10_000
        series.step([row, bystander])
    }
    let id = try #require(series.active.first?.id)
    // Absent while sampling continues: 10 s, 20 s not observed.
    series.step([bystander])
    series.step([bystander])
    #expect(series.tracker.incidents[0].writes?.condition == .notObserved(measuredSeconds: 20))
    #expect(series.tracker.incidents[0].status == .active)
    let ended = series.step([bystander]) // 30 s = one sustained window
    #expect(ended.observationEnded == [id])
    #expect(series.tracker.incidents[0].status == .observationEnded)

    // Reappearance needs a full new window and is a new episode.
    series.step([row, bystander])
    let back = series.writes(&row, disk: [10_000, 10_000, 10_000])
    #expect(back[1].opened.isEmpty)
    #expect(back[2].opened.count == 1)
    #expect(series.tracker.incidents.map(\.status) == [.observationEnded, .active])
}

@Test func candidateTableIsBoundedAndExposed() {
    var series = Series()
    var rows = (0..<513).map { Row(pid: Int32(1_000 + $0)) }
    series.step(rows)
    for index in rows.indices { rows[index].disk += 1 }
    series.step(rows)
    #expect(series.tracker.coverage.candidates == 512)
    #expect(series.tracker.coverage.candidatesDropped == 1)
}

@Test func historyEvictsOldestInactiveAndDefersWhenAllActive() throws {
    var series = Series()
    var rows = (0..<101).map { Row(pid: Int32(2_000 + $0)) }
    series.step(rows)
    func write(_ pids: Range<Int>, _ amount: UInt64) -> EpisodeTransitions {
        for index in pids { rows[index].disk += amount }
        return series.step(rows)
    }
    _ = write(0..<101, 10_000)
    _ = write(0..<101, 10_000)
    let full = write(0..<101, 10_000)
    #expect(full.opened.count == 100)
    #expect(series.tracker.coverage.episodesDeferred == 1)
    #expect(series.tracker.incidents.count == 100)
    let deferredPID = rows.map(\.pid).first { pid in !series.tracker.incidents.contains { $0.writes?.process.identity.pid == pid } }
    let deferredIndex = try #require(rows.firstIndex { $0.pid == deferredPID })

    // Everyone else goes quiet for 60 s; the deferred writer keeps going and then gets the oldest
    // inactive slot.
    var opened: [UUID] = []
    var evicted: [UUID] = []
    for _ in 0..<6 {
        rows[deferredIndex].disk += 10_000
        let result = series.step(rows)
        opened += result.opened
        evicted += result.evicted
    }
    #expect(opened.count == 1)
    #expect(evicted.count == 1)
    #expect(series.tracker.incidents.count == 100)
    #expect(series.tracker.incidents.filter { $0.status == .active }.map(\.writes?.process.identity.pid) == [deferredPID])
    #expect(series.tracker.coverage.episodesDeferred == 0)
}

@Test func restoredActiveIncidentIsNotReopenedOrArchivedByRestart() throws {
    var first = Series()
    var row = Row(pid: 42)
    first.step([row])
    _ = first.writes(&row, disk: [10_000, 10_000, 10_000])
    let restored = first.tracker.incidents
    #expect(restored.count == 1)

    // A new monitor: fresh baseline, same identity still writing.
    var second = Series(restoring: restored)
    second.clock = first.clock
    second.step([row])
    #expect(second.tracker.incidents[0].writes?.condition == .observationGap(.baselineSample))
    let results = second.writes(&row, disk: [10_000, 10_000, 10_000, 10_000])
    #expect(results.allSatisfy { $0.opened.isEmpty })
    #expect(second.tracker.incidents.count == 1)
    #expect(second.tracker.incidents[0].id == restored[0].id)
    #expect(second.tracker.incidents[0].status == .active)
    #expect(second.tracker.incidents[0].writes?.condition == .writing)
}

@Test func intervalCapSuppressesAnUnsupportedConclusionAndIsExposed() throws {
    // Policy expects 10 s samples over a 1,200 s window (120 intervals). Samples arriving every 1 s
    // would need 1,200 intervals, beyond the 128-interval cap, so the window can never cover 1,200 s.
    let wide = try WritePolicy(sampleIntervalSeconds: 10, sustainedWindowSeconds: 1_200,
                               writeThresholdBytesPerSecond: 1_000)
    var series = Series(policy: wide)
    var row = Row(pid: 42)
    series.step([row], seconds: 1)
    for _ in 0..<200 {
        row.disk += 1_000_000
        series.step([row], seconds: 1)
    }
    #expect(series.tracker.incidents.isEmpty)
    // Both metric windows hit the cap: disk (writing) and logical (measured zeros).
    #expect(series.tracker.coverage.evidenceCapacityLimited == 2)
}
