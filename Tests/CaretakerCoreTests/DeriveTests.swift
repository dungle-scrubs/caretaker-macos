import Foundation
import Testing
@testable import CaretakerCore

// Seam (machine-made, adopted unattended): derive(previous:current:sequence:) from
// literal snapshots, plus Timebase.nanoseconds. Expected values are worked by hand.

private let observedTimebase = Timebase(numer: 125, denom: 3) // measured on the host
private let oneSecondTicks: UInt64 = 24_000_000              // 24e6 * 125 / 3 = 1e9 ns

private func process(pid: Int32 = 42, startMicroseconds: UInt64 = 7, user: UInt64 = 100, system: UInt64 = 50,
                     disk: UInt64 = 1_000, logical: UInt64 = 0, at ticks: UInt64) -> ProcessSample {
    ProcessSample(
        identity: ProcessIdentity(pid: pid, startSeconds: 1_700_000_000, startMicroseconds: startMicroseconds,
                                  startAbsoluteTicks: 555),
        ppid: 1, uid: 501, name: "worker", userTimeTicks: user, systemTimeTicks: system,
        footprintBytes: 4_096, residentBytes: 8_192, diskWrittenBytes: disk, logicalWriteBytes: logical,
        sampleAbsoluteTicks: ticks)
}

private func system(ticks: CPUTicks = CPUTicks(user: 100, system: 50, idle: 850, nice: 0),
                    pageSize: UInt64 = 16_384, swapins: UInt64 = 10, swapouts: UInt64 = 5,
                    compressorPages: UInt64 = 1_000) -> SystemSample {
    SystemSample(pageSizeBytes: .available(pageSize),
                 vm: .available(VMCounters(swapinPages: swapins, swapoutPages: swapouts,
                                           compressorPages: compressorPages)),
                 cpuTicks: .available(ticks), swapUsedBytes: .available(0),
                 rootAvailableBytes: .available(1_000_000))
}

private func snapshot(absolute: UInt64, continuous: UInt64? = nil, system: SystemSample = system(),
                      processes: [ProcessSample]) -> Snapshot {
    Snapshot(timestamp: Date(timeIntervalSince1970: 0), timebase: observedTimebase,
             boundaryAbsoluteTicks: absolute, boundaryContinuousTicks: continuous ?? absolute,
             collectionWallTicks: 0, collectionThreadCPUNanoseconds: 0, coverage: .empty,
             system: system, processes: processes)
}

private let t0: UInt64 = 1_000_000
private let t1: UInt64 = t0 + oneSecondTicks

@Test func timebaseConvertsMeasuredCPUWorkload() {
    // 4,797,958 * 125 / 3 = 199,914,916.67 ns, truncated.
    #expect(observedTimebase.nanoseconds(4_797_958) == 199_914_916)
    #expect(observedTimebase.nanoseconds(UInt64.max) == nil)
    #expect(Timebase(numer: 1, denom: 1).nanoseconds(UInt64.max) == UInt64.max)
}

@Test func consecutiveIdentityGetsRatesInTimebaseUnits() {
    let before = snapshot(absolute: t0, processes: [process(at: t0)])
    let after = snapshot(absolute: t1, processes: [
        process(user: 100 + 4_000_000, system: 50 + 797_958, disk: 1_000 + 8_388_608, logical: 8_400_896, at: t1),
    ])
    let row = derive(previous: before, current: after, sequence: 2).processes[0]
    // 199,914,916 ns of CPU over 1e9 ns elapsed.
    #expect(row.cpuPercentOfOneCore == .value(19.9914916))
    #expect(row.diskWriteBytesPerSecond == .value(8_388_608))
    #expect(row.logicalWriteBytesPerSecond == .value(8_400_896))
}

@Test func firstSampleIsBaseline() {
    let observation = derive(previous: nil, current: snapshot(absolute: t0, processes: [process(at: t0)]),
                             sequence: 1)
    #expect(observation.interval == .baseline)
    #expect(observation.processes[0].cpuPercentOfOneCore == .unavailable(.baselineSample))
    #expect(observation.system.cpuBusyPercent == .unavailable(.baselineSample))
    #expect(observation.system.swapInBytesPerSecond == .unavailable(.baselineSample))
}

@Test func newOrReusedIdentityHasNoRate() {
    let before = snapshot(absolute: t0, processes: [process(at: t0)])
    let after = snapshot(absolute: t1, processes: [
        process(startMicroseconds: 8, user: 999_999, at: t1), // same PID, different start: reused
        process(pid: 43, at: t1),                             // new PID
    ])
    let rows = derive(previous: before, current: after, sequence: 2).processes
    #expect(rows.map(\.cpuPercentOfOneCore) == [.unavailable(.newIdentity), .unavailable(.newIdentity)])
    #expect(rows.map(\.diskWriteBytesPerSecond) == [.unavailable(.newIdentity), .unavailable(.newIdentity)])
}

@Test func cpuCounterDecreaseIsUnavailableNotWrapped() {
    let before = snapshot(absolute: t0, processes: [process(user: 1_000, at: t0)])
    let after = snapshot(absolute: t1, processes: [process(user: 900, disk: 1_000 + 500, at: t1)])
    let row = derive(previous: before, current: after, sequence: 2).processes[0]
    #expect(row.cpuPercentOfOneCore == .unavailable(.counterDecreased))
    #expect(row.diskWriteBytesPerSecond == .value(500))
    #expect(row.logicalWriteBytesPerSecond == .value(0))
}

@Test func logicalLedgerDecreaseIsIndependent() {
    let before = snapshot(absolute: t0, processes: [process(logical: 10_000, at: t0)])
    let after = snapshot(absolute: t1, processes: [
        process(user: 100 + 2_400_000, disk: 1_000 + 4_096, logical: 6_000, at: t1),
    ])
    let row = derive(previous: before, current: after, sequence: 2).processes[0]
    #expect(row.logicalWriteBytesPerSecond == .unavailable(.counterDecreased))
    #expect(row.cpuPercentOfOneCore == .value(10)) // 2.4e6 ticks = 0.1 s over 1 s
    #expect(row.diskWriteBytesPerSecond == .value(4_096))
}

@Test func zeroOrNegativeBoundaryIntervalSuppressesAllRates() {
    let before = snapshot(absolute: t1, processes: [process(at: t1)])
    for boundary in [t1, t0] {
        let after = snapshot(absolute: boundary, processes: [process(user: 5_000, at: t1 + 10)])
        let observation = derive(previous: before, current: after, sequence: 2)
        #expect(observation.interval == .suppressed(.clockInvalidInterval))
        #expect(observation.processes[0].cpuPercentOfOneCore == .unavailable(.clockInvalidInterval))
        #expect(observation.system.cpuBusyPercent == .unavailable(.clockInvalidInterval))
        #expect(observation.system.swapInBytesPerSecond == .unavailable(.clockInvalidInterval))
    }
}

@Test func rowWithoutAdvancingTimestampIsUnavailable() {
    let before = snapshot(absolute: t0, processes: [process(at: t1)])
    let after = snapshot(absolute: t1, processes: [process(user: 5_000, at: t1)])
    let row = derive(previous: before, current: after, sequence: 2).processes[0]
    #expect(row.cpuPercentOfOneCore == .unavailable(.nonPositiveInterval))
}

@Test func sleepGapSuppressesRatesThenNextSampleIsMeasured() {
    let before = snapshot(absolute: t0, processes: [process(at: t0)])
    // Awake 1 s, continuous 3 s: 2 s slept.
    let slept = snapshot(absolute: t1, continuous: t0 + 3 * oneSecondTicks,
                         processes: [process(user: 2_400_100, at: t1)])
    let gap = derive(previous: before, current: slept, sequence: 2)
    #expect(gap.interval == .suppressed(.clockSleepGap))
    #expect(gap.processes[0].cpuPercentOfOneCore == .unavailable(.clockSleepGap))
    #expect(gap.system.swapOutBytesPerSecond == .unavailable(.clockSleepGap))

    // The gap sample becomes the new baseline.
    let t2 = t1 + oneSecondTicks
    let next = snapshot(absolute: t2, continuous: t0 + 4 * oneSecondTicks,
                        processes: [process(user: 2_400_100 + 2_400_000, at: t2)])
    let resumed = derive(previous: slept, current: next, sequence: 3)
    #expect(resumed.interval == .measured(awakeNanoseconds: 1_000_000_000, continuousNanoseconds: 1_000_000_000))
    #expect(resumed.processes[0].cpuPercentOfOneCore == .value(10))
}

@Test func exactlyOneSecondOfExtraContinuousTimeIsNotAGap() {
    let before = snapshot(absolute: t0, processes: [])
    let after = snapshot(absolute: t1, continuous: t0 + 2 * oneSecondTicks, processes: [])
    #expect(derive(previous: before, current: after, sequence: 2).interval
        == .measured(awakeNanoseconds: 1_000_000_000, continuousNanoseconds: 2_000_000_000))
}

@Test func hostTicksGiveBusyPercentAndDecreaseIsUnavailable() {
    let before = snapshot(absolute: t0, processes: [])
    // Deltas: user 60, system 30, nice 10, idle 150 -> busy 100 of 250 ticks.
    let busy = snapshot(absolute: t1, system: system(ticks: CPUTicks(user: 160, system: 80, idle: 1_000, nice: 10)),
                        processes: [])
    #expect(derive(previous: before, current: busy, sequence: 2).system.cpuBusyPercent == .value(40))

    let wrapped = snapshot(absolute: t1, system: system(ticks: CPUTicks(user: 90, system: 80, idle: 1_000, nice: 10)),
                           processes: [])
    #expect(derive(previous: before, current: wrapped, sequence: 2).system.cpuBusyPercent
        == .unavailable(.counterDecreased))
}

@Test func vmRatesUseReturnedPageSize() {
    let before = snapshot(absolute: t0, system: system(pageSize: 16_384, swapins: 10, swapouts: 5), processes: [])
    let after = snapshot(absolute: t1, system: system(pageSize: 16_384, swapins: 74, swapouts: 5), processes: [])
    let observed = derive(previous: before, current: after, sequence: 2).system
    #expect(observed.swapInBytesPerSecond == .value(1_048_576)) // 64 pages * 16 KiB over 1 s
    #expect(observed.swapOutBytesPerSecond == .value(0))       // measured zero, not missing
    #expect(observed.compressorBytes == .available(16_384_000))

    let small = snapshot(absolute: t1, system: system(pageSize: 4_096, swapins: 74, compressorPages: 1_000),
                         processes: [])
    let smallObserved = derive(previous: before, current: small, sequence: 2).system
    #expect(smallObserved.swapInBytesPerSecond == .value(262_144))
    #expect(smallObserved.compressorBytes == .available(4_096_000))
}

private let vmFailure = MetricError(api: "host_statistics64(HOST_VM_INFO64)", kind: .kernReturn, code: 5,
                                    message: "(os/kern) failure")
private let pageFailure = MetricError(api: "host_page_size", kind: .kernReturn, code: 5, message: "(os/kern) failure")

private func replacing(_ base: SystemSample, pageSize: Metric<UInt64>? = nil, vm: Metric<VMCounters>? = nil,
                       ticks: CPUTicks? = nil) -> SystemSample {
    SystemSample(pageSizeBytes: pageSize ?? base.pageSizeBytes, vm: vm ?? base.vm,
                 cpuTicks: ticks.map { .available($0) } ?? base.cpuTicks,
                 swapUsedBytes: base.swapUsedBytes, rootAvailableBytes: base.rootAvailableBytes)
}

@Test func unavailableVMOrPageInputsLeaveHostCPUMeasured() {
    let busyTicks = CPUTicks(user: 160, system: 80, idle: 1_000, nice: 10) // 100 busy of 250 ticks
    let before = snapshot(absolute: t0, processes: [])
    let cases: [(SystemSample, SystemSample)] = [
        (system(), replacing(system(), vm: .unavailable(vmFailure), ticks: busyTicks)),
        (system(), replacing(system(), pageSize: .unavailable(pageFailure), ticks: busyTicks)),
        (replacing(system(), vm: .unavailable(vmFailure)), replacing(system(), ticks: busyTicks)),
    ]
    for (previousSystem, currentSystem) in cases {
        let previous = snapshot(absolute: before.boundaryAbsoluteTicks, system: previousSystem, processes: [])
        let observed = derive(previous: previous, current: snapshot(absolute: t1, system: currentSystem, processes: []),
                              sequence: 2).system
        #expect(observed.swapInBytesPerSecond == .unavailable(.inputUnavailable))
        #expect(observed.swapOutBytesPerSecond == .unavailable(.inputUnavailable))
        #expect(observed.cpuBusyPercent == .value(40))
    }
    let vmMissing = derive(previous: before, current: snapshot(absolute: t1,
                           system: replacing(system(), vm: .unavailable(vmFailure)), processes: []), sequence: 2)
    #expect(vmMissing.system.compressorBytes == .unavailable(vmFailure))
}

@Test func hostTicksThatDoNotAdvanceAreUnavailable() {
    let before = snapshot(absolute: t0, processes: [])
    let after = snapshot(absolute: t1, processes: []) // identical tick counters
    #expect(derive(previous: before, current: after, sequence: 2).system.cpuBusyPercent
        == .unavailable(.noTicksElapsed))
}

@Test func cpuAdditionOrConversionOverflowIsUnavailableNotWrapped() {
    let before = snapshot(absolute: t0, processes: [process(at: t0)])
    // user + system exceeds UInt64.
    let added = snapshot(absolute: t1, processes: [process(user: UInt64.max, system: 1, disk: 1_000 + 2_048, at: t1)])
    let addedRow = derive(previous: before, current: added, sequence: 2).processes[0]
    #expect(addedRow.cpuPercentOfOneCore == .unavailable(.conversionOverflow))
    #expect(addedRow.diskWriteBytesPerSecond == .value(2_048))

    // Delta UInt64.max - 150 ticks; times 125 / 3 exceeds UInt64.
    let converted = snapshot(absolute: t1, processes: [process(user: UInt64.max - 50, system: 50, at: t1)])
    #expect(derive(previous: before, current: converted, sequence: 2).processes[0].cpuPercentOfOneCore
        == .unavailable(.conversionOverflow))
}

@Test func swapPageScalingOverflowIsUnavailableNotWrapped() {
    let before = snapshot(absolute: t0, system: system(swapins: 0, swapouts: 5), processes: [])
    // 2^50 pages * 16,384 bytes = 2^64 bytes.
    let after = snapshot(absolute: t1, system: system(swapins: 1 << 50, swapouts: 5), processes: [])
    let observed = derive(previous: before, current: after, sequence: 2).system
    #expect(observed.swapInBytesPerSecond == .unavailable(.conversionOverflow))
    #expect(observed.swapOutBytesPerSecond == .value(0))
}
