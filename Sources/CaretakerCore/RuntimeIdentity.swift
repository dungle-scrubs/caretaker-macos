import Foundation

/// The complete runtime identity of a build: release version, full source revision and source-dirty
/// state together. A partially known identity is never constructed; callers that lack any of the
/// three facts get nil, so no build can claim a release version it cannot account for.
public struct RuntimeIdentity: Sendable, Equatable, Codable {
    public let version: String
    public let revision: String
    public let sourceDirty: Bool

    public init(version: String, revision: String, sourceDirty: Bool) {
        self.version = version
        self.revision = revision
        self.sourceDirty = sourceDirty
    }

    public var summaryText: String {
        "version \(version), revision \(revision), "
            + (sourceDirty ? "dirty development source" : "clean release build")
    }
}

extension RuntimeIdentity {
    /// Info.plist keys `scripts/build-app.sh` embeds beside the standard bundle version.
    public static let revisionInfoKey = "CaretakerGitRevision"
    public static let sourceDirtyInfoKey = "CaretakerSourceDirty"

    /// A stable release version: three ASCII-numeric components, X.Y.Z (Apple's CFBundleVersion
    /// rule, 1-3 period-separated integers; Caretaker always ships three). The pattern consumes
    /// the full string (`\z`, not `$`): a trailing line terminator or trailing garbage makes a
    /// malformed version, never a release identity.
    public static func isStableVersion(_ version: String) -> Bool {
        version.range(of: "^[0-9]+\\.[0-9]+\\.[0-9]+\\z", options: .regularExpression) != nil
    }

    /// A full Git revision: exactly 40 lowercase hex characters, consuming the full string.
    public static func isGitRevision(_ revision: String) -> Bool {
        revision.range(of: "^[0-9a-f]{40}\\z", options: .regularExpression) != nil
    }

    /// The complete identity of a bundled build, or nil when the bundle is not the product app or
    /// any of the three facts is missing or malformed. Legacy builds predate the revision keys and
    /// resolve to nil. A malformed version or a revision that is not a full Git SHA is never a
    /// clean release identity.
    public static func resolve(from bundle: Bundle?) -> RuntimeIdentity? {
        guard let bundle, bundle.bundleURL.pathExtension == "app",
              bundle.bundleIdentifier == productBundleIdentifier else { return nil }
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              isStableVersion(version),
              let revision = bundle.object(forInfoDictionaryKey: revisionInfoKey) as? String,
              isGitRevision(revision),
              let sourceDirty = bundle.object(forInfoDictionaryKey: sourceDirtyInfoKey) as? Bool else { return nil }
        return RuntimeIdentity(version: version, revision: revision, sourceDirty: sourceDirty)
    }
}

/// How much a build can account for itself.
public enum RuntimeBuildKind: String, Sendable, Equatable, Codable {
    /// A clean versioned release build: version, revision and clean source are all recorded.
    case release
    /// A development build: bare binary, foreign bundle identity, or source that was dirty.
    case development
    /// A build predating recorded source identity: it may carry a version, but its revision is unknown.
    case legacy
}

/// What `caretaker version` reports: the kind plus every fact that is actually known.
/// Unknown facts are explicit nulls, never invented values.
public struct RuntimeReport: Sendable, Equatable, Encodable {
    public let kind: RuntimeBuildKind
    @ExplicitNull public var version: String?
    @ExplicitNull public var revision: String?
    @ExplicitNull public var sourceDirty: Bool?

    public init(kind: RuntimeBuildKind, version: String?, revision: String?, sourceDirty: Bool?) {
        self.kind = kind
        self.version = version
        self.revision = revision
        self.sourceDirty = sourceDirty
    }
}

/// Classifies a bundle's runtime identity: release, development, or legacy.
public func runtimeReport(for bundle: Bundle?) -> RuntimeReport {
    if let identity = RuntimeIdentity.resolve(from: bundle) {
        return RuntimeReport(kind: identity.sourceDirty ? .development : .release, version: identity.version,
                             revision: identity.revision, sourceDirty: identity.sourceDirty)
    }
    // A legacy product app may know a valid bundle version but predates recorded source identity:
    // legacy requires the revision keys to be absent entirely. A bundle that carries a malformed
    // version or a malformed revision is foreign or broken, not legacy: it reports development.
    if let bundle, bundle.bundleURL.pathExtension == "app",
       bundle.bundleIdentifier == productBundleIdentifier,
       let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
       RuntimeIdentity.isStableVersion(version),
       bundle.object(forInfoDictionaryKey: RuntimeIdentity.revisionInfoKey) == nil,
       bundle.object(forInfoDictionaryKey: RuntimeIdentity.sourceDirtyInfoKey) == nil {
        return RuntimeReport(kind: .legacy, version: version, revision: nil, sourceDirty: nil)
    }
    return RuntimeReport(kind: .development, version: nil, revision: nil, sourceDirty: nil)
}

/// One line of text for `caretaker version` / `caretaker --version`.
public func versionText(_ report: RuntimeReport) -> String {
    let line: String
    switch report.kind {
    case .release:
        line = "caretaker \(report.version ?? "?") (revision \(report.revision ?? "?"), clean release build)"
    case .development:
        var facts: [String] = []
        if let version = report.version { facts.append("version \(version)") }
        if let revision = report.revision { facts.append("revision \(revision)") }
        if report.sourceDirty == true { facts.append("dirty source") }
        line = "caretaker development build (" + (facts.isEmpty ? "unversioned, no app bundle"
                                                               : facts.joined(separator: ", ")) + ")"
    case .legacy:
        line = "caretaker \(report.version ?? "?") (legacy build; source revision unknown)"
    }
    return line + "\n"
}
