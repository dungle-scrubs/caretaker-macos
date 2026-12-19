import Foundation
import Testing
@testable import CaretakerCore

// Seam (machine-made): runtime identity resolution over fixture app bundles on disk, `version`
// argument parsing, runtime identity persistence through MonitorState, and status rendering.
// Nothing here touches UserNotifications or real user paths.

private let identity = ProcessIdentity(pid: 7, startSeconds: 1, startMicroseconds: 2, startAbsoluteTicks: 3)
private let shortPolicy = try! WritePolicy(sampleIntervalSeconds: 10, sustainedWindowSeconds: 30,
                                           writeThresholdBytesPerSecond: 1_000)
private let revision = "0123456789abcdef0123456789abcdef01234567"

// MARK: - version command parsing

@Test func versionSubcommandParses() throws {
    #expect(try parseArguments(["version"]) == .version(VersionOptions(json: false)))
    #expect(try parseArguments(["version", "--json"]) == .version(VersionOptions(json: true)))
    #expect(try parseArguments(["--version"]) == .version(VersionOptions(json: false)))
    #expect(usageText.contains("caretaker version [--json]"))
    #expect(usageText.contains("--version"))
}

@Test func versionSubcommandRejectsUnknownArguments() throws {
    #expect(throws: UsageError.self) { try parseArguments(["version", "--bogus"]) }
    #expect(throws: UsageError.self) { try parseArguments(["version", "0.1.0"]) }
    #expect(throws: UsageError.self) { try parseArguments(["version", "--state-dir", "/tmp"]) }
    // Like --help, the conventional alias ignores any other arguments.
    #expect(try parseArguments(["--version", "--json"]) == .version(VersionOptions(json: false)))
}

// MARK: - identity resolution from bundles

/// Writes a fixture bundle directory with the given Info.plist facts and returns it, or nil when
/// Bundle(path:) refuses the directory (mirroring a bare executable with no bundle).
private func fixtureBundle(_ root: String, name: String, identifier: String? = "com.dungle-scrubs.caretaker-macos",
                           version: String? = nil, revision: String? = nil,
                           sourceDirty: Bool? = nil) throws -> Bundle? {
    let path = root + "/" + name
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    var entries: [String] = []
    if let identifier {
        entries.append("<key>CFBundleIdentifier</key><string>\(identifier)</string>")
    }
    if let version {
        entries.append("<key>CFBundleShortVersionString</key><string>\(version)</string>")
    }
    if let revision {
        entries.append("<key>CaretakerGitRevision</key><string>\(revision)</string>")
    }
    if let sourceDirty {
        entries.append("<key>CaretakerSourceDirty</key><\(sourceDirty ? "true" : "false")/>")
    }
    let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \(entries.map { "    " + $0 }.joined(separator: "\n"))
        </dict>
        </plist>
        """
    try plist.write(toFile: path + "/Info.plist", atomically: true, encoding: .utf8)
    return Bundle(path: path)
}

@Test func cleanReleaseBundleResolvesCompleteIdentity() throws {
    let root = try temporaryDirectory()
    let bundle = try fixtureBundle(root, name: "Caretaker.app", version: "0.2.0", revision: revision,
                                   sourceDirty: false)
    let expected = RuntimeIdentity(version: "0.2.0", revision: revision, sourceDirty: false)
    #expect(RuntimeIdentity.resolve(from: bundle) == expected)
    let report = runtimeReport(for: bundle)
    #expect(report == RuntimeReport(kind: .release, version: "0.2.0", revision: revision, sourceDirty: false))
}

@Test func dirtySourceBundleIsDevelopmentWithCompleteFacts() throws {
    let root = try temporaryDirectory()
    let bundle = try fixtureBundle(root, name: "Caretaker.app", version: "0.1.0", revision: revision,
                                   sourceDirty: true)
    #expect(RuntimeIdentity.resolve(from: bundle)
        == RuntimeIdentity(version: "0.1.0", revision: revision, sourceDirty: true))
    let report = runtimeReport(for: bundle)
    #expect(report.kind == .development)
    #expect(report.version == "0.1.0")
    #expect(report.revision == revision)
    #expect(report.sourceDirty == true)
}

@Test func legacyBundleWithoutSourceIdentityReportsLegacy() throws {
    let root = try temporaryDirectory()
    let bundle = try fixtureBundle(root, name: "Caretaker.app", version: "0.1.0")
    #expect(RuntimeIdentity.resolve(from: bundle) == nil)
    let report = runtimeReport(for: bundle)
    #expect(report.kind == .legacy)
    #expect(report.version == "0.1.0")
    #expect(report.revision == nil)
    #expect(report.sourceDirty == nil)
}

@Test func malformedVersionIsNeverAReleaseIdentity() throws {
    let root = try temporaryDirectory()
    for malformed in ["0.1", "0.1.0.0", "1.2.x", "banana", "", "٠.١.٢", "0.1.0."] {
        let bundle = try fixtureBundle(root, name: "Malformed-\(malformed).app", version: malformed,
                                       revision: revision, sourceDirty: false)
        #expect(RuntimeIdentity.resolve(from: bundle) == nil,
                "malformed version \(malformed.debugDescription) must not resolve")
        #expect(runtimeReport(for: bundle).kind == .development,
                "malformed version \(malformed.debugDescription) is not legacy either")
    }
}

@Test func trailingNewlineVersionIsNeverAReleaseIdentity() throws {
    let root = try temporaryDirectory()
    // A plist value may literally end in a line terminator; the pattern must consume the full
    // string (\z, not $) so such a version is malformed, never a release identity.
    for malformed in ["0.1.0\n", "0.1.0\r\n", "0.1.0\n0.2.0"] {
        let bundle = try fixtureBundle(root, name: "Trailing-Terminator-\(malformed.count).app",
                                       version: malformed, revision: revision, sourceDirty: false)
        #expect(RuntimeIdentity.resolve(from: bundle) == nil,
                "version \(malformed.debugDescription) must not resolve")
        #expect(runtimeReport(for: bundle).kind == .development)
    }
}

@Test func malformedRevisionIsNeverAReleaseIdentity() throws {
    let root = try temporaryDirectory()
    let uppercased = String(repeating: "A", count: 40)
    let nonHex = String(repeating: "z", count: 40)
    let short = String(repeating: "1", count: 39)
    for malformed in [uppercased, nonHex, short, ""] {
        let bundle = try fixtureBundle(root, name: "BadRevision-\(malformed.count)-\(malformed.first.map(String.init) ?? "empty").app",
                                       version: "0.2.0", revision: malformed, sourceDirty: false)
        #expect(RuntimeIdentity.resolve(from: bundle) == nil,
                "malformed revision \(malformed.debugDescription) must not resolve")
        #expect(runtimeReport(for: bundle).kind == .development,
                "a bundle carrying a malformed revision is not legacy")
    }
}

@Test func partialIdentityWithoutDirtyKeyIsDevelopmentNotLegacy() throws {
    let root = try temporaryDirectory()
    let bundle = try fixtureBundle(root, name: "Caretaker.app", version: "0.2.0", revision: revision)
    #expect(RuntimeIdentity.resolve(from: bundle) == nil)
    #expect(runtimeReport(for: bundle).kind == .development)
}

@Test func stableVersionAndRevisionPatterns() {
    #expect(RuntimeIdentity.isStableVersion("0.1.0"))
    #expect(RuntimeIdentity.isStableVersion("10.20.30"))
    #expect(!RuntimeIdentity.isStableVersion("0.1"))
    #expect(!RuntimeIdentity.isStableVersion("0.1.0-rc1"))
    #expect(!RuntimeIdentity.isStableVersion("v0.1.0"))
    #expect(!RuntimeIdentity.isStableVersion("0.1.0."))
    #expect(!RuntimeIdentity.isStableVersion(".0.1.0"))
    #expect(!RuntimeIdentity.isStableVersion("0..1.0"))
    #expect(!RuntimeIdentity.isStableVersion("0.1.0 0.2.0"))
    #expect(!RuntimeIdentity.isStableVersion("0.1.0\n"))
    #expect(!RuntimeIdentity.isStableVersion("0.1.0\r\n"))
    #expect(RuntimeIdentity.isGitRevision("0123456789abcdef0123456789abcdef01234567"))
    #expect(!RuntimeIdentity.isGitRevision("0123456789ABCDEF0123456789ABCDEF01234567"))
    #expect(!RuntimeIdentity.isGitRevision(String(repeating: "0", count: 41)))
    #expect(!RuntimeIdentity.isGitRevision("0123456789abcdef0123456789abcdef01234567\n"))
}

@Test func wrongBundleIdentifierIsDevelopment() throws {
    let root = try temporaryDirectory()
    let bundle = try fixtureBundle(root, name: "Caretaker.app", identifier: "com.example.other",
                                   version: "0.2.0", revision: revision, sourceDirty: false)
    #expect(RuntimeIdentity.resolve(from: bundle) == nil)
    #expect(runtimeReport(for: bundle).kind == .development)
}

@Test func nonAppBundleAndMissingBundleAreDevelopment() throws {
    let root = try temporaryDirectory()
    let directory = try fixtureBundle(root, name: "caretaker-dev", version: "0.1.0", revision: revision,
                                      sourceDirty: false)
    #expect(RuntimeIdentity.resolve(from: directory) == nil)
    #expect(runtimeReport(for: directory).kind == .development)
    #expect(RuntimeIdentity.resolve(from: nil) == nil)
    #expect(runtimeReport(for: nil) == RuntimeReport(kind: .development, version: nil, revision: nil,
                                                     sourceDirty: nil))
}

// MARK: - persistence through state

@Test func monitorStateRoundTripsRuntimeIdentity() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/state")
    let runtime = RuntimeIdentity(version: "0.2.0", revision: revision, sourceDirty: false)
    let instance = MonitorInstance(instanceId: UUID(), pid: 7, processIdentity: identity,
                                   startedAt: Date(timeIntervalSince1970: 0), runtime: runtime)
    let state = MonitorState(monitor: instance, policy: shortPolicy, at: Date(timeIntervalSince1970: 0))
    try directory.writeState(state, durability: .normal)

    let bytes = try FileManager.default.contents(atPath: root + "/state/state.json").map(Array.init)!
    #expect(String(decoding: bytes, as: UTF8.self).contains("\"source_dirty\""))
    #expect(try directory.readState()?.monitor.runtime == runtime)
}

@Test func legacyStateWithoutRuntimeKeyDecodesAsUnknown() throws {
    let root = try temporaryDirectory()
    let directory = try StateDirectory.prepare(root + "/state")
    // A legacy schema1 document predates the runtime key entirely: encode without one, strip the
    // explicit null a current writer would leave, and decode like an old-binary file.
    let instance = MonitorInstance(instanceId: UUID(), pid: 7, processIdentity: identity,
                                   startedAt: Date(timeIntervalSince1970: 0), runtime: nil)
    let state = MonitorState(monitor: instance, policy: shortPolicy, at: Date(timeIntervalSince1970: 0))
    try directory.writeState(state, durability: .normal)
    let bytes = try FileManager.default.contents(atPath: root + "/state/state.json").map(Array.init)!
    let text = String(decoding: bytes, as: UTF8.self)
    #expect(text.contains("\"runtime\":null"))
    let legacy = text.replacingOccurrences(of: "\"runtime\":null,", with: "")
    try Array(legacy.utf8).withUnsafeBufferPointer { buffer in
        let data = Data(buffer: buffer)
        try FileManager.default.createFile(atPath: root + "/state/legacy.json", contents: data)
    }
    let decoded = try decodeVersioned(MonitorState.self, Array(legacy.utf8), name: "legacy.json",
                                      version: MonitorState.currentSchemaVersion)
    #expect(decoded.monitor.runtime == nil)
    #expect(decoded.monitor.pid == 7)
}

// MARK: - rendering

private func report(_ runtime: RuntimeIdentity?) -> StatusReport {
    let instance = MonitorInstance(instanceId: UUID(), pid: 7, processIdentity: identity,
                                   startedAt: Date(timeIntervalSince1970: 0), runtime: runtime)
    let state = MonitorState(monitor: instance, policy: shortPolicy, at: Date(timeIntervalSince1970: 60))
    return assessStatus(.present(state, lockHeld: true, processMatches: true), now: Date(timeIntervalSince1970: 61))
}

@Test func statusTextReportsRuntimeIdentity() {
    let text = statusText(report(RuntimeIdentity(version: "0.2.0", revision: revision, sourceDirty: false)))
    #expect(text.contains("runtime: version 0.2.0, revision \(revision), clean release build"))
    let dirty = statusText(report(RuntimeIdentity(version: "0.1.0", revision: revision, sourceDirty: true)))
    #expect(dirty.contains("runtime: version 0.1.0, revision \(revision), dirty development source"))
}

@Test func statusTextReportsUnknownRuntimeForLegacyState() {
    #expect(statusText(report(nil)).contains("runtime: unknown"))
}

@Test func versionTextCoversAllBuildKinds() {
    #expect(versionText(RuntimeReport(kind: .release, version: "0.2.0", revision: revision, sourceDirty: false))
        == "caretaker 0.2.0 (revision \(revision), clean release build)\n")
    #expect(versionText(RuntimeReport(kind: .development, version: "0.1.0", revision: revision, sourceDirty: true))
        == "caretaker development build (version 0.1.0, revision \(revision), dirty source)\n")
    #expect(versionText(RuntimeReport(kind: .development, version: nil, revision: nil, sourceDirty: nil))
        == "caretaker development build (unversioned, no app bundle)\n")
    #expect(versionText(RuntimeReport(kind: .legacy, version: "0.1.0", revision: nil, sourceDirty: nil))
        == "caretaker 0.1.0 (legacy build; source revision unknown)\n")
}
