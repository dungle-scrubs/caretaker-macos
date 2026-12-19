import Foundation

/// The production bundle identifier the notification identity is tied to.
public let productBundleIdentifier = "com.dungle-scrubs.caretaker-macos"

public enum AuthorizationStatus: String, Sendable, Equatable, Codable {
    case notDetermined = "not_determined"
    case denied
    case authorized
    case provisional
    case ephemeral
    case unknown
}

public enum NotificationSettingValue: String, Sendable, Equatable, Codable {
    case notSupported = "not_supported"
    case disabled
    case enabled
    case unknown
}

/// The native settings exactly as reported, before any readiness judgment.
public struct NativeNotificationSettings: Sendable, Equatable, Codable {
    /// Human-readable form shared by `status` and `notifications status`.
    public var summaryText: String {
        "authorization \(authorizationStatus.rawValue), alerts \(alertSetting.rawValue), "
            + "notification center \(notificationCenterSetting.rawValue)"
    }

    public let authorizationStatus: AuthorizationStatus
    public let alertSetting: NotificationSettingValue
    public let notificationCenterSetting: NotificationSettingValue

    public init(authorizationStatus: AuthorizationStatus, alertSetting: NotificationSettingValue,
                notificationCenterSetting: NotificationSettingValue) {
        self.authorizationStatus = authorizationStatus
        self.alertSetting = alertSetting
        self.notificationCenterSetting = notificationCenterSetting
    }
}

/// Why the native notification service could not be asked at all.
public enum NotificationUnavailable: String, Sendable, Equatable, Codable {
    /// Not running from an app bundle; UNUserNotificationCenter is never touched.
    case requiresAppBundle = "requires_app_bundle"
    /// Bundled, but not under the product identifier.
    case wrongBundleIdentifier = "wrong_bundle_identifier"
    /// The native call did not answer before its deadline.
    case timedOut = "native_call_timed_out"
    /// An earlier native call is still outstanding; no second call is stacked on it.
    case callPending = "native_call_pending"
}

public enum NotificationAvailability: Sendable, Equatable {
    case settings(NativeNotificationSettings)
    case unavailable(NotificationUnavailable)
}

/// Whether a submitted alert could be shown as a banner. Only `ready` permits submission.
public enum ReadinessState: String, Sendable, Equatable, Codable {
    case ready
    case requiresAppBundle = "requires_app_bundle"
    case wrongBundleIdentifier = "wrong_bundle_identifier"
    case timedOut = "native_call_timed_out"
    case callPending = "native_call_pending"
    case notDetermined = "not_determined"
    case denied
    /// Provisional delivery is quiet, history-only; never treated as a warning channel.
    case provisionalOnly = "provisional_only"
    case ephemeralOnly = "ephemeral_only"
    case alertsDisabled = "alerts_disabled"
    case unknownStatus = "unknown_status"
    /// Not yet checked by this monitor instance.
    case unchecked
}

public func readiness(_ availability: NotificationAvailability) -> ReadinessState {
    switch availability {
    case .unavailable(.requiresAppBundle): return .requiresAppBundle
    case .unavailable(.wrongBundleIdentifier): return .wrongBundleIdentifier
    case .unavailable(.timedOut): return .timedOut
    case .unavailable(.callPending): return .callPending
    case .settings(let settings):
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .provisional: return .provisionalOnly
        case .ephemeral: return .ephemeralOnly
        case .unknown: return .unknownStatus
        case .authorized: return settings.alertSetting == .enabled ? .ready : .alertsDisabled
        }
    }
}

public struct NotificationReadiness: Sendable, Equatable, Codable {
    public let state: ReadinessState
    @ExplicitNull public var settings: NativeNotificationSettings?
    @ExplicitNull public var checkedAt: Date?

    public init(_ availability: NotificationAvailability, checkedAt: Date) {
        state = readiness(availability)
        if case .settings(let native) = availability { settings = native } else { settings = nil }
        self.checkedAt = checkedAt
    }

    private init(unchecked: Void) {
        state = .unchecked
        settings = nil
        checkedAt = nil
    }

    public static let unchecked = NotificationReadiness(unchecked: ())
}

public struct NotificationRequest: Sendable, Equatable {
    public let identifier: String
    public let title: String
    public let body: String

    public init(identifier: String, title: String, body: String) {
        self.identifier = identifier
        self.title = title
        self.body = body
    }
}

public enum SubmitOutcome: Sendable, Equatable {
    /// The service accepted the request. Not proof the user saw a banner.
    case accepted
    case failed(reason: String)
    case timedOut
    case unavailable(NotificationUnavailable)
}

/// The boundary between monitoring and the OS notification service.
public protocol Notifier: Sendable {
    func availability() async -> NotificationAvailability
    func submit(_ request: NotificationRequest) async -> SubmitOutcome
}

/// Why an incident's notification has not been attempted yet.
public enum PendingReason: Sendable, Equatable {
    case queued
    /// Waiting for the global spacing since the previous attempt.
    case spacing
    case notReady(ReadinessState)

    var text: String {
        switch self {
        case .queued: return "queued"
        case .spacing: return "spacing"
        case .notReady(let state): return state.rawValue
        }
    }

    init?(text: String) {
        switch text {
        case "queued": self = .queued
        case "spacing": self = .spacing
        default:
            guard let state = ReadinessState(rawValue: text), state != .ready else { return nil }
            self = .notReady(state)
        }
    }
}

/// At-most-once notification lifecycle for one incident.
public enum NotificationOutcome: Sendable, Equatable {
    case pending(PendingReason)
    /// Intent persisted before calling the service.
    case inFlight(attemptedAt: Date)
    /// The service accepted the request; not evidence the banner was seen.
    case accepted(attemptedAt: Date, completedAt: Date)
    case failed(attemptedAt: Date, completedAt: Date, reason: String)
    /// The monitor stopped with an attempt in flight; never resubmitted.
    case unknownAfterRestart(attemptedAt: Date)
    /// The service did not answer before the deadline; never resubmitted.
    case unknownTimeout(attemptedAt: Date, completedAt: Date)

    public var attemptedAt: Date? {
        switch self {
        case .pending: nil
        case .inFlight(let at), .accepted(let at, _), .failed(let at, _, _),
             .unknownAfterRestart(let at), .unknownTimeout(let at, _): at
        }
    }

    public var isPending: Bool {
        if case .pending = self { return true }
        return false
    }
}

extension NotificationOutcome: Codable {
    private enum Keys: String, CodingKey { case state, reason, attemptedAt, completedAt }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        let (state, reason, attempted, completed): (String, String?, Date?, Date?)
        switch self {
        case .pending(let why): (state, reason, attempted, completed) = ("pending", why.text, nil, nil)
        case .inFlight(let at): (state, reason, attempted, completed) = ("in_flight", nil, at, nil)
        case .accepted(let at, let done): (state, reason, attempted, completed) = ("accepted", nil, at, done)
        case .failed(let at, let done, let why): (state, reason, attempted, completed) = ("failed", why, at, done)
        case .unknownAfterRestart(let at): (state, reason, attempted, completed) = ("unknown_after_restart", nil, at, nil)
        case .unknownTimeout(let at, let done): (state, reason, attempted, completed) = ("unknown_timeout", nil, at, done)
        }
        try container.encode(state, forKey: .state)
        try encodeOrNull(reason, .reason, &container)
        try encodeOrNull(attempted, .attemptedAt, &container)
        try encodeOrNull(completed, .completedAt, &container)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let state = try container.decode(String.self, forKey: .state)
        let reason = try container.decodeIfPresent(String.self, forKey: .reason)
        let attempted = try container.decodeIfPresent(Date.self, forKey: .attemptedAt)
        let completed = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        func need<T>(_ value: T?) throws -> T {
            guard let value else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                        debugDescription: "notification state '\(state)' is incomplete"))
            }
            return value
        }
        switch state {
        case "pending":
            guard let why = PendingReason(text: try need(reason)) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown pending reason"))
            }
            self = .pending(why)
        case "in_flight": self = .inFlight(attemptedAt: try need(attempted))
        case "accepted": self = .accepted(attemptedAt: try need(attempted), completedAt: try need(completed))
        case "failed": self = .failed(attemptedAt: try need(attempted), completedAt: try need(completed), reason: try need(reason))
        case "unknown_after_restart": self = .unknownAfterRestart(attemptedAt: try need(attempted))
        case "unknown_timeout": self = .unknownTimeout(attemptedAt: try need(attempted), completedAt: try need(completed))
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown notification state"))
        }
    }
}

func encodeOrNull<K: CodingKey, V: Encodable>(_ value: V?, _ key: K,
                                               _ container: inout KeyedEncodingContainer<K>) throws {
    if let value { try container.encode(value, forKey: key) } else { try container.encodeNil(forKey: key) }
}

/// Human-readable alert text. States measured accounting only.
public func notificationRequest(for incident: Incident) -> NotificationRequest {
    if let runner = incident.publicRunner {
        let runners = runner.latest.map { entry in
            "\(sanitizedName(entry.directoryName)) serves \(sanitizedName(entry.fullName))"
        }.joined(separator: "; ")
        var body = runners.isEmpty ? "A registered runner serves a public repository. " : runners + ". "
            + "A public repository lets a fork pull request run its own workflow on this Mac. "
            + "Detected \(timestampText(incident.openedAt)); sampled \(timestampText(runner.sampledAt))."
        if !runner.unknownVisibility.isEmpty {
            body += " \(runner.unknownVisibility.count) runner(s) could not be checked."
        }
        return NotificationRequest(identifier: incident.notificationID, title: "Caretaker: public runner", body: body)
    }
    if let disk = incident.disk {
        let stats = disk.latest
        let percent = stats.usedPercent.formatted(.number.precision(.fractionLength(1)))
        return NotificationRequest(identifier: incident.notificationID, title: "Caretaker: disk space low",
                                   body: "\(sanitizedName(stats.volume)) is \(percent)% used, "
                                    + "with \(stats.availableBytes) bytes available. "
                                    + "Alert threshold: \(disk.thresholdPercent)% used. "
                                    + "Detected \(timestampText(incident.openedAt)); sampled \(timestampText(disk.sampledAt)).")
    }
    guard let writes = incident.writes else { preconditionFailure("incident has no evidence") }
    let evidence = writes.openingEvidence.map { item in
        "\(item.metric.label) averaged \(bytesText(item.averageBytesPerSecond))/s over "
            + "\(durationText(item.measuredSeconds)) (\(bytesText(Double(item.accountedBytes))))"
    }.joined(separator: "; ")
    // A queued alert can be sent long after detection, so it names when the episode was detected and,
    // for a closed episode, that it is historical. It never claims ongoing writes or a process exit.
    var body = "Detected \(timestampText(incident.openedAt)). "
        + "\(writes.process.name) (PID \(writes.process.identity.pid)): \(evidence). "
        + "This is write accounting, not file growth."
    let closed = incident.closedAt.map { " at \(timestampText($0))" } ?? ""
    switch incident.status {
    case .active: break
    case .resolved: body += " Historical episode: resolved\(closed) after measured quiet."
    case .observationEnded:
        body += " Historical episode: observation ended\(closed); the process was no longer observed, "
            + "which does not show it exited."
    }
    return NotificationRequest(identifier: incident.notificationID, title: "Caretaker: sustained writes", body: body)
}

func durationText(_ seconds: Double) -> String {
    seconds >= 120 ? String(format: "%.1f min", seconds / 60) : String(format: "%.0f s", seconds)
}

// MARK: - Explicit setup results (notification-setup.json)

/// Result of the explicit `notifications authorize` command.
public struct AuthorizationResult: Sendable, Equatable, Codable {
    public enum Outcome: String, Sendable, Equatable, Codable {
        case granted
        case notGranted = "not_granted"
        case error
        case timedOut = "timed_out"
        case unavailable
    }
    public let requestedAt: Date
    public let completedAt: Date
    public let outcome: Outcome
    @ExplicitNull public var reason: String?
    /// Readiness checked after the request.
    public let readiness: ReadinessState
    @ExplicitNull public var settingsAfter: NativeNotificationSettings?

    public init(requestedAt: Date, completedAt: Date, outcome: Outcome, reason: String?, readiness: ReadinessState,
                settingsAfter: NativeNotificationSettings?) {
        self.requestedAt = requestedAt
        self.completedAt = completedAt
        self.outcome = outcome
        self.reason = reason
        self.readiness = readiness
        self.settingsAfter = settingsAfter
    }
}

/// Result of the explicit `notifications test` command. Only this run's own identifier is looked up.
public struct SelfTestResult: Sendable, Equatable, Codable {
    public enum Outcome: String, Sendable, Equatable, Codable {
        case accepted
        case failed
        case timedOut = "timed_out"
        case notReady = "not_ready"
    }
    public let testIdentifier: String
    public let requestedAt: Date
    public let completedAt: Date
    public let outcome: Outcome
    @ExplicitNull public var reason: String?
    public let readiness: ReadinessState
    /// Whether this test's own identifier was listed as delivered. Nil when the lookup did not answer.
    /// Delivered or retained is not proof the banner was seen.
    @ExplicitNull public var ownIdentifierDelivered: Bool?

    public init(testIdentifier: String, requestedAt: Date, completedAt: Date, outcome: Outcome, reason: String?,
                readiness: ReadinessState, ownIdentifierDelivered: Bool?) {
        self.testIdentifier = testIdentifier
        self.requestedAt = requestedAt
        self.completedAt = completedAt
        self.outcome = outcome
        self.reason = reason
        self.readiness = readiness
        self.ownIdentifierDelivered = ownIdentifierDelivered
    }
}

public struct NotificationSetup: Sendable, Equatable, Codable {
    public static let currentSchemaVersion = 1
    public var schemaVersion = NotificationSetup.currentSchemaVersion
    @ExplicitNull public var authorization: AuthorizationResult?
    @ExplicitNull public var selfTest: SelfTestResult?

    public init() {}
}

extension StateDirectory {
    public func readSetup() throws(StoreError) -> NotificationSetup? {
        guard let bytes = try read(Self.setupFile, limit: MonitorLimits.maxSetupBytes) else { return nil }
        return try decodeVersioned(NotificationSetup.self, bytes, name: Self.setupFile,
                                   version: NotificationSetup.currentSchemaVersion)
    }

    /// Read-modify-write of the setup result; a malformed or future file is left unchanged.
    public func updateSetup(_ change: (inout NotificationSetup) -> Void) throws(StoreError) {
        var setup = try readSetup() ?? NotificationSetup()
        change(&setup)
        try writeAtomically(Self.setupFile, encodeDocument(setup), limit: MonitorLimits.maxSetupBytes,
                            durability: .full)
    }
}
