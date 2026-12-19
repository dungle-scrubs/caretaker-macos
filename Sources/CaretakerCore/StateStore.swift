import Darwin
import Foundation

public enum StoreError: Error, Sendable, Equatable, CustomStringConvertible {
    case createDirectory(errno: Int32)
    case notADirectory
    case symlinkRefused(name: String)
    case foreignOwner
    case insecureMode(mode: UInt16)
    case notRegularFile(name: String)
    case tooLarge(name: String, limitBytes: Int)
    case io(operation: String, name: String, errno: Int32)
    case malformed(name: String)
    case futureSchema(name: String, version: Int)
    case encoding(String)
    case lockHeld
    /// A file that must be private to this directory has other hard links; it is left untouched.
    case unexpectedLinks(name: String, count: Int)
    case foreignFileOwner(name: String)

    public var description: String {
        switch self {
        case .createDirectory(let code): return "cannot create state directory: \(errnoDescription(code))"
        case .notADirectory: return "state path is not a directory"
        case .symlinkRefused(let name): return "refusing symlink at \(name)"
        case .foreignOwner: return "state directory is owned by another user"
        case .insecureMode(let mode):
            return "state directory mode \(String(mode, radix: 8)) allows group or other access; expected 700"
        case .notRegularFile(let name): return "\(name) is not a regular file"
        case .tooLarge(let name, let limit): return "\(name) exceeds \(limit) bytes"
        case .io(let operation, let name, let code): return "\(operation) \(name) failed: \(errnoDescription(code))"
        case .malformed(let name): return "\(name) is malformed; left unchanged"
        case .futureSchema(let name, let version):
            return "\(name) has unsupported schema version \(version); left unchanged"
        case .encoding(let detail): return "state encoding failed: \(detail)"
        case .lockHeld: return "another monitor holds monitor.lock"
        case .unexpectedLinks(let name, let count):
            return "refusing \(name): it has \(count) hard links; left unchanged"
        case .foreignFileOwner(let name): return "refusing \(name): owned by another user; left unchanged"
        }
    }
}

public enum Durability: Sendable {
    /// fsync: survives a process crash.
    case normal
    /// F_FULLFSYNC: also asks the drive to flush, for episode and notification transitions.
    case full
}

/// The private runtime directory: mode 0700, owned by this user, never a symlink.
public struct StateDirectory: Sendable {
    public let path: String

    public static let stateFile = "state.json"
    public static let lockFile = "monitor.lock"
    public static let setupFile = "notification-setup.json"

    /// Creates missing directories with mode 0700, then verifies the final directory.
    public static func prepare(_ path: String) throws(StoreError) -> StateDirectory {
        var prefix = path.hasPrefix("/") ? "" : "."
        for component in path.split(separator: "/") {
            prefix += "/" + component
            if mkdir(prefix, 0o700) != 0 && errno != EEXIST { throw .createDirectory(errno: errno) }
        }
        try verify(path)
        return StateDirectory(path: path)
    }

    /// Opens an existing directory for inspection. Never creates anything; nil when absent.
    public static func inspect(_ path: String) throws(StoreError) -> StateDirectory? {
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw .io(operation: "lstat", name: "state directory", errno: errno)
        }
        try verify(path)
        return StateDirectory(path: path)
    }

    private static func verify(_ path: String) throws(StoreError) {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw .io(operation: "lstat", name: "state directory", errno: errno) }
        if (info.st_mode & S_IFMT) == S_IFLNK { throw .symlinkRefused(name: "state directory") }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw .notADirectory }
        guard info.st_uid == geteuid() else { throw .foreignOwner }
        guard info.st_mode & 0o077 == 0 else { throw .insecureMode(mode: UInt16(info.st_mode & 0o7777)) }
    }

    private func file(_ name: String) -> String { path + "/" + name }

    /// Reads a whole regular file, refusing symlinks and oversize files. Nil when absent.
    public func read(_ name: String, limit: Int) throws(StoreError) -> [UInt8]? {
        let fd = open(file(name), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw .symlinkRefused(name: name) }
            throw .io(operation: "open", name: name, errno: errno)
        }
        defer { close(fd) }
        switch readRegularFile(fd, limit: limit) {
        case .success(let bytes): return bytes
        case .failure(.notRegularFile): throw .notRegularFile(name: name)
        case .failure(.tooLarge): throw .tooLarge(name: name, limitBytes: limit)
        case .failure(.io(let code)): throw .io(operation: "read", name: name, errno: code)
        }
    }

    /// Writes the fixed temporary `.<name>.tmp`, syncs it, renames it over `name`, then syncs the directory.
    ///
    /// The temporary is opened without truncation and without following links or blocking, then checked
    /// through its open descriptor: it must be a regular file owned by this user with exactly one link.
    /// Only then is it made private, truncated and written. A regular private single-link orphan left by
    /// a crash is reused. Anything else is refused with a typed error and left in place.
    ///
    /// Guarantee: any failure before the rename leaves `name` unchanged, and leaves a refused temporary
    /// object unchanged. After a successful rename `name` holds the new bytes; if the directory sync then
    /// fails, the error is reported but the replacement is not undone and its durability is unknown.
    public func writeAtomically(_ name: String, _ bytes: [UInt8], limit: Int,
                                durability: Durability) throws(StoreError) {
        guard bytes.count <= limit else { throw .tooLarge(name: name, limitBytes: limit) }
        var target = stat()
        if lstat(file(name), &target) == 0 {
            if (target.st_mode & S_IFMT) == S_IFLNK { throw .symlinkRefused(name: name) }
            guard (target.st_mode & S_IFMT) == S_IFREG else { throw .notRegularFile(name: name) }
        }
        let temporary = "." + name + ".tmp"
        let fd = open(file(temporary), O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        if fd < 0 {
            let code = errno
            if code == ELOOP { throw .symlinkRefused(name: temporary) }
            var existing = stat()
            if lstat(file(temporary), &existing) == 0, (existing.st_mode & S_IFMT) != S_IFREG {
                throw .notRegularFile(name: temporary) // e.g. a FIFO without a reader, a directory, a socket
            }
            throw .io(operation: "create", name: temporary, errno: code)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw .io(operation: "fstat", name: temporary, errno: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw .notRegularFile(name: temporary) }
        guard info.st_uid == geteuid() else { throw .foreignFileOwner(name: temporary) }
        guard info.st_nlink == 1 else { throw .unexpectedLinks(name: temporary, count: Int(info.st_nlink)) }

        // From here the temporary is ours to reuse, so a failure removes it.
        var committed = false
        defer { if !committed { unlink(file(temporary)) } }
        guard fchmod(fd, 0o600) == 0 else { throw .io(operation: "chmod", name: temporary, errno: errno) }
        guard ftruncate(fd, 0) == 0 else { throw .io(operation: "truncate", name: temporary, errno: errno) }
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR { continue }
                throw .io(operation: "write", name: temporary, errno: errno)
            }
            offset += written
        }
        try sync(fd, durability, temporary)
        guard rename(file(temporary), file(name)) == 0 else { throw .io(operation: "rename", name: name, errno: errno) }
        committed = true
        let directory = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw .io(operation: "open", name: "state directory", errno: errno) }
        defer { close(directory) }
        try sync(directory, durability, "state directory")
    }

    private func sync(_ fd: Int32, _ durability: Durability, _ name: String) throws(StoreError) {
        if durability == .full, fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard fsync(fd) == 0 else { throw .io(operation: "fsync", name: name, errno: errno) }
    }
}

/// Single-writer advisory lock held for the monitor lifetime.
public final class MonitorLock: @unchecked Sendable {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }

    /// Takes the exclusive lock, retrying briefly so a concurrent `status` probe cannot cause contention.
    public static func acquire(in directory: StateDirectory, waitSeconds: Double = 2) throws(StoreError) -> MonitorLock {
        let path = directory.path + "/" + StateDirectory.lockFile
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd < 0 {
            if errno == ELOOP { throw .symlinkRefused(name: StateDirectory.lockFile) }
            throw .io(operation: "open", name: StateDirectory.lockFile, errno: errno)
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw .notRegularFile(name: StateDirectory.lockFile)
        }
        let deadline = Date().addingTimeInterval(waitSeconds)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else {
                close(fd)
                throw .io(operation: "flock", name: StateDirectory.lockFile, errno: code)
            }
            guard Date() < deadline else {
                close(fd)
                throw .lockHeld
            }
            usleep(50_000)
        }
        return MonitorLock(fd: fd)
    }

    /// Whether some process holds the monitor lock. Never creates the lock file.
    public static func isHeld(in directory: StateDirectory) throws(StoreError) -> Bool {
        // Nonblocking so an unexpected FIFO cannot hang inspection; the object is left in place.
        let fd = open(directory.path + "/" + StateDirectory.lockFile, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return false }
            if errno == ELOOP { throw .symlinkRefused(name: StateDirectory.lockFile) }
            throw .io(operation: "open", name: StateDirectory.lockFile, errno: errno)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw .io(operation: "fstat", name: StateDirectory.lockFile, errno: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw .notRegularFile(name: StateDirectory.lockFile) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        if errno == EWOULDBLOCK { return true }
        throw .io(operation: "flock", name: StateDirectory.lockFile, errno: errno)
    }
}

// MARK: - Schema v1

public enum MonitorStage: String, Sendable, Equatable, Codable {
    case startup
    case collect
    case detect
    case persist
    case notificationReadiness = "notification_readiness"
    case notificationSubmit = "notification_submit"
    case wait
    case shutdown
}

public struct StageMark: Sendable, Equatable, Codable {
    public let name: MonitorStage
    public let at: Date
}

public struct StageRecord: Sendable, Equatable, Codable {
    @ExplicitNull public var lastStarted: StageMark?
    @ExplicitNull public var lastCompleted: StageMark?
}

public struct MonitorInstance: Sendable, Equatable, Codable {
    public let instanceId: UUID
    public let pid: Int32
    public let processIdentity: ProcessIdentity
    public let startedAt: Date
    /// The runtime identity of the monitor executable that recorded this state, resolved from its
    /// own app bundle at startup. Legacy state predates it and decodes as nil; a monitor running
    /// from a bare development binary records nil rather than an invented identity.
    @ExplicitNull public var runtime: RuntimeIdentity?

    public init(instanceId: UUID, pid: Int32, processIdentity: ProcessIdentity, startedAt: Date,
                runtime: RuntimeIdentity? = nil) {
        self.instanceId = instanceId
        self.pid = pid
        self.processIdentity = processIdentity
        self.startedAt = startedAt
        self.runtime = runtime
    }
}

/// Collector coverage from the latest sample.
public struct CollectionSummary: Sendable, Equatable, Codable {
    public let enumerated: UInt32
    public let sampled: UInt32
    public let skippedOtherUser: UInt32
    public let inaccessible: UInt32
    public let vanished: UInt32
    public let identityRace: UInt32
    public let otherErrors: UInt32
    public let inventoryComplete: Bool
    public let pidCapacity: UInt32
    public var nativeCollectionScope = nativeCollectionScopeDescription
    @ExplicitNull public var nativeCollectionWallMilliseconds: Double?

    init(_ snapshot: Snapshot) {
        let coverage = snapshot.coverage
        enumerated = coverage.enumerated
        sampled = coverage.sampled
        skippedOtherUser = coverage.skippedOtherUser
        inaccessible = coverage.inaccessible
        vanished = coverage.vanished
        identityRace = coverage.identityRace
        otherErrors = coverage.otherErrors
        inventoryComplete = coverage.inventoryComplete
        pidCapacity = coverage.pidCapacity
        nativeCollectionWallMilliseconds = collectionWallMilliseconds(snapshot)
    }
}

public struct TypedError: Sendable, Equatable, Codable {
    public let kind: String
    public let message: String
    public let stage: MonitorStage
    public let at: Date

    public init(kind: String, message: String, stage: MonitorStage, at: Date) {
        self.kind = kind
        self.message = message
        self.stage = stage
        self.at = at
    }
}

public struct MonitorState: Sendable, Equatable, Codable {
    public static let currentSchemaVersion = 1

    public var schemaVersion = MonitorState.currentSchemaVersion
    public var monitor: MonitorInstance
    public var sampleSequence = 0
    public var stage = StageRecord()
    public var lastHeartbeatAt: Date
    @ExplicitNull public var lastCompletedSampleAt: Date?
    @ExplicitNull public var stoppedAt: Date?
    public var policy: WritePolicy
    @ExplicitNull public var collection: CollectionSummary?
    public var detector = DetectorCoverage()
    public var degradedReasons: [String] = []
    public var notificationReadiness = NotificationReadiness.unchecked
    @ExplicitNull public var lastNotificationAttemptAt: Date?
    @ExplicitNull public var lastError: TypedError?
    public var incidents: [Incident] = []
    /// The latest public-runner probe, kept so an unknown visibility is reported rather than dropped.
    @ExplicitNull public var publicRunnerProbe: PublicRunnerProbeOutcome?

    public init(monitor: MonitorInstance, policy: WritePolicy, at now: Date) {
        self.monitor = monitor
        self.policy = policy
        lastHeartbeatAt = now
    }
}

private struct SchemaHeader: Decodable {
    let schemaVersion: Int
}

func stateEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .custom { date, encoder in
        var container = encoder.singleValueContainer()
        try container.encode(timestampText(date))
    }
    encoder.nonConformingFloatEncodingStrategy = .throw
    return encoder
}

func stateDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    decoder.dateDecodingStrategy = .custom { decoder in
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid timestamp")
        }
        return date
    }
    return decoder
}

/// Decodes a versioned document, rejecting unknown future versions before reading anything else.
func decodeVersioned<T: Decodable>(_ type: T.Type, _ bytes: [UInt8], name: String,
                                   version: Int) throws(StoreError) -> T {
    let decoder = stateDecoder()
    guard let header = try? decoder.decode(SchemaHeader.self, from: Data(bytes)) else { throw .malformed(name: name) }
    guard header.schemaVersion <= version else { throw .futureSchema(name: name, version: header.schemaVersion) }
    guard header.schemaVersion == version, let value = try? decoder.decode(type, from: Data(bytes)) else {
        throw .malformed(name: name)
    }
    return value
}

func encodeDocument<T: Encodable>(_ value: T) throws(StoreError) -> [UInt8] {
    do {
        return try jsonDocument(value)
    } catch {
        throw .encoding("\(error)")
    }
}

extension StateDirectory {
    public func readState() throws(StoreError) -> MonitorState? {
        guard let bytes = try read(Self.stateFile, limit: MonitorLimits.maxStateBytes) else { return nil }
        return try decodeVersioned(MonitorState.self, bytes, name: Self.stateFile,
                                   version: MonitorState.currentSchemaVersion)
    }

    public func writeState(_ state: MonitorState, durability: Durability) throws(StoreError) {
        try writeAtomically(Self.stateFile, encodeDocument(state), limit: MonitorLimits.maxStateBytes,
                            durability: durability)
    }
}
