import CNative
import Darwin
import Foundation

/// A failure that prevents any sample from being produced.
public enum CollectionError: Error, Sendable, CustomStringConvertible {
    case timebaseUnavailable
    case enumerationFailed(errno: Int32)
    case allocationFailed

    public var description: String {
        switch self {
        case .timebaseUnavailable:
            return "mach_timebase_info failed"
        case .enumerationFailed(let code):
            return "proc_listpids failed: \(errnoDescription(code))"
        case .allocationFailed:
            return "allocation of the bounded process table failed"
        }
    }
}

public func errnoDescription(_ code: Int32) -> String {
    "errno \(code) (\(String(cString: strerror(code))))"
}

/// Label for a native stage, matched on the C constants rather than array position.
private func stageName(_ stage: cn_stage) -> String {
    switch stage {
    case CN_STAGE_SHORT_INFO: return "short_bsd_info"
    case CN_STAGE_BSD_INFO_BEFORE: return "bsd_info_before_rusage"
    case CN_STAGE_RUSAGE: return "rusage_v4"
    case CN_STAGE_BSD_INFO_AFTER: return "bsd_info_after_rusage"
    default: return "unknown_stage_\(stage.rawValue)"
    }
}

/// Takes one snapshot through the native boundary.
public func collectSnapshot() throws(CollectionError) -> Snapshot {
    let timestamp = Date()
    var raw = cn_snapshot()
    let status = cn_collect(&raw)
    defer { cn_release(&raw) }
    switch status {
    case CN_OK: break
    case CN_FATAL_TIMEBASE: throw .timebaseUnavailable
    case CN_FATAL_ENUMERATION: throw .enumerationFailed(errno: raw.fatal_errno)
    default: throw .allocationFailed
    }

    let rows = UnsafeBufferPointer(start: raw.processes, count: Int(raw.process_count))
    let processes = rows.map(processSample)

    return Snapshot(
        timestamp: timestamp,
        timebase: Timebase(numer: raw.timebase_numer, denom: raw.timebase_denom),
        boundaryAbsoluteTicks: raw.boundary_absolute,
        boundaryContinuousTicks: raw.boundary_continuous,
        collectionWallTicks: raw.collection_wall_abs,
        collectionThreadCPUNanoseconds: raw.collection_thread_cpu_ns,
        coverage: coverage(raw.coverage),
        system: system(raw.system),
        processes: processes)
}

private func processSample(_ row: cn_process) -> ProcessSample {
    let name = withUnsafeBytes(of: row.name) { bytes in
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
    return ProcessSample(
        identity: ProcessIdentity(pid: row.pid, startSeconds: row.start_tvsec,
                                  startMicroseconds: row.start_tvusec,
                                  startAbsoluteTicks: row.start_abstime),
        ppid: row.ppid, uid: row.uid, name: name,
        userTimeTicks: row.user_time, systemTimeTicks: row.system_time,
        footprintBytes: row.phys_footprint, residentBytes: row.resident_size,
        diskWrittenBytes: row.diskio_bytes_written, logicalWriteBytes: row.logical_writes,
        sampleAbsoluteTicks: row.sample_abstime)
}

private func coverage(_ raw: cn_coverage) -> Coverage {
    let stages = withUnsafeBytes(of: raw.stages) { bytes in
        Array(bytes.bindMemory(to: cn_stage_errors.self))
    }
    let stageErrors = stages.enumerated().map { index, stage in
        let counts = withUnsafeBytes(of: stage.errno_counts) { Array($0.bindMemory(to: UInt32.self)) }
        let last = counts.count - 1
        let errnos = counts.enumerated().compactMap { slot, count -> ErrnoCount? in
            guard count > 0 else { return nil }
            if slot == last {
                return ErrnoCount(errno: nil, description: "errno outside native table", count: count)
            }
            return ErrnoCount(errno: Int32(slot), description: String(cString: strerror(Int32(slot))), count: count)
        }
        return StageErrors(stage: stageName(cn_stage(rawValue: UInt32(index))), errnoCounts: errnos,
                           shortReads: stage.short_reads)
    }
    let saturated = raw.inventory_saturated != 0
    return Coverage(
        enumerated: raw.enumerated, sampled: raw.sampled, skippedOtherUser: raw.skipped_other_user,
        inaccessible: raw.inaccessible, vanished: raw.vanished, identityRace: raw.identity_race,
        otherErrors: raw.other_errors, inventoryComplete: !saturated,
        inventoryIncompleteReason: saturated ? "pid_capacity_saturated" : nil,
        pidCapacity: raw.pid_capacity, stageErrors: stageErrors)
}

private func kern(_ api: String, _ status: Int32) -> MetricError {
    MetricError(api: api, kind: .kernReturn, code: status, message: String(cString: mach_error_string(status)))
}

private func posix(_ api: String, _ code: Int32) -> MetricError {
    MetricError(api: api, kind: .errno, code: code, message: String(cString: strerror(code)))
}

private func system(_ raw: cn_system) -> SystemSample {
    let noPort = MetricError(api: "mach_host_self", kind: .noHostPort, code: nil, message: "host port unavailable")
    let hostValid = raw.host_port_valid != 0

    let pageSize: Metric<UInt64> = !hostValid ? .unavailable(noPort)
        : raw.page_size_status != KERN_SUCCESS ? .unavailable(kern("host_page_size", raw.page_size_status))
        : .available(raw.page_size)
    let vm: Metric<VMCounters> = !hostValid ? .unavailable(noPort)
        : raw.vm_status != KERN_SUCCESS ? .unavailable(kern("host_statistics64(HOST_VM_INFO64)", raw.vm_status))
        : .available(VMCounters(swapinPages: raw.swapins, swapoutPages: raw.swapouts,
                                compressorPages: raw.compressor_pages))
    let ticks = raw.cpu_ticks
    let cpu: Metric<CPUTicks> = !hostValid ? .unavailable(noPort)
        : raw.cpu_status != KERN_SUCCESS ? .unavailable(kern("host_statistics(HOST_CPU_LOAD_INFO)", raw.cpu_status))
        : .available(CPUTicks(user: ticks.0, system: ticks.1, idle: ticks.2, nice: ticks.3))
    let swap: Metric<UInt64> = raw.swap_errno != 0
        ? .unavailable(posix("sysctlbyname(vm.swapusage)", raw.swap_errno))
        : .available(raw.swap_used_bytes)

    let root: Metric<UInt64>
    if raw.statfs_errno != 0 {
        root = .unavailable(posix("statfs(/)", raw.statfs_errno))
    } else {
        let (bytes, overflow) = raw.statfs_bavail.multipliedReportingOverflow(by: raw.statfs_bsize)
        root = overflow
            ? .unavailable(MetricError(api: "statfs(/)", kind: .overflow, code: nil, message: "f_bavail * f_bsize exceeds UInt64"))
            : .available(bytes)
    }
    return SystemSample(pageSizeBytes: pageSize, vm: vm, cpuTicks: cpu, swapUsedBytes: swap,
                        rootAvailableBytes: root, homeVolume: collectHomeVolumeStats())
}
