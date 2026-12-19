import Darwin
import Foundation

/// The configurable sustained-write warning policy. An experimental default, not a calibrated
/// definition of waste.
public struct WritePolicy: Sendable, Equatable, Codable {
    public let sampleIntervalSeconds: Double
    public let sustainedWindowSeconds: Double
    public let writeThresholdBytesPerSecond: Double
    public let diskUsedThresholdPercent: Double
    public let diskHysteresisPercent: Double
    /// How often the public-runner probe reads the registered runners on this Mac.
    public let publicRunnerProbeIntervalSeconds: Double

    public static let defaults = WritePolicy(unchecked: 10, 600, 250_000)

    private init(unchecked interval: Double, _ window: Double, _ threshold: Double,
                 diskThreshold: Double = 85, diskHysteresis: Double = 2,
                 publicRunnerProbeInterval: Double = 3600) {
        sampleIntervalSeconds = interval
        sustainedWindowSeconds = window
        writeThresholdBytesPerSecond = threshold
        diskUsedThresholdPercent = diskThreshold
        diskHysteresisPercent = diskHysteresis
        publicRunnerProbeIntervalSeconds = publicRunnerProbeInterval
    }

    public init(sampleIntervalSeconds interval: Double, sustainedWindowSeconds window: Double,
                writeThresholdBytesPerSecond threshold: Double,
                diskUsedThresholdPercent diskThreshold: Double = 85,
                diskHysteresisPercent diskHysteresis: Double = 2,
                publicRunnerProbeIntervalSeconds probeInterval: Double = 3600) throws(ConfigError) {
        guard interval.isFinite, (0.1...3600).contains(interval) else {
            throw .outOfRange(key: "sample_interval_seconds", rule: "finite, 0.1 to 3600")
        }
        guard window.isFinite, window >= 2 * interval, window <= 3600 else {
            throw .outOfRange(key: "sustained_window_seconds",
                              rule: "finite, at least 2 * sample_interval_seconds and at most 3600")
        }
        guard window / interval <= Double(MonitorLimits.maxWindowIntervals) else {
            throw .outOfRange(key: "sustained_window_seconds",
                              rule: "at most \(MonitorLimits.maxWindowIntervals) * sample_interval_seconds")
        }
        guard threshold.isFinite, threshold > 0, threshold <= 1e12 else {
            throw .outOfRange(key: "write_threshold_bytes_per_second", rule: "finite, above 0, at most 1e12")
        }
        guard diskThreshold.isFinite, diskThreshold > 0, diskThreshold <= 100 else {
            throw .outOfRange(key: "disk_used_threshold_percent", rule: "finite, above 0, at most 100")
        }
        guard diskHysteresis.isFinite, diskHysteresis > 0, diskHysteresis < diskThreshold else {
            throw .outOfRange(key: "disk_hysteresis_percent", rule: "finite, above 0, below disk_used_threshold_percent")
        }
        guard probeInterval.isFinite, (60...86_400).contains(probeInterval) else {
            throw .outOfRange(key: "public_runner_probe_interval_seconds", rule: "finite, 60 to 86400")
        }
        self.init(unchecked: interval, window, threshold, diskThreshold: diskThreshold, diskHysteresis: diskHysteresis,
                  publicRunnerProbeInterval: probeInterval)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                sampleIntervalSeconds: container.decode(Double.self, forKey: .sampleIntervalSeconds),
                sustainedWindowSeconds: container.decode(Double.self, forKey: .sustainedWindowSeconds),
                writeThresholdBytesPerSecond: container.decode(Double.self, forKey: .writeThresholdBytesPerSecond),
                diskUsedThresholdPercent: container.decodeIfPresent(Double.self, forKey: .diskUsedThresholdPercent) ?? 85,
                diskHysteresisPercent: container.decodeIfPresent(Double.self, forKey: .diskHysteresisPercent) ?? 2,
                publicRunnerProbeIntervalSeconds: container.decodeIfPresent(Double.self, forKey: .publicRunnerProbeIntervalSeconds) ?? 3600)
        } catch let error as ConfigError {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: error.description))
        }
    }
}

/// Fixed safety limits. Deliberately not configurable.
public enum MonitorLimits {
    public static let activeFraction = 0.5
    public static let quietRecoverySeconds = 60.0
    public static let maxCandidates = 512
    public static let maxIntervalsPerMetric = 128
    /// The policy may not ask for more intervals than this per window, leaving slack under the cap.
    public static let maxWindowIntervals = 120
    public static let maxIncidents = 100
    public static let maxStateBytes = 1 << 20
    public static let maxConfigBytes = 64 << 10
    public static let maxSetupBytes = 64 << 10
    public static let heartbeatSeconds = 60.0
    /// A heartbeat older than this makes `status` report the monitor stale.
    public static let staleAfterSeconds = 150.0
    public static let notificationSpacingSeconds = 60.0
    public static let diskReminderSeconds = 6 * 60 * 60.0
    /// How often a still-public runner asks for a reminder.
    public static let publicRunnerReminderSeconds = 6 * 60 * 60.0
    public static let maxProcessNameScalars = 64
}

public enum ConfigError: Error, Sendable, Equatable, CustomStringConvertible {
    case unreadable(errno: Int32)
    case notRegularFile
    case tooLarge(limitBytes: Int)
    case malformed
    case notAnObject
    case unknownKey(String)
    case notANumber(key: String)
    case outOfRange(key: String, rule: String)

    public var description: String {
        switch self {
        case .unreadable(let code): return "config file unreadable: \(errnoDescription(code))"
        case .notRegularFile: return "config path is not a regular file"
        case .tooLarge(let limit): return "config file exceeds \(limit) bytes"
        case .malformed: return "config file is not valid JSON"
        case .notAnObject: return "config file must contain a JSON object"
        case .unknownKey(let key): return "config has unknown key '\(sanitizedName(String(key.prefix(64))))'"
        case .notANumber(let key): return "config key '\(key)' must be a number"
        case .outOfRange(let key, let rule): return "config key '\(key)' must be \(rule)"
        }
    }
}

/// Parses config JSON. Missing keys take defaults; unknown keys are errors.
public func parsePolicy(_ bytes: [UInt8]) throws(ConfigError) -> WritePolicy {
    let object: Any
    do { object = try JSONSerialization.jsonObject(with: Data(bytes)) } catch { throw .malformed }
    guard let dictionary = object as? [String: Any] else { throw .notAnObject }
    let known = ["sample_interval_seconds", "sustained_window_seconds", "write_threshold_bytes_per_second",
                 "disk_used_threshold_percent", "disk_hysteresis_percent", "public_runner_probe_interval_seconds"]
    if let unknown = dictionary.keys.sorted().first(where: { !known.contains($0) }) { throw .unknownKey(unknown) }
    func number(_ key: String, _ fallback: Double) throws(ConfigError) -> Double {
        guard let value = dictionary[key] else { return fallback }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw .notANumber(key: key)
        }
        return number.doubleValue
    }
    let defaults = WritePolicy.defaults
    return try WritePolicy(
        sampleIntervalSeconds: number(known[0], defaults.sampleIntervalSeconds),
        sustainedWindowSeconds: number(known[1], defaults.sustainedWindowSeconds),
        writeThresholdBytesPerSecond: number(known[2], defaults.writeThresholdBytesPerSecond),
        diskUsedThresholdPercent: number(known[3], defaults.diskUsedThresholdPercent),
        diskHysteresisPercent: number(known[4], defaults.diskHysteresisPercent),
        publicRunnerProbeIntervalSeconds: number(known[5], defaults.publicRunnerProbeIntervalSeconds))
}

/// Reads the config file. A missing file means defaults. A symlinked config is followed (it may be
/// managed elsewhere), but its target must be a regular file within the size limit.
public func loadPolicy(at path: String) throws(ConfigError) -> WritePolicy {
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
    if fd < 0 {
        if errno == ENOENT { return .defaults }
        throw .unreadable(errno: errno)
    }
    defer { close(fd) }
    let bytes: [UInt8]
    switch readRegularFile(fd, limit: MonitorLimits.maxConfigBytes) {
    case .success(let data): bytes = data
    case .failure(.notRegularFile): throw .notRegularFile
    case .failure(.tooLarge): throw .tooLarge(limitBytes: MonitorLimits.maxConfigBytes)
    case .failure(.io(let code)): throw .unreadable(errno: code)
    }
    return try parsePolicy(bytes)
}

public struct RuntimePaths: Sendable, Equatable {
    public let configFile: String
    public let stateDirectory: String
}

/// Fleet's directories win, then XDG base directories. An absolute `FLEET_CONFIG_DIR` / `FLEET_STATE_DIR`
/// names the app's own directory (fleet RFC-01 section 6); absolute XDG_CONFIG_HOME / XDG_STATE_HOME name
/// a base. Relative values are ignored, as the XDG specification requires.
public func runtimePaths(environment: [String: String], home: String) -> RuntimePaths {
    func base(_ variable: String, _ fallback: String) -> String {
        if let value = environment[variable], value.hasPrefix("/") { return value }
        return home + "/" + fallback
    }
    func fleet(_ variable: String) -> String? {
        guard let value = environment[variable], value.hasPrefix("/") else { return nil }
        return value
    }
    let configDirectory = fleet("FLEET_CONFIG_DIR") ?? base("XDG_CONFIG_HOME", ".config") + "/caretaker-macos"
    return RuntimePaths(configFile: configDirectory + "/config.json",
                        stateDirectory: fleet("FLEET_STATE_DIR") ?? base("XDG_STATE_HOME", ".local/state") + "/caretaker-macos")
}

/// The user's home: absolute HOME, otherwise the password database entry.
public func userHomeDirectory(environment: [String: String]) -> String? {
    if let home = environment["HOME"], home.hasPrefix("/") { return home }
    guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
    return String(cString: directory)
}

enum BoundedReadError: Error, Equatable {
    case notRegularFile
    case tooLarge
    case io(Int32)
}

/// Reads a whole regular file of at most `limit` bytes from an open descriptor.
func readRegularFile(_ fd: Int32, limit: Int) -> Result<[UInt8], BoundedReadError> {
    var info = stat()
    guard fstat(fd, &info) == 0 else { return .failure(.io(errno)) }
    guard (info.st_mode & S_IFMT) == S_IFREG else { return .failure(.notRegularFile) }
    guard info.st_size <= limit else { return .failure(.tooLarge) }
    var bytes = [UInt8](repeating: 0, count: limit + 1)
    var count = 0
    while count < bytes.count {
        let read = bytes[count...].withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if read < 0 {
            if errno == EINTR { continue }
            return .failure(.io(errno))
        }
        if read == 0 { break }
        count += read
    }
    guard count <= limit else { return .failure(.tooLarge) }
    return .success(Array(bytes[..<count]))
}
