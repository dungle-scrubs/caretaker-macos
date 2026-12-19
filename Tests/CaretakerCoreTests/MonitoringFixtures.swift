import Foundation
@testable import CaretakerCore

/// Cumulative counters for one process in one sample.
struct Row {
    var pid: Int32
    var start: UInt64 = 7
    var disk: UInt64 = 0
    var logical: UInt64 = 0
    var name = "writer\u{1B}"
}

/// Literal snapshots with a host timebase of 125/3 (24e6 ticks per second). Timestamps follow
/// continuous time, so a simulated sleep moves the wall clock too.
struct SnapshotClock {
    static let timebase = Timebase(numer: 125, denom: 3)
    static let ticksPerSecond: UInt64 = 24_000_000
    var awakeSeconds: UInt64 = 1_000
    var continuousSeconds: UInt64 = 1_000
    var sequence = 0

    var date: Date { Date(timeIntervalSince1970: Double(continuousSeconds)) }

    mutating func next(_ rows: [Row], seconds: UInt64 = 10, slept: UInt64 = 0,
                       homeVolume: Metric<VolumeStats> = .available(VolumeStats(
                        volume: "/System/Volumes/Data", totalBytes: 1000, availableBytes: 500)!)) -> Snapshot {
        awakeSeconds += seconds
        continuousSeconds += seconds + slept
        sequence += 1
        let ticks = awakeSeconds * Self.ticksPerSecond
        let processes = rows.map { row in
            ProcessSample(identity: ProcessIdentity(pid: row.pid, startSeconds: 1_700_000_000,
                                                    startMicroseconds: row.start, startAbsoluteTicks: 9),
                          ppid: 1, uid: 501, name: row.name, userTimeTicks: 0, systemTimeTicks: 0,
                          footprintBytes: 0, residentBytes: 0, diskWrittenBytes: row.disk,
                          logicalWriteBytes: row.logical, sampleAbsoluteTicks: ticks)
        }
        return Snapshot(timestamp: date, timebase: Self.timebase, boundaryAbsoluteTicks: ticks,
                        boundaryContinuousTicks: continuousSeconds * Self.ticksPerSecond,
                        collectionWallTicks: 0, collectionThreadCPUNanoseconds: 0, coverage: .empty,
                        system: SystemSample(pageSizeBytes: .available(16_384),
                                             vm: .available(VMCounters(swapinPages: 0, swapoutPages: 0,
                                                                       compressorPages: 0)),
                                             cpuTicks: .available(CPUTicks(user: 0, system: 0, idle: 0, nice: 0)),
                                             swapUsedBytes: .available(0), rootAvailableBytes: .available(0), homeVolume: homeVolume),
                        processes: processes)
    }
}
