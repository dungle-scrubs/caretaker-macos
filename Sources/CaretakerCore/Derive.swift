import Foundation

/// Why a rate has no value. Each case names one rule.
public enum RateReason: String, Sendable, Equatable, Encodable {
    /// No previous sample exists yet.
    case baselineSample = "baseline_sample"
    /// No process with the same PID and start identity was in the previous sample.
    case newIdentity = "new_identity"
    /// Sample boundary clocks did not advance (zero or negative awake interval).
    case clockInvalidInterval = "clock_invalid_interval"
    /// Continuous time exceeded awake time by more than one second: the host slept.
    case clockSleepGap = "clock_sleep_gap"
    /// This row's own sample timestamps did not advance.
    case nonPositiveInterval = "non_positive_interval"
    /// The counter is lower than in the previous sample.
    case counterDecreased = "counter_decreased"
    /// Mach-to-nanosecond conversion exceeded 64 bits.
    case conversionOverflow = "conversion_overflow"
    /// The underlying system metric was unavailable in this or the previous sample.
    case inputUnavailable = "input_unavailable"
    /// The host CPU tick total did not advance.
    case noTicksElapsed = "no_ticks_elapsed"
}

public enum Rate: Sendable, Equatable {
    case value(Double)
    case unavailable(RateReason)

    public var value: Double? {
        if case .value(let value) = self { return value }
        return nil
    }

    public var reason: RateReason? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// Whether this sample's boundary interval can carry rates.
public enum IntervalStatus: Sendable, Equatable {
    case baseline
    case measured(awakeNanoseconds: UInt64, continuousNanoseconds: UInt64)
    case suppressed(RateReason)
}

/// A non-wrapping counter change over one row's own sample interval, or why it has none.
public enum CounterDelta: Sendable, Equatable {
    case measured(bytes: UInt64, elapsedNanoseconds: UInt64)
    case unavailable(RateReason)

    /// Bytes per second over the measured interval.
    public var rate: Rate {
        switch self {
        case .measured(let bytes, let elapsed): return finite(Double(bytes) * 1e9 / Double(elapsed))
        case .unavailable(let reason): return .unavailable(reason)
        }
    }
}

public struct ProcessObservation: Sendable, Equatable {
    public let sample: ProcessSample
    /// Process-accounted disk I/O write change.
    public let diskWrite: CounterDelta
    /// Internal-storage logical write accounting change. Not file growth.
    public let logicalWrite: CounterDelta
    /// CPU time over the row's own interval as a percentage of one core; may exceed 100.
    public let cpuPercentOfOneCore: Rate

    /// Process-accounted disk I/O write bytes per second.
    public var diskWriteBytesPerSecond: Rate { diskWrite.rate }
    /// Internal-storage logical write accounting change per second. Not file growth.
    public var logicalWriteBytesPerSecond: Rate { logicalWrite.rate }
}

public struct SystemObservation: Sendable, Equatable {
    public let raw: SystemSample
    public let cpuBusyPercent: Rate
    public let compressorBytes: Metric<UInt64>
    public let swapInBytesPerSecond: Rate
    public let swapOutBytesPerSecond: Rate
}

public struct Observation: Sendable, Equatable {
    public let sequence: Int
    public let snapshot: Snapshot
    public let interval: IntervalStatus
    public let system: SystemObservation
    public let processes: [ProcessObservation]
}

/// Continuous time may exceed awake time by this much before a sample counts as a sleep gap.
public let sleepGapToleranceNanoseconds: UInt64 = 1_000_000_000

/// Derives rates from the current snapshot and, at most, the one before it.
public func derive(previous: Snapshot?, current: Snapshot, sequence: Int) -> Observation {
    let interval = intervalStatus(previous: previous, current: current)
    let timebase = current.timebase

    let system: SystemObservation
    let processes: [ProcessObservation]
    switch (interval, previous) {
    case (.measured(let awake, _), .some(let previous)):
        system = measuredSystem(previous: previous.system, current: current.system, elapsedNanoseconds: awake)
        let prior = Dictionary(previous.processes.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        processes = current.processes.map { sample in
            guard let before = prior[sample.identity] else { return unavailable(sample, .newIdentity) }
            return measuredProcess(before: before, after: sample, timebase: timebase)
        }
    case (.suppressed(let reason), _):
        system = unavailableSystem(current.system, reason)
        processes = current.processes.map { unavailable($0, reason) }
    default:
        system = unavailableSystem(current.system, .baselineSample)
        processes = current.processes.map { unavailable($0, .baselineSample) }
    }
    return Observation(sequence: sequence, snapshot: current, interval: interval,
                       system: system, processes: processes)
}

private func intervalStatus(previous: Snapshot?, current: Snapshot) -> IntervalStatus {
    guard let previous else { return .baseline }
    guard current.boundaryAbsoluteTicks > previous.boundaryAbsoluteTicks,
          current.boundaryContinuousTicks >= previous.boundaryContinuousTicks
    else { return .suppressed(.clockInvalidInterval) }
    let timebase = current.timebase
    guard let awake = timebase.nanoseconds(current.boundaryAbsoluteTicks - previous.boundaryAbsoluteTicks),
          let continuous = timebase.nanoseconds(current.boundaryContinuousTicks - previous.boundaryContinuousTicks)
    else { return .suppressed(.conversionOverflow) }
    if continuous > awake && continuous - awake > sleepGapToleranceNanoseconds {
        return .suppressed(.clockSleepGap)
    }
    return .measured(awakeNanoseconds: awake, continuousNanoseconds: continuous)
}

/// Non-wrapping counter delta.
private func delta(_ before: UInt64, _ after: UInt64) -> UInt64? {
    after >= before ? after - before : nil
}

private func perSecond(_ before: UInt64, _ after: UInt64, scale: UInt64 = 1, elapsedNanoseconds: UInt64) -> Rate {
    guard let change = delta(before, after) else { return .unavailable(.counterDecreased) }
    let (scaled, overflow) = change.multipliedReportingOverflow(by: scale)
    guard !overflow else { return .unavailable(.conversionOverflow) }
    return finite(Double(scaled) * 1e9 / Double(elapsedNanoseconds))
}

private func finite(_ value: Double) -> Rate {
    value.isFinite ? .value(value) : .unavailable(.conversionOverflow)
}

private func measuredProcess(before: ProcessSample, after: ProcessSample, timebase: Timebase) -> ProcessObservation {
    guard after.sampleAbsoluteTicks > before.sampleAbsoluteTicks else {
        return unavailable(after, .nonPositiveInterval)
    }
    guard let elapsed = timebase.nanoseconds(after.sampleAbsoluteTicks - before.sampleAbsoluteTicks) else {
        return unavailable(after, .conversionOverflow)
    }
    let cpu: Rate
    let (beforeCPU, beforeOverflow) = before.userTimeTicks.addingReportingOverflow(before.systemTimeTicks)
    let (afterCPU, afterOverflow) = after.userTimeTicks.addingReportingOverflow(after.systemTimeTicks)
    if beforeOverflow || afterOverflow {
        cpu = .unavailable(.conversionOverflow)
    } else if let change = delta(beforeCPU, afterCPU) {
        if let cpuNanoseconds = timebase.nanoseconds(change) {
            cpu = finite(Double(cpuNanoseconds) * 100 / Double(elapsed))
        } else {
            cpu = .unavailable(.conversionOverflow)
        }
    } else {
        cpu = .unavailable(.counterDecreased)
    }
    return ProcessObservation(
        sample: after,
        diskWrite: counterDelta(before.diskWrittenBytes, after.diskWrittenBytes, elapsedNanoseconds: elapsed),
        logicalWrite: counterDelta(before.logicalWriteBytes, after.logicalWriteBytes, elapsedNanoseconds: elapsed),
        cpuPercentOfOneCore: cpu)
}

private func counterDelta(_ before: UInt64, _ after: UInt64, elapsedNanoseconds: UInt64) -> CounterDelta {
    guard let change = delta(before, after) else { return .unavailable(.counterDecreased) }
    return .measured(bytes: change, elapsedNanoseconds: elapsedNanoseconds)
}

private func unavailable(_ sample: ProcessSample, _ reason: RateReason) -> ProcessObservation {
    ProcessObservation(sample: sample, diskWrite: .unavailable(reason), logicalWrite: .unavailable(reason),
                       cpuPercentOfOneCore: .unavailable(reason))
}

private func unavailableSystem(_ system: SystemSample, _ reason: RateReason) -> SystemObservation {
    SystemObservation(raw: system, cpuBusyPercent: .unavailable(reason), compressorBytes: compressorBytes(system),
                      swapInBytesPerSecond: .unavailable(reason), swapOutBytesPerSecond: .unavailable(reason))
}

private func measuredSystem(previous: SystemSample, current: SystemSample,
                            elapsedNanoseconds: UInt64) -> SystemObservation {
    let busy: Rate
    if let before = previous.cpuTicks.value, let after = current.cpuTicks.value {
        busy = cpuBusy(before: before, after: after)
    } else {
        busy = .unavailable(.inputUnavailable)
    }
    let swapIn: Rate, swapOut: Rate
    if let before = previous.vm.value, let after = current.vm.value, let pageSize = current.pageSizeBytes.value {
        swapIn = perSecond(before.swapinPages, after.swapinPages, scale: pageSize, elapsedNanoseconds: elapsedNanoseconds)
        swapOut = perSecond(before.swapoutPages, after.swapoutPages, scale: pageSize,
                            elapsedNanoseconds: elapsedNanoseconds)
    } else {
        swapIn = .unavailable(.inputUnavailable)
        swapOut = .unavailable(.inputUnavailable)
    }
    return SystemObservation(raw: current, cpuBusyPercent: busy, compressorBytes: compressorBytes(current),
                             swapInBytesPerSecond: swapIn, swapOutBytesPerSecond: swapOut)
}

/// Busy share of all host CPU ticks. Any decreasing state (including 32-bit wrap) is unavailable.
private func cpuBusy(before: CPUTicks, after: CPUTicks) -> Rate {
    guard let user = delta(UInt64(before.user), UInt64(after.user)),
          let system = delta(UInt64(before.system), UInt64(after.system)),
          let idle = delta(UInt64(before.idle), UInt64(after.idle)),
          let nice = delta(UInt64(before.nice), UInt64(after.nice))
    else { return .unavailable(.counterDecreased) }
    let busy = user + system + nice
    let total = busy + idle
    guard total > 0 else { return .unavailable(.noTicksElapsed) }
    return finite(Double(busy) * 100 / Double(total))
}

private func compressorBytes(_ system: SystemSample) -> Metric<UInt64> {
    switch (system.vm, system.pageSizeBytes) {
    case (.unavailable(let error), _), (_, .unavailable(let error)):
        return .unavailable(error)
    case (.available(let vm), .available(let pageSize)):
        let (bytes, overflow) = vm.compressorPages.multipliedReportingOverflow(by: pageSize)
        return overflow
            ? .unavailable(MetricError(api: "compressor_page_count * page_size", kind: .overflow, code: nil,
                                       message: "product exceeds UInt64"))
            : .available(bytes)
    }
}
