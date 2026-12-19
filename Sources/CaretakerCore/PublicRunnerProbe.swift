import Foundation

// A probe over the self-hosted GitHub Actions runners registered on this Mac.
//
// The runner registration files under `~/.local/share/actions-runners/*/.runner` name the repository
// each runner serves. A runner serving a public repository lets a fork pull request run its own
// workflow file on this Mac, so the probe reports a repository whose GitHub visibility is `public`.
//
// The probe reads only the runner's own registration file and asks GitHub for the repository's
// visibility. It never reads runner credentials, tokens, diagnostics or work directories, and it
// never reads or prints the credentials of the `gh` CLI it uses for the lookup.

// MARK: - Runner registrations

/// The default directory holding the runner registrations on this Mac.
public func defaultRunnerRoot(home: String) -> String {
    home + "/.local/share/actions-runners"
}

/// A runner registered on this Mac, as its own registration file describes it.
public struct RunnerRegistration: Sendable, Equatable, Codable {
    /// The directory name under the runners root, which is how the runner is identified to the user.
    public let directoryName: String
    public let owner: String
    public let repository: String
    public let gitHubUrl: String

    public init(directoryName: String, owner: String, repository: String, gitHubUrl: String) {
        self.directoryName = directoryName
        self.owner = owner
        self.repository = repository
        self.gitHubUrl = gitHubUrl
    }
}

/// Why a runner directory could not be read as a registration.
public enum RunnerFileProblem: String, Sendable, Equatable, Codable {
    case unreadable
    case tooLarge
    case malformed
    case missingGitHubUrl
    case unexpectedGitHubUrl
}

/// The outcome of reading one runner directory.
public enum RunnerRegistrationResult: Sendable, Equatable {
    case registered(RunnerRegistration)
    case failed(directoryName: String, problem: RunnerFileProblem)
}

/// The largest registration file the probe reads. The real file is a few hundred bytes.
public let maxRunnerFileBytes = 64 << 10

/// Reads every runner registration under `root`.
///
/// A directory without a `.runner` file is not a runner and is skipped without a finding. A directory
/// whose `.runner` file cannot be read is reported, because its repository is then unknown.
///
/// Returns the per-directory results and an error for the root directory itself. A missing root
/// directory is not an error: the Mac simply has no registered runners.
public func readRunnerRegistrations(in root: String) -> ([RunnerRegistrationResult], String?) {
    let manager = FileManager.default
    let entries: [String]
    do {
        entries = try manager.contentsOfDirectory(atPath: root)
    } catch {
        let code = (error as NSError).code
        if code == NSFileReadNoSuchFileError || code == NSFileNoSuchFileError {
            return ([], nil)
        }
        return ([], "runner directory unreadable: \(sanitizedName(error.localizedDescription))")
    }
    var results: [RunnerRegistrationResult] = []
    for name in entries.sorted() {
        let directory = root + "/" + name
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            continue
        }
        let file = directory + "/.runner"
        guard manager.fileExists(atPath: file) else { continue } // not a runner: no registration file
        results.append(readRunnerRegistration(at: file, directoryName: name))
    }
    return (results, nil)
}

/// Reads one `.runner` file. The file is UTF-8 JSON with a byte-order mark, which is stripped
/// before parsing.
private func readRunnerRegistration(at path: String, directoryName: String) -> RunnerRegistrationResult {
    let manager = FileManager.default
    let attributes: [FileAttributeKey: Any]
    do {
        attributes = try manager.attributesOfItem(atPath: path)
    } catch {
        return .failed(directoryName: directoryName, problem: .unreadable)
    }
    if let size = attributes[.size] as? NSNumber, size.intValue > maxRunnerFileBytes {
        return .failed(directoryName: directoryName, problem: .tooLarge)
    }
    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: path))
    } catch {
        return .failed(directoryName: directoryName, problem: .unreadable)
    }
    return parseRunnerRegistration(bytes: [UInt8](data), directoryName: directoryName)
}

/// Parses the contents of a `.runner` file.
public func parseRunnerRegistration(bytes: [UInt8], directoryName: String) -> RunnerRegistrationResult {
    var body = bytes
    // The file starts with a UTF-8 byte-order mark, which JSON parsers reject.
    if body.count >= 3, body[0] == 0xEF, body[1] == 0xBB, body[2] == 0xBF {
        body.removeFirst(3)
    }
    guard let object = try? JSONSerialization.jsonObject(with: Data(body)),
          let dictionary = object as? [String: Any] else {
        return .failed(directoryName: directoryName, problem: .malformed)
    }
    guard let raw = dictionary["gitHubUrl"] as? String else {
        return .failed(directoryName: directoryName, problem: .missingGitHubUrl)
    }
    guard let (owner, repository) = gitHubOwnerAndRepository(raw) else {
        return .failed(directoryName: directoryName, problem: .unexpectedGitHubUrl)
    }
    return .registered(RunnerRegistration(directoryName: directoryName, owner: owner, repository: repository,
                                          gitHubUrl: raw))
}

/// The owner and repository of a `https://github.com/<owner>/<repository>` URL.
public func gitHubOwnerAndRepository(_ raw: String) -> (String, String)? {
    guard let url = URL(string: raw), url.scheme?.lowercased() == "https",
          url.host?.lowercased() == "github.com" else { return nil }
    let parts = url.path.split(separator: "/").map(String.init)
    guard parts.count == 2 else { return nil }
    let (owner, repository) = (parts[0], parts[1])
    guard isRepositoryNameComponent(owner), isRepositoryNameComponent(repository) else { return nil }
    return (owner, repository)
}

/// A conservative owner or repository name: letters, digits, dot, dash, underscore.
private func isRepositoryNameComponent(_ name: String) -> Bool {
    guard !name.isEmpty, name.count <= 100 else { return false }
    return name.allSatisfy { character in
        character.isLetter || character.isNumber || character == "." || character == "-" || character == "_"
    }
}

// MARK: - Repository visibility

/// The visibility GitHub reports for a repository.
public enum RepositoryVisibility: String, Sendable, Equatable, Codable {
    case `public`
    case `private`
    case `internal`
}

/// The result of asking GitHub for a repository's visibility. A failure is unknown, never `public`.
public enum VisibilityLookupResult: Sendable, Equatable {
    case visibility(RepositoryVisibility)
    case failed(reason: String)
}

/// The boundary between the probe and GitHub.
public protocol RepositoryVisibilityLookup: Sendable {
    func visibility(owner: String, repository: String) async -> VisibilityLookupResult
}

/// Looks the visibility up through the installed `gh` CLI, which holds the user's own GitHub login.
/// Caretaker never reads, copies or prints a credential.
public struct GhRepositoryVisibilityLookup: RepositoryVisibilityLookup {
    /// The `gh` CLI to run, or nil when it is not installed.
    public let executable: String?
    public let timeoutSeconds: Double

    public init(executable: String? = nil, timeoutSeconds: Double = 30) {
        self.executable = executable ?? Self.resolveExecutable()
        self.timeoutSeconds = timeoutSeconds
    }

    /// Finds the `gh` CLI on `PATH` or in the usual install locations.
    public static func resolveExecutable(environment: [String: String] = ProcessInfo.processInfo.environment,
                                         fileManager: FileManager = .default) -> String? {
        var candidates: [String] = []
        if let path = environment["PATH"] {
            candidates += path.split(separator: ":").map { $0 + "/gh" }
        }
        candidates += ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
        for candidate in candidates where fileManager.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    public func visibility(owner: String, repository: String) async -> VisibilityLookupResult {
        guard let executable else {
            return .failed(reason: "the gh CLI was not found")
        }
        let result = await runProcess(executable: executable,
                                      arguments: ["api", "repos/\(owner)/\(repository)", "--jq", ".visibility"],
                                      timeoutSeconds: timeoutSeconds)
        if let failure = result.launchFailure {
            return .failed(reason: failure)
        }
        if result.timedOut {
            return .failed(reason: "GitHub API request timed out")
        }
        guard result.exitCode == 0 else {
            let detail = sanitizedName(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            return .failed(reason: detail.isEmpty ? "GitHub API request failed" : String(detail.prefix(200)))
        }
        let text = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let visibility = RepositoryVisibility(rawValue: text) else {
            return .failed(reason: "unexpected visibility '\(sanitizedName(String(text.prefix(64))))'")
        }
        return .visibility(visibility)
    }
}

// MARK: - The probe

/// A runner whose repository GitHub reports as public.
public struct PublicRunner: Sendable, Equatable, Codable {
    public let directoryName: String
    public let owner: String
    public let repository: String
    public let gitHubUrl: String

    public init(registration: RunnerRegistration) {
        directoryName = registration.directoryName
        owner = registration.owner
        repository = registration.repository
        gitHubUrl = registration.gitHubUrl
    }

    /// The repository as `owner/repository`.
    public var fullName: String { owner + "/" + repository }
}

/// A runner whose repository visibility could not be determined. It is unknown, not public.
public struct UnknownRunnerVisibility: Sendable, Equatable, Codable {
    public let directoryName: String
    public let owner: String
    public let repository: String
    public let reason: String

    public init(registration: RunnerRegistration, reason: String) {
        directoryName = registration.directoryName
        owner = registration.owner
        repository = registration.repository
        self.reason = reason
    }
}

/// A runner directory whose registration file could not be read.
public struct UnreadableRunner: Sendable, Equatable, Codable {
    public let directoryName: String
    public let problem: RunnerFileProblem

    public init(directoryName: String, problem: RunnerFileProblem) {
        self.directoryName = directoryName
        self.problem = problem
    }
}

/// One probe run.
public struct PublicRunnerProbeOutcome: Sendable, Equatable, Codable {
    public let sampledAt: Date
    /// How many runner registrations the probe read.
    public let registeredRunners: Int
    public let publicRunners: [PublicRunner]
    public let unknownVisibility: [UnknownRunnerVisibility]
    public let unreadableRegistrations: [UnreadableRunner]
    /// Set when the runners directory itself could not be read.
    @ExplicitNull public var rootError: String?

    public init(sampledAt: Date, registeredRunners: Int, publicRunners: [PublicRunner],
                unknownVisibility: [UnknownRunnerVisibility],
                unreadableRegistrations: [UnreadableRunner], rootError: String?) {
        self.sampledAt = sampledAt
        self.registeredRunners = registeredRunners
        self.publicRunners = publicRunners
        self.unknownVisibility = unknownVisibility
        self.unreadableRegistrations = unreadableRegistrations
        self.rootError = rootError
    }

    /// No runner serves a public repository.
    public var passed: Bool { publicRunners.isEmpty }

    /// Every registered runner's repository visibility was determined. An incomplete probe cannot
    /// clear a finding, because an unknown repository might be public.
    public var complete: Bool {
        unknownVisibility.isEmpty && unreadableRegistrations.isEmpty && rootError == nil
    }

    /// The number of runners the probe read.
    public var runnerCount: Int { registeredRunners }
}

/// Reads the registered runners on this Mac and asks GitHub for each repository's visibility.
public struct PublicRunnerProbe: Sendable {
    public let root: String
    private let lookup: any RepositoryVisibilityLookup

    public init(root: String, lookup: any RepositoryVisibilityLookup) {
        self.root = root
        self.lookup = lookup
    }

    /// Runs the probe once. Lookups run concurrently and each one is bounded in time.
    public func run(at date: Date) async -> PublicRunnerProbeOutcome {
        let (results, rootError) = readRunnerRegistrations(in: root)
        var registrations: [RunnerRegistration] = []
        var unreadable: [UnreadableRunner] = []
        for result in results {
            switch result {
            case .registered(let registration): registrations.append(registration)
            case .failed(let directoryName, let problem): unreadable.append(UnreadableRunner(directoryName: directoryName, problem: problem))
            }
        }
        let looked = await withTaskGroup(of: (Int, VisibilityLookupResult).self) { group -> [(Int, VisibilityLookupResult)] in
            for (index, registration) in registrations.enumerated() {
                group.addTask {
                    (index, await lookup.visibility(owner: registration.owner, repository: registration.repository))
                }
            }
            var collected: [(Int, VisibilityLookupResult)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        var publicRunners: [PublicRunner] = []
        var unknown: [UnknownRunnerVisibility] = []
        for (index, result) in looked.sorted(by: { $0.0 < $1.0 }) {
            let registration = registrations[index]
            switch result {
            case .visibility(let visibility):
                if visibility == .public { publicRunners.append(PublicRunner(registration: registration)) }
            case .failed(let reason):
                unknown.append(UnknownRunnerVisibility(registration: registration, reason: reason))
            }
        }
        return PublicRunnerProbeOutcome(sampledAt: date, registeredRunners: registrations.count,
                                        publicRunners: publicRunners, unknownVisibility: unknown,
                                        unreadableRegistrations: unreadable, rootError: rootError)
    }
}

// MARK: - Running a child process

/// The result of running one child process.
public struct ProcessResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool
    /// Set when the process could not be started at all.
    @ExplicitNull public var launchFailure: String?

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool, launchFailure: String?) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.launchFailure = launchFailure
    }
}

/// Collects output from a pipe without blocking.
final class ProcessOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var _ended = false

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
    }

    /// The pipe reached end of file: every writer closed it.
    func end() {
        lock.lock()
        defer { lock.unlock() }
        _ended = true
    }

    var ended: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _ended
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Resumes a continuation exactly once.
final class ProcessCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var finished = false
    private var timedOut = false
    private var terminate: (() -> Void)?

    func install(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if finished {
            let value = !timedOut
            lock.unlock()
            continuation.resume(returning: value)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// The process exited on its own.
    func exited() {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: true)
    }

    /// The deadline passed. The process is terminated and the result is a timeout.
    func timeOut() {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        timedOut = true
        let continuation = self.continuation
        self.continuation = nil
        let terminate = self.terminate
        lock.unlock()
        continuation?.resume(returning: false)
        terminate?()
    }

    func onTimeout(_ action: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        terminate = action
    }
}

/// Holds a `Process` for a handler that Swift cannot prove safe.
final class ProcessBox: @unchecked Sendable {
    let process = Process()
}

/// How long `runProcess` waits for the output pipes to reach end of file after the process exits.
let processDrainSeconds: Double = 1

/// Runs one child process and collects its output. The wait is bounded: on timeout the process is
/// terminated and the result reports the timeout, and output a surviving grandchild still holds back
/// is not waited for beyond `processDrainSeconds`.
public func runProcess(executable: String, arguments: [String], timeoutSeconds: Double) async -> ProcessResult {
    let box = ProcessBox()
    let process = box.process
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    let outputBuffer = ProcessOutputBuffer()
    let errorBuffer = ProcessOutputBuffer()
    output.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty {
            handle.readabilityHandler = nil
            outputBuffer.end()
        } else {
            outputBuffer.append(data)
        }
    }
    errors.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty {
            handle.readabilityHandler = nil
            errorBuffer.end()
        } else {
            errorBuffer.append(data)
        }
    }
    do {
        try process.run()
    } catch {
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        return ProcessResult(exitCode: -1, stdout: "", stderr: "", timedOut: false,
                             launchFailure: "could not run '\(sanitizedName(executable))': "
                                + sanitizedName(error.localizedDescription))
    }
    let completion = ProcessCompletion()
    let exited = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        completion.install(continuation)
        completion.onTimeout { if box.process.isRunning { box.process.terminate() } }
        process.terminationHandler = { _ in completion.exited() }
        // The process may already have exited before the handler was set; the completion guard makes a
        // second resume harmless.
        if !process.isRunning { completion.exited() }
        Task {
            let nanoseconds = UInt64(max(timeoutSeconds, 0.1) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            completion.timeOut()
        }
    }
    if !exited {
        // The timeout only sends SIGTERM, and it may not have been sent yet. Reading terminationStatus
        // while the child still runs raises an Objective-C exception, so wait for the exit, and kill a
        // child that ignores the signal.
        let patience = Date().addingTimeInterval(2)
        while process.isRunning && Date() < patience {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        while process.isRunning {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    if exited {
        // The handlers are still reading what the pipes hold. Wait for both to reach end of file, but
        // only briefly: a grandchild that outlives the process can hold a pipe open for as long as it
        // runs, and a blocking read to the end would wait on it. After a timeout the result keeps only
        // what was already read.
        let drained = Date().addingTimeInterval(processDrainSeconds)
        while !(outputBuffer.ended && errorBuffer.ended) && Date() < drained {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
    output.fileHandleForReading.readabilityHandler = nil
    errors.fileHandleForReading.readabilityHandler = nil
    return ProcessResult(exitCode: process.terminationStatus, stdout: outputBuffer.text, stderr: errorBuffer.text,
                         timedOut: !exited, launchFailure: nil)
}
