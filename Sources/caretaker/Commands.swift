import CaretakerCore
import Darwin
import Foundation

/// Resolves XDG defaults. Environment contents are never printed.
func defaultPaths() -> RuntimePaths {
    let environment = ProcessInfo.processInfo.environment
    guard let home = userHomeDirectory(environment: environment) else {
        fail("cannot determine the home directory", code: 1)
    }
    return runtimePaths(environment: environment, home: home)
}

func emit(_ bytes: [UInt8]) {
    do { try writeAll(STDOUT_FILENO, bytes) } catch { fail(error.description, code: 1) }
}

func emitJSON<T: Encodable>(_ value: T) {
    let bytes: [UInt8]
    do { bytes = try jsonDocument(value) } catch { fail("JSON encoding failed: \(error)", code: 1) }
    emit(bytes)
}

// MARK: - status / incidents

private func loadState(_ path: String) -> Result<MonitorState?, StoreError> {
    do {
        guard let directory = try StateDirectory.inspect(path) else { return .success(nil) }
        return .success(try directory.readState())
    } catch {
        return .failure(error)
    }
}

/// Whether the recorded PID is a live same-user process with the recorded start identity. Nil when it
/// cannot be verified: collection failed, or no row for the PID was observed (which does not prove the
/// process is gone). False only when an observed row has a different start identity.
private func processMatches(_ instance: MonitorInstance) -> Bool? {
    guard let snapshot = try? collectSnapshot() else { return nil }
    guard let row = snapshot.processes.first(where: { $0.identity.pid == instance.pid }) else { return nil }
    return row.identity == instance.processIdentity
}

/// Reads the monitor state and derives its health, as `status` and `fleet health` both report it.
func currentStatusReport(stateDirectory: String?) -> StatusReport {
    let path = stateDirectory ?? defaultPaths().stateDirectory
    let input: StatusInput
    do throws(StoreError) {
        if let directory = try StateDirectory.inspect(path), let state = try directory.readState() {
            let lockHeld = try MonitorLock.isHeld(in: directory)
            input = .present(state, lockHeld: lockHeld, processMatches: lockHeld ? processMatches(state.monitor) : nil)
        } else {
            input = .missing
        }
    } catch {
        input = .unreadable(error)
    }
    return assessStatus(input, now: Date())
}

func runStatus(_ options: InspectOptions) -> Int32 {
    let report = currentStatusReport(stateDirectory: options.stateDirectory)
    if options.json { emitJSON(report) } else { emit(Array(statusText(report).utf8)) }
    return report.exitCode
}

func runIncidents(_ options: InspectOptions) -> Int32 {
    let path = options.stateDirectory ?? defaultPaths().stateDirectory
    switch loadState(path) {
    case .failure(let error):
        fail("cannot read monitor state: \(error.description)", code: 1)
    case .success(nil):
        fail("no monitor state found", code: 1)
    case .success(.some(let state)):
        if options.json {
            emitJSON(IncidentsDocument(incidents: state.incidents))
        } else {
            emit(Array(incidentsText(state.incidents).utf8))
        }
        return 0
    }
}

// MARK: - monitor

/// The probe over the self-hosted runners registered on this Mac. It reads the runners' own
/// registration files and asks GitHub for each repository's visibility through the installed `gh` CLI.
private func publicRunnerProbe() -> PublicRunnerProbe? {
    let environment = ProcessInfo.processInfo.environment
    guard let home = userHomeDirectory(environment: environment) else { return nil }
    let lookup = GhRepositoryVisibilityLookup(executable: GhRepositoryVisibilityLookup.resolveExecutable())
    return PublicRunnerProbe(root: defaultRunnerRoot(home: home), lookup: lookup)
}

/// Lets SIGTERM/SIGINT end the loop cleanly so shutdown is recorded.
private final class StopSignal: @unchecked Sendable {
    private var sources: [DispatchSourceSignal] = []

    init(cancel task: Task<Void, Never>) {
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { task.cancel() }
            source.resume()
            sources.append(source)
        }
    }
}

nonisolated(unsafe) private var stopSignal: StopSignal?

func runMonitor(_ options: MonitorOptions) -> Never {
    let paths = defaultPaths()
    let policy: WritePolicy
    do { policy = try loadPolicy(at: options.configPath ?? paths.configFile) } catch { fail(error.description, code: 1) }
    let directory: StateDirectory
    let lock: MonitorLock
    do {
        directory = try StateDirectory.prepare(options.stateDirectory ?? paths.stateDirectory)
        lock = try MonitorLock.acquire(in: directory)
    } catch {
        fail(error.description, code: 1)
    }
    let first: Snapshot
    do { first = try collectSnapshot() } catch { fail("sampling failed: \(error.description)", code: 1) }
    guard let own = first.processes.first(where: { $0.identity.pid == getpid() }) else {
        fail("own process identity was not observed in the first sample", code: 1)
    }
    let instance = MonitorInstance(instanceId: UUID(), pid: getpid(), processIdentity: own.identity,
                                   startedAt: Date(), runtime: RuntimeIdentity.resolve(from: Bundle.main))
    let session: MonitorSession
    do {
        session = try MonitorSession(policy: policy, directory: directory, notifier: NativeNotifier(), instance: instance,
                                     probe: publicRunnerProbe())
    } catch {
        fail(error.description, code: 1)
    }
    let box = SessionBox(session: session, lock: lock)
    let loop = Task.detached {
        await monitorLoop(box, first: first, policy: policy, samples: options.samples)
    }
    stopSignal = StopSignal(cancel: loop)
    Task.detached {
        await loop.value
        do throws(StoreError) { try box.session.stop() } catch { fail("recording shutdown failed: \(error.description)", code: 1) }
        withExtendedLifetime(box.lock) {}
        exit(box.failed ? 1 : 0)
    }
    dispatchMain()
}

/// Owns the session for the loop task only.
private final class SessionBox: @unchecked Sendable {
    let session: MonitorSession
    let lock: MonitorLock
    var failed = false

    init(session: MonitorSession, lock: MonitorLock) {
        self.session = session
        self.lock = lock
    }
}

private func monitorLoop(_ box: SessionBox, first: Snapshot, policy: WritePolicy, samples: Int?) async {
    let session = box.session
    let interval = UInt64(policy.sampleIntervalSeconds * 1e9)
    var pending: Snapshot? = first
    var started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    var count = 0
    do {
        while !Task.isCancelled {
            if pending == nil {
                started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                session.begin(.collect)
                do {
                    pending = try collectSnapshot()
                    session.complete(.collect)
                } catch {
                    try session.collectionFailed(error.description)
                }
            }
            if let snapshot = pending { try await session.sample(snapshot) }
            pending = nil
            count += 1
            if let samples, count >= samples { break }
            session.begin(.wait)
            // Wait on the awake clock in bounded steps so heartbeats continue during long intervals.
            let deadline = started + interval
            while true {
                let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                guard now < deadline else { break }
                try await Task.sleep(nanoseconds: min(deadline - now, 30_000_000_000))
                try session.heartbeatIfDue()
            }
            session.complete(.wait)
        }
    } catch is CancellationError {
        return
    } catch let error as StoreError {
        box.failed = true
        try? writeAll(STDERR_FILENO, Array("caretaker: state persistence failed: \(error.description)\n".utf8))
    } catch {
        box.failed = true
        try? writeAll(STDERR_FILENO, Array("caretaker: monitor failed: \(error)\n".utf8))
    }
}

// MARK: - notifications

private struct NotificationStatusDocument: Encodable {
    let readiness: NotificationReadiness
    let bundleIdentifierMatches: Bool
    @ExplicitNull var lastSetup: NotificationSetup?
    @ExplicitNull var setupError: String?
}

func runNotifications(_ command: NotificationsCommand) async -> Int32 {
    let notifier = NativeNotifier()
    switch command {
    case .status(let options):
        let readiness = NotificationReadiness(await notifier.availability(), checkedAt: Date())
        var setup: NotificationSetup?
        var setupError: String?
        do {
            setup = try StateDirectory.inspect(options.stateDirectory ?? defaultPaths().stateDirectory)?.readSetup()
        } catch {
            setupError = error.description
        }
        let document = NotificationStatusDocument(readiness: readiness,
                                                  bundleIdentifierMatches: NativeNotifier.bundleProblem() == nil,
                                                  lastSetup: setup, setupError: setupError)
        if options.json {
            emitJSON(document)
        } else {
            var text = "notifications: \(readiness.state.rawValue)"
            if let settings = readiness.settings {
                text += " (\(settings.summaryText))"
            }
            if let auth = setup?.authorization {
                text += "\nlast authorize: \(auth.outcome.rawValue) at \(timestampText(auth.completedAt))"
            }
            if let test = setup?.selfTest {
                text += "\nlast self-test: \(test.outcome.rawValue) at \(timestampText(test.completedAt)); own id delivered: "
                    + (test.ownIdentifierDelivered.map { $0 ? "yes" : "no" } ?? "unknown")
            }
            if let setupError { text += "\nsetup result: \(setupError)" }
            emit(Array((text + "\n").utf8))
        }
        return readiness.state == .ready ? 0 : 1

    case .authorize(let stateDirectory):
        let requested = Date()
        let result: AuthorizationResult
        if let problem = NativeNotifier.bundleProblem() {
            result = AuthorizationResult(requestedAt: requested, completedAt: Date(), outcome: .unavailable,
                                         reason: problem.rawValue, readiness: readiness(.unavailable(problem)),
                                         settingsAfter: nil)
        } else {
            let answer = await notifier.requestAlertAuthorization()
            let after = await notifier.availability()
            let settings: NativeNotificationSettings? = if case .settings(let s) = after { s } else { nil }
            let (outcome, reason): (AuthorizationResult.Outcome, String?) = switch answer {
            case .value(.success(true)): (.granted, nil)
            case .value(.success(false)): (.notGranted, nil)
            case .value(.failure(let failure)): (.error, failure.reason)
            case .timedOut: (.timedOut, nil)
            case .busy: (.unavailable, NotificationUnavailable.callPending.rawValue)
            }
            result = AuthorizationResult(requestedAt: requested, completedAt: Date(), outcome: outcome, reason: reason,
                                         readiness: readiness(after), settingsAfter: settings)
        }
        let saved = record(stateDirectory) { $0.authorization = result }
        emitJSON(result)
        return result.outcome == .granted && result.readiness == .ready && saved ? 0 : 1

    case .test(let stateDirectory):
        let identifier = "\(productBundleIdentifier).self-test.\(UUID().uuidString.lowercased())"
        let requested = Date()
        let state = readiness(await notifier.availability())
        var outcome = SelfTestResult.Outcome.notReady
        var reason: String? = state.rawValue
        var delivered: Bool?
        if state == .ready {
            let request = NotificationRequest(identifier: identifier, title: "Caretaker self-test",
                                              body: "Self-test alert from caretaker notifications test.")
            switch await notifier.submit(request) {
            case .accepted:
                (outcome, reason) = (.accepted, nil)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if case .value(let found) = await notifier.isDelivered(identifier) { delivered = found }
            case .failed(let why): (outcome, reason) = (.failed, why)
            case .timedOut: (outcome, reason) = (.timedOut, nil)
            case .unavailable(let why): (outcome, reason) = (.notReady, why.rawValue)
            }
        }
        let result = SelfTestResult(testIdentifier: identifier, requestedAt: requested, completedAt: Date(),
                                    outcome: outcome, reason: reason, readiness: state, ownIdentifierDelivered: delivered)
        let saved = record(stateDirectory) { $0.selfTest = result }
        emitJSON(result)
        return outcome == .accepted && saved ? 0 : 1
    }
}

/// Writes the setup result so a LaunchServices launch can be checked after it exits.
private func record(_ stateDirectory: String?, _ change: (inout NotificationSetup) -> Void) -> Bool {
    do {
        let directory = try StateDirectory.prepare(stateDirectory ?? defaultPaths().stateDirectory)
        try directory.updateSetup(change)
        return true
    } catch {
        try? writeAll(STDERR_FILENO, Array("caretaker: recording the setup result failed: \(error.description)\n".utf8))
        return false
    }
}
