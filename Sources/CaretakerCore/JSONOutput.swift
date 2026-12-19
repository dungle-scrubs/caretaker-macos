import Foundation

// JSON shape: every derived quantity carries its unit in the key name. A rate is
// {"value": number|null, "unavailableReason": string|null}; a system metric is
// {"available": bool, "value": ...|null, "error": {...}|null}. Keys are snake_case.

extension Rate: Encodable {
    private enum Keys: String, CodingKey { case value, unavailableReason }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .value(let value):
            try container.encode(value, forKey: .value)
            try container.encodeNil(forKey: .unavailableReason)
        case .unavailable(let reason):
            try container.encodeNil(forKey: .value)
            try container.encode(reason, forKey: .unavailableReason)
        }
    }
}

extension Metric: Encodable where Value: Encodable {
    private enum Keys: String, CodingKey { case available, value, error }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .available(let value):
            try container.encode(true, forKey: .available)
            try container.encode(value, forKey: .value)
            try container.encodeNil(forKey: .error)
        case .unavailable(let error):
            try container.encode(false, forKey: .available)
            try container.encodeNil(forKey: .value)
            try container.encode(error, forKey: .error)
        }
    }
}

private struct SampleDocument: Encodable {
    struct Interval: Encodable {
        let status: String
        @ExplicitNull var awakeSeconds: Double?
        @ExplicitNull var continuousSeconds: Double?
        @ExplicitNull var ratesUnavailableReason: RateReason?
    }

    struct Collection: Encodable {
        let scope = nativeCollectionScopeDescription
        @ExplicitNull var wallMilliseconds: Double?
        let callingThreadCPUMilliseconds: Double
    }

    struct System: Encodable {
        let cpuBusyPercent: Rate
        let cpuTicks: Metric<CPUTicks>
        let pageSizeBytes: Metric<UInt64>
        let vmCounters: Metric<VMCounters>
        let compressorBytes: Metric<UInt64>
        let swapInBytesPerSecond: Rate
        let swapOutBytesPerSecond: Rate
        let swapUsedBytes: Metric<UInt64>
        let rootFilesystemAvailableBytes: Metric<UInt64>
    }

    struct Process: Encodable {
        let pid: Int32
        let ppid: Int32
        let uid: UInt32
        let name: String
        let startSeconds: UInt64
        let startMicroseconds: UInt64
        let startMachTicks: UInt64
        let sampleMachTicks: UInt64
        let userTimeMachTicks: UInt64
        let systemTimeMachTicks: UInt64
        let physFootprintBytes: UInt64
        let residentBytes: UInt64
        let diskioBytesWritten: UInt64
        let logicalWritesBytes: UInt64
        let cpuPercentOfOneCore: Rate
        let diskWriteBytesPerSecond: Rate
        let logicalWriteBytesPerSecond: Rate
    }

    let sequence: Int
    let timestampUtc: String
    let machTimebase: [String: UInt32]
    let interval: Interval
    let collection: Collection
    let coverage: Coverage
    let system: System
    let processes: [Process]
}

/// What the native collection cost covers. Not total process overhead.
public let nativeCollectionScopeDescription =
    "native collection call only: PID enumeration, per-process info and rusage, system statistics"

private func seconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1e9 }

public func timestampText(_ date: Date) -> String {
    Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
}

func collectionWallMilliseconds(_ snapshot: Snapshot) -> Double? {
    snapshot.timebase.nanoseconds(snapshot.collectionWallTicks).map { Double($0) / 1e6 }
}

public func jsonLine(_ observation: Observation) throws -> [UInt8] {
    let snapshot = observation.snapshot
    let interval: SampleDocument.Interval
    switch observation.interval {
    case .baseline:
        interval = .init(status: "baseline", awakeSeconds: nil, continuousSeconds: nil,
                         ratesUnavailableReason: .baselineSample)
    case .measured(let awake, let continuous):
        interval = .init(status: "measured", awakeSeconds: seconds(awake), continuousSeconds: seconds(continuous),
                         ratesUnavailableReason: nil)
    case .suppressed(let reason):
        interval = .init(status: "suppressed", awakeSeconds: nil, continuousSeconds: nil,
                         ratesUnavailableReason: reason)
    }
    let system = observation.system
    let document = SampleDocument(
        sequence: observation.sequence,
        timestampUtc: timestampText(snapshot.timestamp),
        machTimebase: ["numer": snapshot.timebase.numer, "denom": snapshot.timebase.denom],
        interval: interval,
        collection: .init(wallMilliseconds: collectionWallMilliseconds(snapshot),
                          callingThreadCPUMilliseconds: Double(snapshot.collectionThreadCPUNanoseconds) / 1e6),
        coverage: snapshot.coverage,
        system: .init(cpuBusyPercent: system.cpuBusyPercent, cpuTicks: system.raw.cpuTicks,
                      pageSizeBytes: system.raw.pageSizeBytes, vmCounters: system.raw.vm,
                      compressorBytes: system.compressorBytes,
                      swapInBytesPerSecond: system.swapInBytesPerSecond,
                      swapOutBytesPerSecond: system.swapOutBytesPerSecond,
                      swapUsedBytes: system.raw.swapUsedBytes,
                      rootFilesystemAvailableBytes: system.raw.rootAvailableBytes),
        processes: observation.processes.map { row in
            let s = row.sample
            return .init(pid: s.identity.pid, ppid: s.ppid, uid: s.uid, name: s.name,
                         startSeconds: s.identity.startSeconds, startMicroseconds: s.identity.startMicroseconds,
                         startMachTicks: s.identity.startAbsoluteTicks, sampleMachTicks: s.sampleAbsoluteTicks,
                         userTimeMachTicks: s.userTimeTicks, systemTimeMachTicks: s.systemTimeTicks,
                         physFootprintBytes: s.footprintBytes, residentBytes: s.residentBytes,
                         diskioBytesWritten: s.diskWrittenBytes, logicalWritesBytes: s.logicalWriteBytes,
                         cpuPercentOfOneCore: row.cpuPercentOfOneCore,
                         diskWriteBytesPerSecond: row.diskWriteBytesPerSecond,
                         logicalWriteBytesPerSecond: row.logicalWriteBytesPerSecond)
        })
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(document)
    data.append(0x0A)
    return Array(data)
}
