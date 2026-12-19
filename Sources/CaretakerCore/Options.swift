public struct Options: Sendable, Equatable {
    public var intervalSeconds: Double = 10
    /// Nil runs until interrupted.
    public var samples: Int?
    public var json = false
}

public struct MonitorOptions: Sendable, Equatable {
    public var configPath: String?
    public var stateDirectory: String?
    /// Nil runs until stopped.
    public var samples: Int?

    public init(configPath: String? = nil, stateDirectory: String? = nil, samples: Int? = nil) {
        self.configPath = configPath
        self.stateDirectory = stateDirectory
        self.samples = samples
    }
}

public struct InspectOptions: Sendable, Equatable {
    public var stateDirectory: String?
    public var json = false
}

public struct VersionOptions: Sendable, Equatable {
    public var json = false
}

public enum NotificationsCommand: Sendable, Equatable {
    case status(InspectOptions)
    case authorize(stateDirectory: String?)
    case test(stateDirectory: String?)
}

/// The subcommands of fleet's app contract (fleet RFC-01 section 7.2).
public enum FleetCommand: Sendable, Equatable {
    case version
    case health
    case serveMonitor
}

public enum Command: Sendable, Equatable {
    case help
    case run(Options)
    case monitor(MonitorOptions)
    case status(InspectOptions)
    case incidents(InspectOptions)
    case version(VersionOptions)
    case notifications(NotificationsCommand)
    case fleet(FleetCommand)
}

public struct UsageError: Error, Sendable, Equatable {
    public let message: String
    /// The message is the whole stderr line: no `caretaker:` prefix and no pointer to `--help`.
    public var verbatim = false
}

public let usageText = """
    Usage: caretaker [--interval SECONDS] [--samples COUNT] [--json]
           caretaker monitor [--config PATH] [--state-dir PATH] [--samples COUNT]
           caretaker status [--state-dir PATH] [--json]
           caretaker incidents [--state-dir PATH] [--json]
           caretaker version [--json]
           caretaker notifications status [--state-dir PATH] [--json]
           caretaker notifications authorize [--state-dir PATH]
           caretaker notifications test [--state-dir PATH]
           caretaker fleet version | health | serve monitor

    Foreground sampler of same-user process and system resource accounting.
    The default sampler reads numeric metadata only and writes nothing to disk.

    Options:
      --interval SECONDS  Time between sample starts, 0.1 to 3600 (default 10).
      --samples COUNT     Stop after COUNT samples. Omit to run until interrupted.
      --json              Print one JSON object per sample (NDJSON) instead of text.
      --help              Show this help.
      --version           Show this executable's runtime version identity.

    Rates need a previous sample of the same process identity, so the first
    sample reports them as unavailable.

    Subcommands:
      monitor        Silent sustained-write monitor with bounded private state.
                     Runs until stopped, or for --samples COUNT sampling
                     attempts; a failed collection counts as one attempt.
      status         Monitor liveness, heartbeat, coverage and notification
                     readiness. Exits 0 only when live, fresh and ready to warn.
      incidents      Retained incidents with measured write accounting.
      version        This executable's own runtime version identity: versioned
                     clean release, dirty development, or legacy unknown.
                     Status shows the running monitor's identity instead.
      notifications  status: native settings, no permission request.
                     authorize: explicitly ask for alert permission once.
                     test: submit one self-test alert when authorized.
      fleet          Fleet's app contract; each subcommand takes no arguments.
                     version: one JSON object with the release tag and commit.
                     health: one JSON object; exit 0 when the monitor is live,
                     fresh and runs this release. Notification readiness is
                     reported, never failing.
                     serve monitor: the monitor, in the foreground until SIGTERM.

    Config: $FLEET_CONFIG_DIR/config.json, else $XDG_CONFIG_HOME/caretaker-macos/config.json
    (default ~/.config/caretaker-macos).
    State: $FLEET_STATE_DIR, else $XDG_STATE_HOME/caretaker-macos (default ~/.local/state/caretaker-macos).
    Fleet sets FLEET_* for its subcommands; an absolute value wins over XDG.
    Writes are process write accounting, not file growth.

    """

public func parseArguments(_ arguments: [String]) throws(UsageError) -> Command {
    if arguments.contains("--help") { return .help }
    if arguments.contains("--version") { return .version(VersionOptions(json: false)) }
    switch arguments.first {
    case "monitor":
        let flags = try parseFlags(arguments.dropFirst(), values: ["--config", "--state-dir", "--samples"], switches: [])
        var options = MonitorOptions(configPath: flags.values["--config"], stateDirectory: flags.values["--state-dir"])
        if let value = flags.values["--samples"] { options.samples = try sampleCount(value) }
        return .monitor(options)
    case "status", "incidents":
        let options = try inspectOptions(arguments.dropFirst())
        return arguments.first == "status" ? .status(options) : .incidents(options)
    case "version":
        let flags = try parseFlags(arguments.dropFirst(), values: [], switches: ["--json"])
        return .version(VersionOptions(json: flags.switches.contains("--json")))
    case "notifications":
        let rest = arguments.dropFirst()
        switch rest.first {
        case "status": return .notifications(.status(try inspectOptions(rest.dropFirst())))
        case "authorize", "test":
            let flags = try parseFlags(rest.dropFirst(), values: ["--state-dir"], switches: [])
            let directory = flags.values["--state-dir"]
            return .notifications(rest.first == "authorize" ? .authorize(stateDirectory: directory)
                                                            : .test(stateDirectory: directory))
        case .some(let other): throw UsageError(message: "unknown notifications command '\(sanitizedName(other))'")
        case .none: throw UsageError(message: "notifications requires 'status', 'authorize' or 'test'")
        }
    case "fleet":
        return .fleet(try fleetCommand(arguments.dropFirst()))
    default:
        break
    }
    var options = Options()
    var seen = Set<String>()
    var remaining = arguments[...]
    while let argument = remaining.popFirst() {
        guard ["--interval", "--samples", "--json"].contains(argument) else {
            throw UsageError(message: "unknown option '\(argument)'")
        }
        guard seen.insert(argument).inserted else {
            throw UsageError(message: "option '\(argument)' given more than once")
        }
        if argument == "--json" {
            options.json = true
            continue
        }
        guard let value = remaining.popFirst() else {
            throw UsageError(message: "option '\(argument)' requires a value")
        }
        if argument == "--interval" {
            guard let seconds = Double(value), seconds.isFinite else {
                throw UsageError(message: "--interval must be a finite number of seconds, got '\(value)'")
            }
            guard (0.1...3600).contains(seconds) else {
                throw UsageError(message: "--interval must be between 0.1 and 3600 seconds, got '\(value)'")
            }
            options.intervalSeconds = seconds
        } else {
            options.samples = try sampleCount(value)
        }
    }
    return .run(options)
}

private let fleetUsage = "usage: caretaker fleet version | health | serve monitor"

private func fleetCommand(_ arguments: ArraySlice<String>) throws(UsageError) -> FleetCommand {
    switch arguments.first {
    case "version" where arguments.count == 1: return .version
    case "health" where arguments.count == 1: return .health
    case "serve":
        let service = arguments.dropFirst()
        guard !service.isEmpty else {
            throw UsageError(message: "caretaker fleet serve: missing service (known: monitor)", verbatim: true)
        }
        guard service.elementsEqual(["monitor"]) else {
            throw UsageError(message: "caretaker fleet serve: unknown service "
                + "\(sanitizedName(service.joined(separator: " "))) (known: monitor)", verbatim: true)
        }
        return .serveMonitor
    default:
        throw UsageError(message: fleetUsage, verbatim: true)
    }
}

private func sampleCount(_ value: String) throws(UsageError) -> Int {
    guard let count = Int(value), count > 0 else {
        throw UsageError(message: "--samples must be a positive integer, got '\(value)'")
    }
    return count
}

private func inspectOptions(_ arguments: ArraySlice<String>) throws(UsageError) -> InspectOptions {
    let flags = try parseFlags(arguments, values: ["--state-dir"], switches: ["--json"])
    return InspectOptions(stateDirectory: flags.values["--state-dir"], json: flags.switches.contains("--json"))
}

private struct Flags {
    var values: [String: String] = [:]
    var switches: Set<String> = []
}

private func parseFlags(_ arguments: ArraySlice<String>, values: Set<String>,
                        switches: Set<String>) throws(UsageError) -> Flags {
    var flags = Flags()
    var remaining = arguments
    while let argument = remaining.popFirst() {
        if switches.contains(argument) {
            guard flags.switches.insert(argument).inserted else {
                throw UsageError(message: "option '\(argument)' given more than once")
            }
            continue
        }
        guard values.contains(argument) else {
            throw UsageError(message: "unknown option '\(sanitizedName(argument))'")
        }
        guard flags.values[argument] == nil else {
            throw UsageError(message: "option '\(argument)' given more than once")
        }
        guard let value = remaining.popFirst(), !value.isEmpty else {
            throw UsageError(message: "option '\(argument)' requires a value")
        }
        flags.values[argument] = value
    }
    return flags
}
