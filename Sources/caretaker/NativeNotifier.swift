import CaretakerCore
import Foundation
import UserNotifications

/// UserNotifications behind a bundle-identity guard. Outside the product app bundle,
/// UNUserNotificationCenter.current() is never called.
struct NativeNotifier: Notifier {
    static let gate = NativeCallGate()
    static let settingsDeadlineSeconds = 5.0
    static let submitDeadlineSeconds = 10.0
    static let authorizationDeadlineSeconds = 300.0

    static func bundleProblem() -> NotificationUnavailable? {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app", let identifier = bundle.bundleIdentifier else {
            return .requiresAppBundle
        }
        return identifier == productBundleIdentifier ? nil : .wrongBundleIdentifier
    }

    func availability() async -> NotificationAvailability {
        if let problem = Self.bundleProblem() { return .unavailable(problem) }
        switch await bounded(seconds: Self.settingsDeadlineSeconds, gate: Self.gate, { await currentSettings() }) {
        case .value(let settings): return .settings(settings)
        case .timedOut: return .unavailable(.timedOut)
        case .busy: return .unavailable(.callPending)
        }
    }

    func submit(_ request: NotificationRequest) async -> SubmitOutcome {
        if let problem = Self.bundleProblem() { return .unavailable(problem) }
        let (identifier, title, body) = (request.identifier, request.title, request.body)
        let outcome = await bounded(seconds: Self.submitDeadlineSeconds, gate: Self.gate) { () -> String? in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            do {
                try await UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
                return nil
            } catch {
                return errorReason(error)
            }
        }
        switch outcome {
        case .value(nil): return .accepted
        case .value(.some(let reason)): return .failed(reason: reason)
        case .timedOut: return .timedOut
        case .busy: return .unavailable(.callPending)
        }
    }

    /// Normal (never provisional) alert authorization. Granted is nil-reason true.
    func requestAlertAuthorization() async -> Bounded<Result<Bool, AuthorizationFailure>> {
        await bounded(seconds: Self.authorizationDeadlineSeconds, gate: Self.gate) {
            do {
                return .success(try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]))
            } catch {
                return .failure(AuthorizationFailure(reason: errorReason(error)))
            }
        }
    }

    /// Whether this process's own request identifier is listed as delivered. Unrelated
    /// notifications are not returned or recorded.
    func isDelivered(_ identifier: String) async -> Bounded<Bool> {
        await bounded(seconds: Self.settingsDeadlineSeconds, gate: Self.gate) {
            await UNUserNotificationCenter.current().deliveredNotifications()
                .contains { $0.request.identifier == identifier }
        }
    }
}

struct AuthorizationFailure: Error, Sendable {
    let reason: String
}

private func currentSettings() async -> NativeNotificationSettings {
    let settings = await UNUserNotificationCenter.current().notificationSettings()
    return NativeNotificationSettings(authorizationStatus: authorization(settings.authorizationStatus),
                                      alertSetting: setting(settings.alertSetting),
                                      notificationCenterSetting: setting(settings.notificationCenterSetting))
}

/// Domain and code only: bounded, and free of payloads.
private func errorReason(_ error: Error) -> String {
    let error = error as NSError
    return "\(String(error.domain.prefix(80))) code \(error.code)"
}

private func authorization(_ status: UNAuthorizationStatus) -> AuthorizationStatus {
    switch status {
    case .notDetermined: return .notDetermined
    case .denied: return .denied
    case .authorized: return .authorized
    case .provisional: return .provisional
    case .ephemeral: return .ephemeral
    @unknown default: return .unknown
    }
}

private func setting(_ value: UNNotificationSetting) -> NotificationSettingValue {
    switch value {
    case .notSupported: return .notSupported
    case .disabled: return .disabled
    case .enabled: return .enabled
    @unknown default: return .unknown
    }
}
