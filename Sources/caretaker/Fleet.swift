import CaretakerCore
import Darwin
import Foundation

// Fleet's app contract (fleet RFC-01 section 7.2). Each subcommand puts at most one JSON object on
// stdout and everything else on stderr. The directories come from FLEET_CONFIG_DIR and
// FLEET_STATE_DIR through `defaultPaths()`, so these commands and the existing ones agree.

func runFleet(_ command: FleetCommand) -> Never {
    switch command {
    case .version:
        exit(runFleetVersion())
    case .health:
        exit(runFleetHealth())
    case .serveMonitor:
        runMonitor(MonitorOptions())
    }
}

/// Fleet's verify step: the candidate must report its own tag and commit.
private func runFleetVersion() -> Int32 {
    switch fleetVersion(for: runtimeReport(for: Bundle.main)) {
    case .document(let document):
        emitJSON(document)
        return 0
    case .refused(let message):
        try? writeAll(STDERR_FILENO, Array((message + "\n").utf8))
        return 1
    }
}

/// Fleet's health gate: exit 0 only when no check fails.
private func runFleetHealth() -> Int32 {
    let environment = ProcessInfo.processInfo.environment
    let document = assessFleetHealth(currentStatusReport(stateDirectory: nil),
                                     ownRevision: ownReleaseRevision(of: runtimeReport(for: Bundle.main)),
                                     services: fleetServices(environment: environment))
    emitJSON(document)
    return document.exitCode
}
