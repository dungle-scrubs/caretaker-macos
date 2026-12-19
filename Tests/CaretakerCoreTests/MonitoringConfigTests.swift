import Darwin
import Foundation
import Testing
@testable import CaretakerCore

// Seam (machine-made): parsePolicy / loadPolicy / runtimePaths. Expected values come from the spec.

private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

@Test func missingKeysTakeSpecDefaults() throws {
    let policy = try parsePolicy(bytes("{}"))
    #expect(policy.sampleIntervalSeconds == 10)
    #expect(policy.sustainedWindowSeconds == 600)
    #expect(policy.writeThresholdBytesPerSecond == 250_000)
}

@Test func explicitShortPolicyParses() throws {
    let policy = try parsePolicy(bytes(#"{"sample_interval_seconds": 0.5, "sustained_window_seconds": 3, "write_threshold_bytes_per_second": 100000}"#))
    #expect(policy == (try WritePolicy(sampleIntervalSeconds: 0.5, sustainedWindowSeconds: 3,
                                      writeThresholdBytesPerSecond: 100_000)))
}

@Test func invalidConfigIsAnErrorNotIgnored() {
    let cases: [(String, ConfigError)] = [
        ("not json", .malformed),
        ("[1]", .notAnObject),
        (#"{"sample_interval_seconds": 10, "secret": "x"}"#, .unknownKey("secret")),
        (#"{"sample_interval_seconds": true}"#, .notANumber(key: "sample_interval_seconds")),
        (#"{"sample_interval_seconds": "10"}"#, .notANumber(key: "sample_interval_seconds")),
        (#"{"sample_interval_seconds": 0.05}"#,
         .outOfRange(key: "sample_interval_seconds", rule: "finite, 0.1 to 3600")),
        // 1 s interval with the default 600 s window needs 600 intervals, over the 120 cap.
        (#"{"sample_interval_seconds": 1}"#,
         .outOfRange(key: "sustained_window_seconds", rule: "at most 120 * sample_interval_seconds")),
        (#"{"sustained_window_seconds": 15}"#,
         .outOfRange(key: "sustained_window_seconds",
                     rule: "finite, at least 2 * sample_interval_seconds and at most 3600")),
        (#"{"sample_interval_seconds": 60, "sustained_window_seconds": 3601}"#,
         .outOfRange(key: "sustained_window_seconds",
                     rule: "finite, at least 2 * sample_interval_seconds and at most 3600")),
        (#"{"write_threshold_bytes_per_second": 0}"#,
         .outOfRange(key: "write_threshold_bytes_per_second", rule: "finite, above 0, at most 1e12")),
        (#"{"write_threshold_bytes_per_second": 1e13}"#,
         .outOfRange(key: "write_threshold_bytes_per_second", rule: "finite, above 0, at most 1e12")),
    ]
    for (text, expected) in cases {
        #expect(throws: expected, "\(text)") { try parsePolicy(bytes(text)) }
    }
}

@Test func configFileMissingOversizeOrNotRegular() throws {
    let directory = try temporaryDirectory()
    #expect(try loadPolicy(at: directory + "/absent/config.json") == .defaults)

    let large = directory + "/large.json"
    let padding = String(repeating: " ", count: MonitorLimits.maxConfigBytes)
    try Data(("{}" + padding).utf8).write(to: URL(fileURLWithPath: large))
    #expect(throws: ConfigError.tooLarge(limitBytes: 65_536)) { try loadPolicy(at: large) }

    #expect(throws: ConfigError.notRegularFile) { try loadPolicy(at: directory) }

    let real = directory + "/real.json"
    try Data(#"{"write_threshold_bytes_per_second": 5}"#.utf8).write(to: URL(fileURLWithPath: real))
    let link = directory + "/link.json"
    #expect(symlink(real, link) == 0)
    #expect(try loadPolicy(at: link).writeThresholdBytesPerSecond == 5)
}

@Test func xdgPathsUseAbsoluteVariablesOnly() {
    #expect(runtimePaths(environment: ["XDG_CONFIG_HOME": "/x/config", "XDG_STATE_HOME": "/x/state"], home: "/h")
        == RuntimePaths(configFile: "/x/config/caretaker-macos/config.json", stateDirectory: "/x/state/caretaker-macos"))
    #expect(runtimePaths(environment: ["XDG_CONFIG_HOME": "rel", "XDG_STATE_HOME": ""], home: "/h")
        == RuntimePaths(configFile: "/h/.config/caretaker-macos/config.json", stateDirectory: "/h/.local/state/caretaker-macos"))
}

/// A fresh private directory under the system temporary directory.
func temporaryDirectory() throws -> String {
    var template = Array((NSTemporaryDirectory() + "caretaker-test-XXXXXX").utf8CString)
    guard let path = mkdtemp(&template) else { throw POSIXError(.EIO) }
    return String(cString: path)
}
