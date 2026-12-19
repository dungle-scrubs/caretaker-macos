import Foundation
import Testing
@testable import CaretakerCore

// Seam (machine-made): fleet's app contract (`caretaker fleet version | health | serve monitor`)
// over in-memory status reports and report documents. Nothing here touches UserNotifications,
// the process table or real user paths.

private let processIdentity = ProcessIdentity(pid: 7, startSeconds: 1, startMicroseconds: 2, startAbsoluteTicks: 3)
private let shortPolicy = try! WritePolicy(sampleIntervalSeconds: 10, sustainedWindowSeconds: 30,
                                           writeThresholdBytesPerSecond: 1_000)
private let thisRevision = "0123456789abcdef0123456789abcdef01234567"
private let otherRevision = "fedcba9876543210fedcba9876543210fedcba98"
private let readySettings = NativeNotificationSettings(authorizationStatus: .authorized, alertSetting: .enabled,
                                                       notificationCenterSetting: .enabled)
private let heartbeat = Date(timeIntervalSince1970: 1_000)

private func release(_ revision: String = thisRevision) -> RuntimeIdentity {
    RuntimeIdentity(version: "0.3.0", revision: revision, sourceDirty: false)
}

private func state(runtime: RuntimeIdentity?, ready: Bool = true, degraded: [String] = [],
                   stopped: Bool = false) -> MonitorState {
    let instance = MonitorInstance(instanceId: UUID(), pid: 7, processIdentity: processIdentity,
                                   startedAt: Date(timeIntervalSince1970: 0), runtime: runtime)
    var state = MonitorState(monitor: instance, policy: shortPolicy, at: heartbeat)
    if ready { state.notificationReadiness = NotificationReadiness(.settings(readySettings), checkedAt: heartbeat) }
    state.degradedReasons = degraded
    if stopped { state.stoppedAt = heartbeat }
    return state
}

/// A status report for a state read `age` seconds after its last heartbeat.
private func status(_ state: MonitorState, lockHeld: Bool = true, processMatches: Bool? = true,
                    age: TimeInterval = 3) -> StatusReport {
    assessStatus(.present(state, lockHeld: lockHeld, processMatches: processMatches),
                 now: heartbeat.addingTimeInterval(age))
}

private func assess(_ report: StatusReport, own: String? = thisRevision,
                    services: Set<String>? = nil) -> FleetHealthDocument {
    assessFleetHealth(report, ownRevision: own, services: services)
}

// MARK: - version

@Test func fleetVersionReportsTheTagAndCommitOfACleanRelease() throws {
    let report = RuntimeReport(kind: .release, version: "0.3.0", revision: thisRevision, sourceDirty: false)
    guard case .document(let document) = fleetVersion(for: report) else {
        Issue.record("a clean release must report its identity")
        return
    }
    #expect(document == FleetVersionDocument(commit: thisRevision, contract: 1, version: "v0.3.0"))
    // Fleet requires exactly this object (version == release tag, commit, contract 1) and one line.
    let line = String(decoding: try jsonDocument(document), as: UTF8.self)
    #expect(line == "{\"commit\":\"\(thisRevision)\",\"contract\":1,\"version\":\"v0.3.0\"}\n")
}

@Test func fleetVersionRefusesEveryBuildThatIsNotACleanRelease() {
    let development = RuntimeReport(kind: .development, version: "0.3.0", revision: thisRevision, sourceDirty: true)
    let bare = RuntimeReport(kind: .development, version: nil, revision: nil, sourceDirty: nil)
    let legacy = RuntimeReport(kind: .legacy, version: "0.1.0", revision: nil, sourceDirty: nil)
    #expect(fleetVersion(for: development)
        == .refused("caretaker fleet version: this executable has no clean release identity (kind development)"))
    #expect(fleetVersion(for: bare)
        == .refused("caretaker fleet version: this executable has no clean release identity (kind development)"))
    #expect(fleetVersion(for: legacy)
        == .refused("caretaker fleet version: this executable has no clean release identity (kind legacy)"))
}

@Test func ownReleaseRevisionIsOnlyACleanReleasesRevision() {
    #expect(ownReleaseRevision(of: RuntimeReport(kind: .release, version: "0.3.0", revision: thisRevision,
                                                 sourceDirty: false)) == thisRevision)
    #expect(ownReleaseRevision(of: RuntimeReport(kind: .development, version: "0.3.0", revision: thisRevision,
                                                 sourceDirty: true)) == nil)
    #expect(ownReleaseRevision(of: RuntimeReport(kind: .legacy, version: "0.1.0", revision: nil,
                                                 sourceDirty: nil)) == nil)
}

// MARK: - health: the monitor check

@Test func liveFreshMonitorRunningThisReleaseIsHealthy() {
    let document = assess(status(state(runtime: release())))
    #expect(document.status == .healthy)
    #expect(document.exitCode == 0)
    #expect(document.checks.monitor.status == .pass)
    #expect(document.checks.monitor.health == .healthy)
    #expect(document.checks.monitor.runsThisRelease == true)
    #expect(document.checks.monitor.heartbeatAgeSeconds == 3)
    #expect(document.checks.notifications == FleetNotificationsCheck(status: .pass, readiness: "ready"))
}

@Test func degradedMonitorStillPassesAndShowsItsReasons() {
    // D3: live and fresh is the gate; a monitor-reported cause shows in `reasons` without failing.
    let document = assess(status(state(runtime: release(), degraded: ["collection_failed"])))
    #expect(document.status == .healthy)
    #expect(document.checks.monitor.status == .pass)
    #expect(document.checks.monitor.health == .degraded)
    #expect(document.checks.monitor.reasons == ["collection_failed"])
}

@Test func staleMonitorFails() {
    let document = assess(status(state(runtime: release()), age: MonitorLimits.staleAfterSeconds + 1))
    #expect(document.status == .unhealthy)
    #expect(document.exitCode == 1)
    #expect(document.checks.monitor.status == .fail)
    #expect(document.checks.monitor.health == .stale)
    #expect(document.checks.monitor.reasons == ["heartbeat_stale"])
}

@Test func monitorAtTheFreshnessLimitStillPasses() {
    let document = assess(status(state(runtime: release()), age: MonitorLimits.staleAfterSeconds))
    #expect(document.checks.monitor.status == .pass)
}

@Test func stoppedMonitorFails() {
    let cleanStop = assess(status(state(runtime: release(), stopped: true), lockHeld: false, processMatches: nil))
    #expect(cleanStop.status == .unhealthy)
    #expect(cleanStop.checks.monitor.health == .stopped)
    #expect(cleanStop.checks.monitor.reasons == ["stopped_cleanly"])

    // A killed monitor leaves state without `stoppedAt`; the unheld lock is what shows it is gone.
    let killed = assess(status(state(runtime: release()), lockHeld: false, processMatches: nil))
    #expect(killed.status == .unhealthy)
    #expect(killed.checks.monitor.health == .stopped)
    #expect(killed.checks.monitor.reasons == ["lock_not_held"])
}

@Test func monitorWhoseLockHolderIsNotTheRecordedProcessFails() {
    let mismatch = assess(status(state(runtime: release()), processMatches: false))
    #expect(mismatch.status == .unhealthy)
    #expect(mismatch.checks.monitor.health == .notLive)
    let unverified = assess(status(state(runtime: release()), processMatches: nil))
    #expect(unverified.status == .unhealthy)
    #expect(unverified.checks.monitor.health == .notLive)
}

@Test func missingMonitorFailsWithNullFactsAndAWarningNotification() throws {
    let document = assess(assessStatus(.missing, now: heartbeat))
    #expect(document.status == .unhealthy)
    #expect(document.checks.monitor == FleetMonitorCheck(status: .fail, health: .missing,
                                                         reasons: ["no_state_file"], heartbeatAgeSeconds: nil,
                                                         runsThisRelease: nil))
    #expect(document.checks.notifications == FleetNotificationsCheck(status: .warn, readiness: nil))
    let text = String(decoding: try jsonDocument(document), as: UTF8.self)
    #expect(text.contains("\"heartbeat_age_seconds\":null"))
    #expect(text.contains("\"runs_this_release\":null"))
    #expect(text.contains("\"readiness\":null"))
}

@Test func unreadableStateFails() {
    let report = assessStatus(.unreadable(.malformed(name: "state.json")), now: heartbeat)
    let document = assess(report)
    #expect(document.status == .unhealthy)
    #expect(document.checks.monitor.health == .unreadable)
}

// MARK: - health: this release

@Test func liveMonitorFromAnotherReleaseFails() {
    let document = assess(status(state(runtime: release(otherRevision))))
    #expect(document.status == .unhealthy)
    #expect(document.exitCode == 1)
    #expect(document.checks.monitor.status == .fail)
    // The monitor itself is live and healthy: the revision alone fails the check.
    #expect(document.checks.monitor.health == .healthy)
    #expect(document.checks.monitor.runsThisRelease == false)
}

@Test func liveMonitorWithNoRecordedRuntimeIsNotThisRelease() {
    // A legacy or unbundled monitor records no runtime: it cannot be shown to run this release.
    let document = assess(status(state(runtime: nil)))
    #expect(document.status == .unhealthy)
    #expect(document.checks.monitor.runsThisRelease == false)
}

@Test func revisionComparisonIsWaivedWhenThisExecutableHasNoReleaseIdentity() {
    let document = assess(status(state(runtime: release(otherRevision))), own: nil)
    #expect(document.status == .healthy)
    #expect(document.checks.monitor.status == .pass)
    #expect(document.checks.monitor.runsThisRelease == nil)
    let legacyMonitor = assess(status(state(runtime: nil)), own: nil)
    #expect(legacyMonitor.status == .healthy)
}

// MARK: - health: notifications

@Test func notificationsNotReadyWarnsAndNeverFails() throws {
    // `state(ready: false)` leaves the monitor's own "unchecked" readiness in place.
    let unchecked = assess(status(state(runtime: release(), ready: false, degraded: ["notifications_unchecked"])))
    #expect(unchecked.status == .healthy)
    #expect(unchecked.exitCode == 0)
    #expect(unchecked.checks.monitor.status == .pass)
    #expect(unchecked.checks.notifications == FleetNotificationsCheck(status: .warn, readiness: "unchecked"))
    var denied = state(runtime: release(), degraded: ["notifications_denied"])
    denied.notificationReadiness = NotificationReadiness(
        .settings(NativeNotificationSettings(authorizationStatus: .denied, alertSetting: .disabled,
                                             notificationCenterSetting: .disabled)), checkedAt: heartbeat)
    let document = assess(status(denied))
    #expect(document.status == .healthy)
    #expect(document.exitCode == 0)
    #expect(document.checks.notifications == FleetNotificationsCheck(status: .warn, readiness: "denied"))
}

@Test func notificationsWarnEvenWhenTheMonitorFails() {
    let document = assess(status(state(runtime: release(), ready: false), age: 1_000))
    #expect(document.status == .unhealthy)
    #expect(document.checks.notifications.status == .warn)
}

// MARK: - health: services and output

@Test func monitorCheckIsSkippedWhenFleetPlacesNoMonitorHere() throws {
    // An unhealthy monitor does not matter on a Mac where fleet places no `monitor` service.
    let report = assessStatus(.missing, now: heartbeat)
    let document = assess(report, services: ["other"])
    #expect(document.status == .healthy)
    #expect(document.checks.monitor.status == .skipped)
    let text = String(decoding: try jsonDocument(document), as: UTF8.self)
    #expect(text.contains("\"monitor\":{\"status\":\"skipped\"}"))
    #expect(assess(report, services: []).checks.monitor.status == .skipped)
    #expect(assess(report, services: ["monitor"]).checks.monitor.status == .fail)
    #expect(assess(report, services: nil).checks.monitor.status == .fail)
}

@Test func fleetServicesParsesTheCommaSeparatedEnvironment() {
    #expect(fleetServices(environment: [:]) == nil)
    #expect(fleetServices(environment: ["FLEET_SERVICES": ""]) == [])
    #expect(fleetServices(environment: ["FLEET_SERVICES": "monitor"]) == ["monitor"])
    #expect(fleetServices(environment: ["FLEET_SERVICES": "monitor, other,"]) == ["monitor", "other"])
}

@Test func healthIsExactlyOneJSONObjectLine() throws {
    let document = assess(status(state(runtime: release(), ready: false, degraded: ["notifications_unchecked"])))
    let bytes = try jsonDocument(document)
    let text = String(decoding: bytes, as: UTF8.self)
    #expect(text.hasSuffix("}\n"))
    #expect(text.dropLast().contains("\n") == false)
    let object = try #require(try JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any])
    #expect(Set(object.keys) == ["status", "checks"])
    #expect(object["status"] as? String == "healthy")
    let checks = try #require(object["checks"] as? [String: Any])
    #expect(Set(checks.keys) == ["disk_floor", "monitor", "notifications", "public_runner"])
    let monitor = try #require(checks["monitor"] as? [String: Any])
    #expect(Set(monitor.keys) == ["status", "health", "reasons", "heartbeat_age_seconds", "runs_this_release"])
    #expect(monitor["status"] as? String == "pass")
    #expect(monitor["health"] as? String == "degraded")
    #expect(monitor["reasons"] as? [String] == ["notifications_unchecked"])
    #expect(monitor["heartbeat_age_seconds"] as? Double == 3)
    #expect(monitor["runs_this_release"] as? Bool == true)
    let notifications = try #require(checks["notifications"] as? [String: Any])
    #expect(notifications["status"] as? String == "warn")
    #expect(notifications["readiness"] as? String == "unchecked")
    let publicRunner = try #require(checks["public_runner"] as? [String: Any])
    #expect(Set(publicRunner.keys) == ["status", "active_incidents"])
    #expect(publicRunner["status"] as? String == "pass")
    #expect(publicRunner["active_incidents"] as? Int == 0)
}

// MARK: - directories

@Test func fleetDirectoriesOverrideXDG() {
    let environment = ["FLEET_CONFIG_DIR": "/f/config", "FLEET_STATE_DIR": "/f/state",
                       "XDG_CONFIG_HOME": "/x/config", "XDG_STATE_HOME": "/x/state"]
    let paths = runtimePaths(environment: environment, home: "/home/u")
    #expect(paths.configFile == "/f/config/config.json")
    #expect(paths.stateDirectory == "/f/state")
}

@Test func fleetDirectoriesApplyIndependentlyAndOnlyWhenAbsolute() {
    let stateOnly = runtimePaths(environment: ["FLEET_STATE_DIR": "/f/state", "XDG_CONFIG_HOME": "/x/config"],
                                 home: "/home/u")
    #expect(stateOnly.configFile == "/x/config/caretaker-macos/config.json")
    #expect(stateOnly.stateDirectory == "/f/state")
    let relative = runtimePaths(environment: ["FLEET_CONFIG_DIR": "rel/config", "FLEET_STATE_DIR": "rel/state"],
                                home: "/home/u")
    #expect(relative.configFile == "/home/u/.config/caretaker-macos/config.json")
    #expect(relative.stateDirectory == "/home/u/.local/state/caretaker-macos")
}

@Test func withoutFleetDirectoriesTheXDGDefaultsAreUnchanged() {
    let paths = runtimePaths(environment: [:], home: "/home/u")
    #expect(paths.configFile == "/home/u/.config/caretaker-macos/config.json")
    #expect(paths.stateDirectory == "/home/u/.local/state/caretaker-macos")
    let xdg = runtimePaths(environment: ["XDG_CONFIG_HOME": "/x/config", "XDG_STATE_HOME": "/x/state"],
                           home: "/home/u")
    #expect(xdg.configFile == "/x/config/caretaker-macos/config.json")
    #expect(xdg.stateDirectory == "/x/state/caretaker-macos")
}

// MARK: - parsing

@Test func fleetSubcommandsParse() throws {
    #expect(try parseArguments(["fleet", "version"]) == .fleet(.version))
    #expect(try parseArguments(["fleet", "health"]) == .fleet(.health))
    #expect(try parseArguments(["fleet", "serve", "monitor"]) == .fleet(.serveMonitor))
    #expect(usageText.contains("caretaker fleet version | health | serve monitor"))
}

@Test func fleetServeRejectsAnythingButTheMonitorServiceWithTheServeLine() {
    #expect(throws: UsageError(message: "caretaker fleet serve: unknown service sampler (known: monitor)",
                               verbatim: true)) { try parseArguments(["fleet", "serve", "sampler"]) }
    #expect(throws: UsageError(message: "caretaker fleet serve: unknown service monitor extra (known: monitor)",
                               verbatim: true)) { try parseArguments(["fleet", "serve", "monitor", "extra"]) }
    #expect(throws: UsageError(message: "caretaker fleet serve: unknown service --state-dir (known: monitor)",
                               verbatim: true)) { try parseArguments(["fleet", "serve", "--state-dir"]) }
    #expect(throws: UsageError(message: "caretaker fleet serve: missing service (known: monitor)",
                               verbatim: true)) { try parseArguments(["fleet", "serve"]) }
}

@Test func fleetServiceNamesAreSanitizedBeforeTheyReachStderr() {
    #expect(throws: UsageError(message: "caretaker fleet serve: unknown service a?b (known: monitor)",
                               verbatim: true)) { try parseArguments(["fleet", "serve", "a\u{1b}b"]) }
}

@Test func fleetTakesNoOtherArgumentsAndPrintsItsUsage() {
    let usage = UsageError(message: "usage: caretaker fleet version | health | serve monitor", verbatim: true)
    for arguments in [["fleet"], ["fleet", "report"], ["fleet", "version", "--json"], ["fleet", "health", "--state-dir", "/x"],
                      ["fleet", "health", "extra"], ["fleet", "bogus"]] {
        #expect(throws: usage, "\(arguments)") { try parseArguments(arguments) }
    }
}

@Test func existingCommandsStillParseAsBefore() throws {
    #expect(try parseArguments(["monitor"]) == .monitor(MonitorOptions()))
    #expect(try parseArguments(["status", "--json"]) == .status(InspectOptions(stateDirectory: nil, json: true)))
    #expect(try parseArguments(["version", "--json"]) == .version(VersionOptions(json: true)))
    #expect(throws: UsageError.self) { try parseArguments(["bogus"]) }
}
