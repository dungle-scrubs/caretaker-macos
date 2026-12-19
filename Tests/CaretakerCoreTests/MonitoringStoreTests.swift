import Darwin
import Foundation
import Testing
@testable import CaretakerCore

// Seam (machine-made): StateDirectory, MonitorLock and MonitorSession over temporary directories,
// with an in-memory fake Notifier. Nothing here touches UserNotifications or user paths.

private func mode(_ path: String) -> mode_t {
    var info = stat()
    precondition(lstat(path, &info) == 0)
    return info.st_mode & 0o7777
}

private func contents(_ path: String) -> [UInt8]? {
    FileManager.default.contents(atPath: path).map(Array.init)
}

private let identity = ProcessIdentity(pid: 99, startSeconds: 1, startMicroseconds: 2, startAbsoluteTicks: 3)
private let instance = MonitorInstance(instanceId: UUID(), pid: 99, processIdentity: identity,
                                       startedAt: Date(timeIntervalSince1970: 0))
private let shortPolicy = try! WritePolicy(sampleIntervalSeconds: 10, sustainedWindowSeconds: 30,
                                           writeThresholdBytesPerSecond: 1_000)
private let readySettings = NativeNotificationSettings(authorizationStatus: .authorized, alertSetting: .enabled,
                                                       notificationCenterSetting: .enabled)

final class FakeNotifier: Notifier, @unchecked Sendable {
    private let lock = NSLock()
    private var _availability: NotificationAvailability
    private var _outcome: SubmitOutcome
    private var _submitted: [NotificationRequest] = []
    private(set) var availabilityCalls = 0

    init(_ availability: NotificationAvailability, outcome: SubmitOutcome = .accepted) {
        _availability = availability
        _outcome = outcome
    }

    var submitted: [NotificationRequest] { lock.withLock { _submitted } }

    func availability() async -> NotificationAvailability {
        lock.withLock {
            availabilityCalls += 1
            return _availability
        }
    }

    func submit(_ request: NotificationRequest) async -> SubmitOutcome {
        lock.withLock {
            _submitted.append(request)
            return _outcome
        }
    }
}

/// Drives a session with literal snapshots; the session clock follows the snapshot clock.
final class Harness {
    var clock = SnapshotClock()
    let directory: StateDirectory
    let notifier: FakeNotifier
    var session: MonitorSession!

    init(directory: StateDirectory, notifier: FakeNotifier, clock: SnapshotClock = SnapshotClock()) throws {
        self.directory = directory
        self.notifier = notifier
        self.clock = clock
        session = try MonitorSession(policy: shortPolicy, directory: directory, notifier: notifier,
                                     instance: instance, now: { [unowned self] in self.clock.date })
    }

    func step(_ rows: [Row]) async throws {
        try await session.sample(clock.next(rows))
    }

    /// Baseline plus `count` intervals of 10,000 B per 10 s (1,000 B/s) for each row.
    func write(_ rows: inout [Row], intervals count: Int) async throws {
        for _ in 0..<count {
            for index in rows.indices { rows[index].disk += 10_000 }
            try await step(rows)
        }
    }
}

@Test func stateDirectoryIsPrivateAndInspectionCreatesNothing() throws {
    let root = try temporaryDirectory()
    let path = root + "/state/caretaker"
    #expect(try StateDirectory.inspect(path) == nil)
    #expect(!FileManager.default.fileExists(atPath: root + "/state"))

    let directory = try StateDirectory.prepare(path)
    #expect(mode(path) == 0o700)
    #expect(mode(root + "/state") == 0o700)
    try directory.writeAtomically("x.json", Array("{}".utf8), limit: 16, durability: .normal)
    #expect(mode(path + "/x.json") == 0o600)
    let lock = try MonitorLock.acquire(in: directory)
    #expect(mode(path + "/monitor.lock") == 0o600)
    _ = lock

    #expect(chmod(path, 0o755) == 0)
    #expect(throws: StoreError.insecureMode(mode: 0o755)) { try StateDirectory.prepare(path) }
    let link = root + "/link"
    #expect(symlink(path, link) == 0)
    #expect(throws: StoreError.symlinkRefused(name: "state directory")) { try StateDirectory.inspect(link) }
}

@Test func symlinksAndOversizeFilesAreRefused() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let outside = root + "/outside.json"
    try Data("{}".utf8).write(to: URL(fileURLWithPath: outside))
    #expect(symlink(outside, directory.path + "/state.json") == 0)
    #expect(throws: StoreError.symlinkRefused(name: "state.json")) { try directory.readState() }
    #expect(throws: StoreError.symlinkRefused(name: "state.json")) {
        try directory.writeAtomically("state.json", Array("{}".utf8), limit: 16, durability: .normal)
    }
    #expect(contents(outside) == Array("{}".utf8))
    unlink(directory.path + "/state.json")

    let big = [UInt8](repeating: 0x20, count: MonitorLimits.maxStateBytes + 1)
    try Data(big).write(to: URL(fileURLWithPath: directory.path + "/state.json"))
    #expect(throws: StoreError.tooLarge(name: "state.json", limitBytes: 1_048_576)) { try directory.readState() }
    #expect(throws: StoreError.tooLarge(name: "x", limitBytes: 4)) {
        try directory.writeAtomically("x", big, limit: 4, durability: .normal)
    }
    #expect(mkdir(directory.path + "/dir.json", 0o700) == 0)
    #expect(throws: StoreError.notRegularFile(name: "dir.json")) { try directory.read("dir.json", limit: 10) }
}

@Test func failedReplacementKeepsThePreviousFile() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    try directory.writeAtomically("state.json", Array("old".utf8), limit: 64, durability: .full)
    // A planted symlink at the temporary name makes the replacement fail before rename.
    #expect(symlink(root + "/elsewhere", directory.path + "/.state.json.tmp") == 0)
    #expect(throws: StoreError.symlinkRefused(name: ".state.json.tmp")) {
        try directory.writeAtomically("state.json", Array("new".utf8), limit: 64, durability: .full)
    }
    #expect(contents(directory.path + "/state.json") == Array("old".utf8))
    #expect(!FileManager.default.fileExists(atPath: root + "/elsewhere"))
    var planted = stat()
    #expect(lstat(directory.path + "/.state.json.tmp", &planted) == 0 && (planted.st_mode & S_IFMT) == S_IFLNK)
}

@Test func malformedAndFutureStateArePreservedAndRefused() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let path = directory.path + "/state.json"
    let cases: [(String, StoreError)] = [
        ("{not json", .malformed(name: "state.json")),
        (#"{"schema_version": 1, "monitor": 5}"#, .malformed(name: "state.json")),
        (#"{"schema_version": 2, "anything": "future"}"#, .futureSchema(name: "state.json", version: 2)),
    ]
    for (text, expected) in cases {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        #expect(throws: expected) {
            try MonitorSession(policy: shortPolicy, directory: directory,
                               notifier: FakeNotifier(.unavailable(.requiresAppBundle)), instance: instance)
        }
        #expect(contents(path) == Array(text.utf8))
    }
}

@Test func singleWriterLockContention() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    #expect(try MonitorLock.isHeld(in: directory) == false)
    #expect(!FileManager.default.fileExists(atPath: directory.path + "/monitor.lock"))
    var holder: MonitorLock? = try MonitorLock.acquire(in: directory)
    #expect(try MonitorLock.isHeld(in: directory))
    #expect(throws: StoreError.lockHeld) { try MonitorLock.acquire(in: directory, waitSeconds: 0.2) }
    _ = holder
    holder = nil
    #expect(try MonitorLock.isHeld(in: directory) == false)
    _ = try MonitorLock.acquire(in: directory, waitSeconds: 0)
}

@Test func fullHistoryStaysWithinTheStateLimit() async throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let harness = try Harness(directory: directory, notifier: FakeNotifier(.unavailable(.requiresAppBundle)))
    // 101 writers with maximal names (64 four-byte scalars after bounding).
    var rows = (0..<101).map { Row(pid: Int32(3_000 + $0), name: String(repeating: "\u{1F600}", count: 200)) }
    try await harness.step(rows)
    try await harness.write(&rows, intervals: 3)
    let state = try #require(try directory.readState())
    #expect(state.incidents.count == 100)
    #expect(state.detector.episodesDeferred == 1)
    #expect(state.degradedReasons.contains("incident_capacity_full"))
    #expect(state.incidents.allSatisfy { $0.writes?.process.name.unicodeScalars.count == 64 })
    let size = try #require(contents(directory.path + "/state.json")).count
    #expect(size < MonitorLimits.maxStateBytes)
    #expect(state.incidents.allSatisfy { $0.notification == .pending(.notReady(.requiresAppBundle)) })
}

@Test func unreadyNotificationsStayPendingWithoutSubmitting() async throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let unready = NativeNotificationSettings(authorizationStatus: .notDetermined, alertSetting: .notSupported,
                                             notificationCenterSetting: .notSupported)
    let notifier = FakeNotifier(.settings(unready))
    let harness = try Harness(directory: directory, notifier: notifier)
    var rows = [Row(pid: 42)]
    try await harness.step(rows)
    try await harness.write(&rows, intervals: 3)
    let state = try #require(try directory.readState())
    #expect(state.incidents.map(\.notification) == [.pending(.notReady(.notDetermined))])
    #expect(state.notificationReadiness.state == .notDetermined)
    #expect(state.degradedReasons.contains("notifications_not_determined"))
    #expect(notifier.submitted.isEmpty)
}

@Test func oneNotificationPerEpisodeAcrossRestart() async throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let notifier = FakeNotifier(.settings(readySettings))
    let first = try Harness(directory: directory, notifier: notifier)
    var rows = [Row(pid: 42, name: "logger\u{7}")]
    try await first.step(rows)
    try await first.write(&rows, intervals: 5)
    #expect(notifier.submitted.count == 1)
    let request = try #require(notifier.submitted.first)
    let saved = try #require(try directory.readState())
    let incident = try #require(saved.incidents.first)
    #expect(request.identifier == "com.dungle-scrubs.caretaker-macos.incident.\(incident.id.uuidString.lowercased())")
    // Intended copy change: alerts carry their detection time (opened at clock 1,040 s).
    #expect(request.body == "Detected 1970-01-01T00:17:20.000Z. logger? (PID 42): process-accounted disk writes "
        + "averaged 1000 B/s over 30 s (29.3 KiB). This is write accounting, not file growth.")
    guard case .accepted = incident.notification else {
        Issue.record("expected accepted, got \(incident.notification)")
        return
    }

    // Restart: same identity keeps writing; the restored incident deduplicates.
    let second = try Harness(directory: directory, notifier: notifier, clock: first.clock)
    try await second.step(rows)
    try await second.write(&rows, intervals: 10)
    #expect(notifier.submitted.count == 1)
    let after = try #require(try directory.readState())
    #expect(after.incidents.map(\.id) == [incident.id])
    #expect(after.incidents[0].status == .active)
    #expect(after.monitor == instance)
}

@Test func inFlightIntentBecomesUnknownAndIsNeverResubmitted() async throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let notifier = FakeNotifier(.settings(readySettings))
    let first = try Harness(directory: directory, notifier: FakeNotifier(.settings(readySettings), outcome: .timedOut))
    var rows = [Row(pid: 42)]
    try await first.step(rows)
    try await first.write(&rows, intervals: 3)
    var state = try #require(try directory.readState())
    guard case .unknownTimeout(let attempted, _) = state.incidents[0].notification else {
        Issue.record("expected unknown_timeout, got \(state.incidents[0].notification)")
        return
    }
    // Simulate a crash between the durable intent and the service answer.
    state.incidents[0].notification = .inFlight(attemptedAt: attempted)
    try directory.writeState(state, durability: .full)

    let second = try Harness(directory: directory, notifier: notifier, clock: first.clock)
    #expect(second.session.state.incidents[0].notification == .unknownAfterRestart(attemptedAt: attempted))
    second.clock.continuousSeconds += 600
    try await second.step(rows)
    try await second.write(&rows, intervals: 3)
    #expect(notifier.submitted.isEmpty)
}

@Test func globalSpacingDelaysTheSecondNotification() async throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let notifier = FakeNotifier(.settings(readySettings))
    let harness = try Harness(directory: directory, notifier: notifier)
    var rows = [Row(pid: 42), Row(pid: 43)]
    try await harness.step(rows)
    try await harness.write(&rows, intervals: 3) // both open at 30 s
    #expect(notifier.submitted.count == 1)
    #expect(harness.session.state.incidents[1].notification == .pending(.spacing))
    try await harness.write(&rows, intervals: 5) // 50 s later: still spaced
    #expect(notifier.submitted.count == 1)
    try await harness.write(&rows, intervals: 1) // 60 s after the first attempt
    #expect(notifier.submitted.count == 2)
}

// MARK: - Fixed temporary file safety (issue 01)

/// Runs `body` on its own thread and reports whether it finished within `seconds`. A body that blocks
/// forever leaves only that thread parked; the suite continues.
private final class ResultBox<T>: @unchecked Sendable { var value: T? }

private func finishes<T: Sendable>(within seconds: Double, _ body: @escaping @Sendable () -> T) -> T? {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    Thread {
        box.value = body()
        done.signal()
    }.start()
    return done.wait(timeout: .now() + seconds) == .success ? box.value : nil
}

@Test func hardLinkedTemporaryIsRefusedAndNeitherLinkChanges() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    try directory.writeAtomically("state.json", Array("old".utf8), limit: 64, durability: .normal)
    let sentinel = root + "/owned-sentinel.txt"
    let original = Array("Owned fixture. Must not be modified.\n".utf8)
    try Data(original).write(to: URL(fileURLWithPath: sentinel))
    let sentinelMode = mode(sentinel)
    let temporary = directory.path + "/.state.json.tmp"
    #expect(link(sentinel, temporary) == 0)

    #expect(throws: StoreError.unexpectedLinks(name: ".state.json.tmp", count: 2)) {
        try directory.writeAtomically("state.json", Array("new".utf8), limit: 64, durability: .normal)
    }
    #expect(contents(sentinel) == original)
    #expect(contents(temporary) == original)
    #expect(mode(sentinel) == sentinelMode)
    #expect(contents(directory.path + "/state.json") == Array("old".utf8))
}

@Test func fifoTemporaryIsRefusedWithoutBlocking() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    try directory.writeAtomically("state.json", Array("old".utf8), limit: 64, durability: .normal)
    let temporary = directory.path + "/.state.json.tmp"
    #expect(mkfifo(temporary, 0o600) == 0)

    let outcome = finishes(within: 2) { () -> StoreError? in
        do throws(StoreError) {
            try directory.writeAtomically("state.json", Array("new".utf8), limit: 64, durability: .normal)
            return nil
        } catch {
            return error
        }
    }
    #expect(outcome == .some(.notRegularFile(name: ".state.json.tmp")))
    var info = stat()
    #expect(lstat(temporary, &info) == 0 && (info.st_mode & S_IFMT) == S_IFIFO) // preserved
    #expect(contents(directory.path + "/state.json") == Array("old".utf8))
}

@Test func regularPrivateOrphanTemporaryIsRecovered() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let temporary = directory.path + "/.state.json.tmp"
    // A crash left a longer, broader-mode temporary behind; the next write must truncate and reuse it.
    try Data(String(repeating: "stale ", count: 100).utf8).write(to: URL(fileURLWithPath: temporary))
    #expect(chmod(temporary, 0o644) == 0)

    try directory.writeAtomically("state.json", Array("new".utf8), limit: 64, durability: .normal)
    #expect(contents(directory.path + "/state.json") == Array("new".utf8))
    #expect(mode(directory.path + "/state.json") == 0o600)
    #expect(!FileManager.default.fileExists(atPath: temporary))
}

@Test func fifoLockIsRefusedByInspectionWithoutBlocking() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let lockPath = directory.path + "/monitor.lock"
    #expect(mkfifo(lockPath, 0o600) == 0)
    let outcome = finishes(within: 2) { () -> Result<Bool, StoreError> in
        do throws(StoreError) { return .success(try MonitorLock.isHeld(in: directory)) } catch { return .failure(error) }
    }
    #expect(outcome == .some(.failure(.notRegularFile(name: "monitor.lock"))))
    var info = stat()
    #expect(lstat(lockPath, &info) == 0 && (info.st_mode & S_IFMT) == S_IFIFO) // preserved
}

@Test func heartbeatPublishesAtHalfTheBudgetLeavingMargin() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let harness = try Harness(directory: directory, notifier: FakeNotifier(.unavailable(.requiresAppBundle)))
    let started = try #require(try directory.readState()).lastHeartbeatAt
    harness.clock.continuousSeconds += 29
    try harness.session.heartbeatIfDue()
    #expect(try directory.readState()?.lastHeartbeatAt == started) // not yet due
    harness.clock.continuousSeconds += 1 // 30 s: half of the 60 s budget
    try harness.session.heartbeatIfDue()
    #expect(try directory.readState()?.lastHeartbeatAt == started.addingTimeInterval(30))
}

@Test func queuedClosedEpisodesAreLabelledHistorical() throws {
    // Clock: baseline at 1,010 s, opened at 1,040 s (00:17:20).
    var quiet = Series(policy: shortPolicy)
    var row = Row(pid: 42)
    quiet.step([row])
    _ = quiet.writes(&row, disk: [10_000, 10_000, 10_000])
    _ = quiet.writes(&row, disk: [0, 0, 0, 0, 0, 0]) // resolved at 1,100 s (00:18:20)
    let resolved = try #require(quiet.tracker.incidents.first)
    #expect(resolved.status == .resolved && resolved.notification == .pending(.queued))
    #expect(notificationRequest(for: resolved).body == "Detected 1970-01-01T00:17:20.000Z. writer? (PID 42): "
        + "process-accounted disk writes averaged 1000 B/s over 30 s (29.3 KiB). This is write accounting, "
        + "not file growth. Historical episode: resolved at 1970-01-01T00:18:20.000Z after measured quiet.")

    var absent = Series(policy: shortPolicy)
    var other = Row(pid: 43)
    let bystander = Row(pid: 7)
    absent.step([other, bystander])
    for _ in 0..<3 {
        other.disk += 10_000
        absent.step([other, bystander])
    }
    for _ in 0..<3 { absent.step([bystander]) } // observation ended at 1,070 s (00:17:50)
    let ended = try #require(absent.tracker.incidents.first)
    #expect(ended.status == .observationEnded)
    #expect(notificationRequest(for: ended).body == "Detected 1970-01-01T00:17:20.000Z. writer? (PID 43): "
        + "process-accounted disk writes averaged 1000 B/s over 30 s (29.3 KiB). This is write accounting, "
        + "not file growth. Historical episode: observation ended at 1970-01-01T00:17:50.000Z; the process was "
        + "no longer observed, which does not show it exited.")
}

@Test func malformedAndFutureSetupDocumentsArePreservedAndRefused() throws {
    // StateDirectory setup document only; no native authorization or post is involved.
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/caretaker")
    let path = directory.path + "/notification-setup.json"
    let cases: [(String, StoreError)] = [
        ("{not json", .malformed(name: "notification-setup.json")),
        (#"{"schema_version": 2, "authorization": "future"}"#, .futureSchema(name: "notification-setup.json", version: 2)),
    ]
    for (text, expected) in cases {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        #expect(throws: expected) { try directory.readSetup() }
        #expect(throws: expected) { try directory.updateSetup { $0.selfTest = nil } }
        #expect(contents(path) == Array(text.utf8))
    }
}
