import Foundation
import Testing
@testable import CaretakerCore

// The public-runner probe: it reads the runner registrations on this Mac and asks GitHub for each
// repository's visibility. Every case below uses fixture directories and a fake lookup, never the
// real runners directory and never the GitHub API.

private let ready = NativeNotificationSettings(authorizationStatus: .authorized, alertSetting: .enabled,
                                               notificationCenterSetting: .enabled)

/// A lookup that answers from a fixture table and records what it was asked.
final class FakeVisibilityLookup: RepositoryVisibilityLookup, @unchecked Sendable {
    private let lock = NSLock()
    private var _answers: [String: VisibilityLookupResult]
    private var _asked: [String] = []

    init(_ answers: [String: VisibilityLookupResult]) { self._answers = answers }

    var asked: [String] { lock.withLock { _asked } }

    func visibility(owner: String, repository: String) async -> VisibilityLookupResult {
        lock.withLock {
            _asked.append("\(owner)/\(repository)")
            return _answers["\(owner)/\(repository)"] ?? .failed(reason: "no fixture for \(owner)/\(repository)")
        }
    }
}

/// Writes a runner registration file. The real file is UTF-8 JSON with a byte-order mark.
private func writeRunner(_ root: String, directory: String, gitHubUrl: String?,
                         bom: Bool = true, malformed: Bool = false) throws {
    let path = root + "/" + directory
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    let body: Data
    if malformed {
        body = Data("not json".utf8)
    } else {
        let json = "{\n  \"agentId\": 2,\n  \"agentName\": \"example-runner\",\n  \"gitHubUrl\": \"\(gitHubUrl ?? "")\"\n}"
        body = Data(json.utf8)
    }
    var bytes = Data()
    if bom { bytes.append(contentsOf: [0xEF, 0xBB, 0xBF]) }
    bytes.append(body)
    try bytes.write(to: URL(fileURLWithPath: path + "/.runner"))
}

/// A monitor session with a probe, driven by literal snapshots.
final class RunnerHarness {
    var clock = SnapshotClock()
    let directory: StateDirectory
    let notifier: FakeNotifier
    let lookup: FakeVisibilityLookup
    let root: String
    var messages: [String] = []
    var session: MonitorSession!

    init(answers: [String: VisibilityLookupResult], policy: WritePolicy = .defaults) throws {
        root = try temporaryDirectory()
        directory = try StateDirectory.prepare(temporaryDirectory())
        notifier = FakeNotifier(.settings(ready))
        lookup = FakeVisibilityLookup(answers)
        try restart(policy: policy)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(atPath: directory.path)
    }

    func restart(policy: WritePolicy = .defaults) throws {
        let identity = ProcessIdentity(pid: 9, startSeconds: 1, startMicroseconds: 0, startAbsoluteTicks: 1)
        let probe = PublicRunnerProbe(root: root, lookup: lookup)
        session = try MonitorSession(policy: policy, directory: directory, notifier: notifier,
                                     instance: MonitorInstance(instanceId: UUID(), pid: 9, processIdentity: identity,
                                                              startedAt: clock.date),
                                     probe: probe,
                                     now: { [unowned self] in self.clock.date },
                                     log: { [unowned self] in self.messages.append($0) })
    }

    func step(after seconds: UInt64 = 10) async throws {
        try await session.sample(clock.next([], seconds: seconds))
    }

    var outcome: PublicRunnerProbeOutcome? { session.state.publicRunnerProbe }
}

@Test func publicRunnerOpensAnIncidentAndAlerts() async throws {
    let h = try RunnerHarness(answers: ["example-org/public-thing": .visibility(.public)])
    try writeRunner(h.root, directory: "public-thing", gitHubUrl: "https://github.com/example-org/public-thing")
    try await h.step()

    let outcome = try #require(h.outcome)
    #expect(outcome.passed == false)
    #expect(outcome.complete)
    #expect(outcome.publicRunners.count == 1)
    #expect(outcome.publicRunners[0].directoryName == "public-thing")
    #expect(outcome.publicRunners[0].fullName == "example-org/public-thing")

    let incidents = h.session.state.incidents
    #expect(incidents.count == 1)
    let incident = try #require(incidents.first)
    #expect(incident.status == .active)
    #expect(incident.publicRunner?.opening.count == 1)
    #expect(h.notifier.submitted.count == 1)
    #expect(h.notifier.submitted[0].title == "Caretaker: public runner")
    #expect(h.notifier.submitted[0].body.contains("public-thing"))
    #expect(h.notifier.submitted[0].body.contains("example-org/public-thing"))
    #expect(h.notifier.submitted[0].identifier == incident.notificationID)
    // The persisted state carries the incident, not only the in-memory one.
    #expect(try h.directory.readState()?.incidents.count == 1)
    #expect(try h.directory.readState()?.incidents.first?.publicRunner?.opening.count == 1)

    let data = Data(try jsonDocument(IncidentsDocument(incidents: incidents)))
    let document = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let listed = try #require(document["incidents"] as? [[String: Any]])
    #expect(listed[0]["kind"] as? String == "public-runner")
    let runner = try #require(listed[0]["public_runner"] as? [String: Any])
    let opening = try #require(runner["opening"] as? [[String: Any]])
    #expect(opening[0]["directory_name"] as? String == "public-thing")
    #expect(opening[0]["owner"] as? String == "example-org")
    #expect(opening[0]["repository"] as? String == "public-thing")
}

@Test func onlyPrivateRunnersPass() async throws {
    let h = try RunnerHarness(answers: ["example-org/secret": .visibility(.private),
                                         "example-org/internal": .visibility(.internal)])
    try writeRunner(h.root, directory: "secret", gitHubUrl: "https://github.com/example-org/secret")
    try writeRunner(h.root, directory: "internal", gitHubUrl: "https://github.com/example-org/internal")
    try await h.step()

    let outcome = try #require(h.outcome)
    #expect(outcome.passed)
    #expect(outcome.complete)
    #expect(outcome.publicRunners.isEmpty)
    #expect(outcome.runnerCount == 2)
    #expect(h.session.state.incidents.isEmpty)
    #expect(h.notifier.submitted.isEmpty)
}

@Test func directoryWithoutRunnerFileIsSkipped() async throws {
    let h = try RunnerHarness(answers: ["example-org/secret": .visibility(.private)])
    try writeRunner(h.root, directory: "secret", gitHubUrl: "https://github.com/example-org/secret")
    // A leftover directory with no registration file is not a runner.
    try FileManager.default.createDirectory(atPath: h.root + "/reviewsion-extensions",
                                            withIntermediateDirectories: true)
    try await h.step()

    let outcome = try #require(h.outcome)
    #expect(outcome.passed)
    #expect(outcome.complete)
    #expect(outcome.runnerCount == 1)
    #expect(h.lookup.asked == ["example-org/secret"])
    #expect(h.session.state.incidents.isEmpty)
    #expect(h.notifier.submitted.isEmpty)
}

@Test func bomPrefixedRegistrationIsParsed() throws {
    let root = try temporaryDirectory()
    try writeRunner(root, directory: "caretaker", gitHubUrl: "https://github.com/example-org/caretaker")
    let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: root + "/caretaker/.runner")))
    #expect(bytes.prefix(3) == [0xEF, 0xBB, 0xBF])

    let (results, rootError) = readRunnerRegistrations(in: root)
    #expect(rootError == nil)
    #expect(results.count == 1)
    let parsed: RunnerRegistration? = results.first.flatMap { result in
        if case .registered(let value) = result { return value }
        return nil
    }
    let registration = try #require(parsed)
    #expect(registration.directoryName == "caretaker")
    #expect(registration.owner == "example-org")
    #expect(registration.repository == "caretaker")
    #expect(registration.gitHubUrl == "https://github.com/example-org/caretaker")
    try? FileManager.default.removeItem(atPath: root)
}

@Test func apiFailureIsUnknownAndNotPublic() async throws {
    let h = try RunnerHarness(answers: ["example-org/secret": .failed(reason: "gh: not logged in")])
    try writeRunner(h.root, directory: "secret", gitHubUrl: "https://github.com/example-org/secret")
    try await h.step()

    let outcome = try #require(h.outcome)
    #expect(outcome.publicRunners.isEmpty)
    #expect(outcome.passed)
    #expect(outcome.complete == false)
    #expect(outcome.unknownVisibility.count == 1)
    #expect(outcome.unknownVisibility[0].directoryName == "secret")
    #expect(outcome.unknownVisibility[0].reason.contains("not logged in"))
    // An unknown result is reported, not silently ignored, and never opens a public-runner incident.
    #expect(h.session.state.incidents.isEmpty)
    #expect(h.notifier.submitted.isEmpty)
    #expect(h.session.state.lastError?.kind == "public_runner_probe_incomplete")
    #expect(h.messages.count == 1)

    // A probe that could not check every repository is visible where fleet looks: the monitor is
    // degraded, which fleet's health gate still passes.
    var report = assessStatus(.present(h.session.state, lockHeld: true, processMatches: true), now: h.clock.date)
    #expect(report.health == .degraded)
    #expect(report.reasons == ["public_runner_probe_incomplete"])
    #expect(statusText(report).contains("public runner probe: incomplete"))
    #expect(assessFleetHealth(report, ownRevision: nil, services: nil).status == .healthy)

    // The next complete probe clears the reason.
    h.lookup.setAnswer("example-org/secret", .visibility(.private))
    try await h.step(after: 3600)
    report = assessStatus(.present(h.session.state, lockHeld: true, processMatches: true), now: h.clock.date)
    #expect(report.health == .healthy)
    #expect(statusText(report).contains("public runner probe: passed"))
}

@Test func aPrivateRepositoryMadePublicLaterOpensAnIncident() async throws {
    let h = try RunnerHarness(answers: ["example-org/secret": .visibility(.private)])
    try writeRunner(h.root, directory: "secret", gitHubUrl: "https://github.com/example-org/secret")
    try await h.step()
    #expect(h.session.state.incidents.isEmpty)

    h.lookup.setAnswer("example-org/secret", .visibility(.public))
    // Nothing is found before the next probe is due.
    try await h.step(after: 10)
    #expect(h.session.state.incidents.isEmpty)
    try await h.step(after: 3600)
    #expect(h.session.state.incidents.count == 1)
    #expect(h.session.state.incidents[0].status == .active)
    #expect(h.notifier.submitted.count == 1)
}

@Test func unreadableRegistrationIsReportedAndNotIgnored() async throws {
    let h = try RunnerHarness(answers: [:])
    try writeRunner(h.root, directory: "broken", gitHubUrl: nil, malformed: true)
    try await h.step()

    let outcome = try #require(h.outcome)
    #expect(outcome.publicRunners.isEmpty)
    #expect(outcome.complete == false)
    #expect(outcome.unreadableRegistrations.count == 1)
    #expect(outcome.unreadableRegistrations[0].directoryName == "broken")
    #expect(outcome.unreadableRegistrations[0].problem == .malformed)
    #expect(h.session.state.incidents.isEmpty)
    #expect(h.notifier.submitted.isEmpty)
}

@Test func anIncompleteProbeDoesNotResolveAnOpenIncident() async throws {
    let h = try RunnerHarness(answers: ["example-org/public-thing": .visibility(.public)])
    try writeRunner(h.root, directory: "public-thing", gitHubUrl: "https://github.com/example-org/public-thing")
    try await h.step()
    #expect(h.session.state.incidents.count == 1)
    let id = h.session.state.incidents[0].id

    // The repository cannot be checked any more: the finding stands.
    h.lookup.setAnswer("example-org/public-thing", .failed(reason: "gh: timeout"))
    try await h.step(after: 3600)
    #expect(h.session.state.incidents.count == 1)
    #expect(h.session.state.incidents[0].id == id)
    #expect(h.session.state.incidents[0].status == .active)

    // A complete probe with no public runner resolves it, and no recovery alert is sent.
    h.lookup.setAnswer("example-org/public-thing", .visibility(.private))
    try await h.step(after: 3600)
    #expect(h.session.state.incidents[0].status == .resolved)
    #expect(h.notifier.submitted.count == 1)
}

@Test func theProbeRunsOnItsOwnCadence() async throws {
    let h = try RunnerHarness(answers: ["example-org/secret": .visibility(.private)])
    try writeRunner(h.root, directory: "secret", gitHubUrl: "https://github.com/example-org/secret")
    try await h.step()
    #expect(h.lookup.asked.count == 1)
    try await h.step(after: 10)
    try await h.step(after: 10)
    #expect(h.lookup.asked.count == 1)
    try await h.step(after: 3600)
    #expect(h.lookup.asked.count == 2)
}

@Test func fleetHealthWarnsWhileAPublicRunnerIncidentIsActive() async throws {
    let h = try RunnerHarness(answers: ["example-org/public-thing": .visibility(.public)])
    try writeRunner(h.root, directory: "public-thing", gitHubUrl: "https://github.com/example-org/public-thing")
    try await h.step()

    let report = assessStatus(.present(h.session.state, lockHeld: true, processMatches: true), now: h.clock.date)
    let document = assessFleetHealth(report, ownRevision: nil, services: nil)
    #expect(document.checks.publicRunner.status == .warn)
    #expect(document.checks.publicRunner.activeIncidents == 1)
    #expect(document.status == .healthy)
}

@Test func configurationCarriesTheProbeInterval() throws {
    let policy = try parsePolicy(Array("""
        {"public_runner_probe_interval_seconds": 900}
        """.utf8))
    #expect(policy.publicRunnerProbeIntervalSeconds == 900)
    #expect(WritePolicy.defaults.publicRunnerProbeIntervalSeconds == 3600)
    #expect(throws: ConfigError.outOfRange(key: "public_runner_probe_interval_seconds",
                                           rule: "finite, 60 to 86400")) {
        try parsePolicy(Array("{\"public_runner_probe_interval_seconds\": 10}".utf8))
    }
    #expect(throws: ConfigError.unknownKey("nonsense")) {
        try parsePolicy(Array("{\"nonsense\": 1}".utf8))
    }
}

@Test func stateWrittenBeforeTheProbeFieldStillDecodes() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let identity = ProcessIdentity(pid: 3, startSeconds: 1, startMicroseconds: 0, startAbsoluteTicks: 1)
    let instance = MonitorInstance(instanceId: UUID(), pid: 3, processIdentity: identity, startedAt: Date())
    let state = MonitorState(monitor: instance, policy: .defaults, at: Date())
    var object = try #require(try JSONSerialization.jsonObject(with: Data(try jsonDocument(state))) as? [String: Any])
    // A state file from before the probe existed has no public_runner_probe key.
    object.removeValue(forKey: "public_runner_probe")
    let data = try JSONSerialization.data(withJSONObject: object)
    try data.write(to: URL(fileURLWithPath: directory.path + "/state.json"))
    let decoded = try #require(try directory.readState())
    #expect(decoded.publicRunnerProbe == nil)
    try? FileManager.default.removeItem(atPath: root)
}

@Test func aRunnerOutsideGitHubIsReportedAndNotIgnored() throws {
    let root = try temporaryDirectory()
    try writeRunner(root, directory: "elsewhere", gitHubUrl: "https://gitlab.com/owner/repository")
    let (results, rootError) = readRunnerRegistrations(in: root)
    #expect(rootError == nil)
    #expect(results.count == 1)
    guard case .failed(let directoryName, let problem) = results[0] else {
        Issue.record("expected an unreadable registration")
        return
    }
    #expect(directoryName == "elsewhere")
    #expect(problem == .unexpectedGitHubUrl)
    try? FileManager.default.removeItem(atPath: root)
}

@Test func aMissingGhCliIsAnUnknownResult() async {
    let lookup = GhRepositoryVisibilityLookup(executable: "/nonexistent/gh", timeoutSeconds: 5)
    let result = await lookup.visibility(owner: "example-org", repository: "caretaker")
    guard case .failed(let reason) = result else {
        Issue.record("expected a failed lookup")
        return
    }
    #expect(reason.contains("gh"))
}

@Test func aChildProcessIsRunWithABoundedWait() async throws {
    let echoed = await runProcess(executable: "/bin/echo", arguments: ["hello"], timeoutSeconds: 10)
    #expect(echoed.exitCode == 0)
    #expect(echoed.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
    #expect(echoed.timedOut == false)
    #expect(echoed.launchFailure == nil)

    let slow = await runProcess(executable: "/bin/sleep", arguments: ["30"], timeoutSeconds: 0.5)
    #expect(slow.timedOut)
    #expect(slow.launchFailure == nil)

    // A child that ignores SIGTERM is killed, and the grandchild that keeps the pipes open does not
    // hold the caller: the call returns within the kill patience, not after the grandchild's sleep.
    let started = Date()
    let stubborn = await runProcess(executable: "/bin/sh", arguments: ["-c", "trap '' TERM; sleep 8"],
                                    timeoutSeconds: 0.3)
    #expect(stubborn.timedOut)
    #expect(stubborn.exitCode != 0)
    #expect(Date().timeIntervalSince(started) < 6)

    // A grandchild that outlives a child that exited normally keeps the pipes open. The call keeps what
    // the child wrote and returns after the short drain wait, not after the grandchild's sleep.
    let orphanStarted = Date()
    let orphaning = await runProcess(executable: "/bin/sh", arguments: ["-c", "echo hi; sleep 8 &"],
                                     timeoutSeconds: 10)
    #expect(orphaning.timedOut == false)
    #expect(orphaning.exitCode == 0)
    #expect(orphaning.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hi")
    #expect(Date().timeIntervalSince(orphanStarted) < 5)

    // Output larger than a pipe buffer is collected whole.
    let large = await runProcess(executable: "/bin/sh",
                                 arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' a"], timeoutSeconds: 10)
    #expect(large.exitCode == 0)
    #expect(large.stdout.utf8.count == 300_000)

    let missing = await runProcess(executable: "/nonexistent/binary", arguments: [], timeoutSeconds: 5)
    #expect(missing.launchFailure != nil)
}

private extension FakeVisibilityLookup {
    func setAnswer(_ repository: String, _ result: VisibilityLookupResult) {
        lock.withLock { _answers[repository] = result }
    }
}
