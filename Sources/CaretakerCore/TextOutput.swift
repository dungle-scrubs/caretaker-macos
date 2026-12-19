import Foundation

/// Replaces control and format characters so process names cannot drive the terminal.
public func sanitizedName(_ name: String) -> String {
    var result = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .unassigned:
            result.append("?")
        default:
            result.append(scalar)
        }
    }
    return String(result)
}

/// IEC byte units, e.g. "1.5 GiB".
func bytesText(_ bytes: Double) -> String {
    let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
    var value = bytes
    var unit = 0
    while abs(value) >= 1024 && unit < units.count - 1 {
        value /= 1024
        unit += 1
    }
    return unit == 0 ? "\(Int(value)) B" : String(format: "%.1f %@", value, units[unit])
}

private func rateText(_ rate: Rate, _ format: (Double) -> String) -> String {
    switch rate {
    case .value(let value): return format(value)
    case .unavailable(let reason): return "unavailable (\(reason.rawValue))"
    }
}

private func metricText<V>(_ metric: Metric<V>, _ format: (V) -> String) -> String {
    switch metric {
    case .available(let value): return format(value)
    case .unavailable(let error): return "unavailable (\(error.api): \(error.message))"
    }
}

private func percent(_ value: Double) -> String { String(format: "%.1f%%", value) }
private func bytesPerSecond(_ value: Double) -> String { "\(bytesText(value))/s" }

private func padded(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
}

private func leftPadded(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
}

private func processLabel(_ sample: ProcessSample) -> String {
    leftPadded(String(sample.identity.pid), 7) + "  " + padded(sanitizedName(sample.name), 16)
}

private func rateTable(title: String, rows: [ProcessObservation], interval: IntervalStatus,
                       key: (ProcessObservation) -> Rate, columns: (ProcessObservation) -> String) -> [String] {
    var lines = [title]
    if case .suppressed(let reason) = interval {
        lines.append("  unavailable for all processes (\(reason.rawValue))")
        return lines
    }
    if case .baseline = interval {
        lines.append("  unavailable for all processes (baseline_sample)")
        return lines
    }
    let ranked = rows.compactMap { row in key(row).value.map { (row, $0) } }
        .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.sample.identity.pid < $1.0.sample.identity.pid }
        .prefix(5)
    if ranked.isEmpty {
        lines.append("  no process had a rate this sample (all new identities or counter decreases)")
    }
    for (row, _) in ranked {
        lines.append("  " + processLabel(row.sample) + "  " + columns(row))
    }
    return lines
}

public func textBlock(_ observation: Observation) -> String {
    let snapshot = observation.snapshot
    let system = observation.system
    let coverage = snapshot.coverage
    var lines: [String] = []

    let intervalText: String
    switch observation.interval {
    case .baseline: intervalText = "baseline (first sample; rates unavailable)"
    case .measured(let awake, _): intervalText = String(format: "%.3f s awake since previous sample", Double(awake) / 1e9)
    case .suppressed(let reason): intervalText = "rates suppressed (\(reason.rawValue)); new baseline"
    }
    lines.append("sample #\(observation.sequence)  \(timestampText(snapshot.timestamp))  interval: \(intervalText)")

    lines.append("system: cpu busy " + rateText(system.cpuBusyPercent, percent)
        + " | compressor " + metricText(system.compressorBytes) { bytesText(Double($0)) }
        + " (page " + metricText(system.raw.pageSizeBytes) { "\($0) B" } + ")"
        + " | swap in " + rateText(system.swapInBytesPerSecond, bytesPerSecond)
        + ", out " + rateText(system.swapOutBytesPerSecond, bytesPerSecond)
        + " | swap used " + metricText(system.raw.swapUsedBytes) { bytesText(Double($0)) }
        + " | / available " + metricText(system.raw.rootAvailableBytes) { bytesText(Double($0)) })

    let inventory = coverage.inventoryComplete
        ? "inventory complete"
        : "INVENTORY INCOMPLETE (\(coverage.inventoryIncompleteReason ?? "unknown"), capacity \(coverage.pidCapacity) PIDs)"
    lines.append("coverage: enumerated \(coverage.enumerated), sampled \(coverage.sampled), "
        + "other-user skipped \(coverage.skippedOtherUser), inaccessible \(coverage.inaccessible), "
        + "vanished \(coverage.vanished), identity race \(coverage.identityRace), "
        + "other errors \(coverage.otherErrors), \(inventory)")
    let failures = coverage.stageErrors.flatMap { stage in
        stage.errnoCounts.map { "\(stage.stage) \($0.errno.map { "errno \($0)" } ?? "errno?") \($0.description) x\($0.count)" }
            + (stage.shortReads > 0 ? ["\(stage.stage) short read x\(stage.shortReads)"] : [])
    }
    if !failures.isEmpty {
        lines.append("call failures: " + failures.joined(separator: "; "))
    }

    let wall = collectionWallMilliseconds(snapshot).map { String(format: "%.3f ms", $0) } ?? "unavailable"
    lines.append("collection (native call only): wall \(wall), calling-thread CPU "
        + String(format: "%.3f ms", Double(snapshot.collectionThreadCPUNanoseconds) / 1e6))

    lines += rateTable(title: "top CPU (percent of one core):", rows: observation.processes,
                       interval: observation.interval, key: \.cpuPercentOfOneCore) {
        rateText($0.cpuPercentOfOneCore, percent)
    }
    lines += rateTable(
        title: "top writes (process-accounted disk writes; internal-storage logical accounting, not file growth):",
        rows: observation.processes, interval: observation.interval, key: \.diskWriteBytesPerSecond
    ) {
        "disk " + rateText($0.diskWriteBytesPerSecond, bytesPerSecond)
            + "  logical " + rateText($0.logicalWriteBytesPerSecond, bytesPerSecond)
    }

    lines.append("top memory (physical footprint; resident):")
    let byFootprint = observation.processes.sorted {
        $0.sample.footprintBytes != $1.sample.footprintBytes
            ? $0.sample.footprintBytes > $1.sample.footprintBytes
            : $0.sample.identity.pid < $1.sample.identity.pid
    }.prefix(5)
    for row in byFootprint {
        lines.append("  " + processLabel(row.sample) + "  footprint " + bytesText(Double(row.sample.footprintBytes))
            + "  resident " + bytesText(Double(row.sample.residentBytes)))
    }
    lines.append("")
    return lines.joined(separator: "\n") + "\n"
}
