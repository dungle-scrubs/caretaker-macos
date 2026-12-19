import CaretakerCore
import Darwin
import Dispatch
import Foundation

// Every command writes output: a closed pipe becomes a reported write error instead of a silent kill.
signal(SIGPIPE, SIG_IGN)

let command: Command
do {
    command = try parseArguments(Array(CommandLine.arguments.dropFirst()))
} catch {
    if error.verbatim {
        try? writeAll(STDERR_FILENO, Array("\(error.message)\n".utf8))
        exit(2)
    }
    fail("\(error.message)\nTry 'caretaker --help'.", code: 2)
}

/// Runs async work with the main queue serviced, as UserNotifications expects, then exits.
func runAsync(_ body: @escaping @Sendable () async -> Int32) -> Never {
    Task.detached { exit(await body()) }
    dispatchMain()
}

switch command {
case .help:
    do { try writeAll(STDOUT_FILENO, Array(usageText.utf8)) } catch { fail(error.description, code: 1) }
    exit(0)
case .run(let options):
    runSampler(options)
case .status(let options):
    exit(runStatus(options))
case .incidents(let options):
    exit(runIncidents(options))
case .version(let options):
    let report = runtimeReport(for: Bundle.main)
    if options.json { emitJSON(report) } else { emit(Array(versionText(report).utf8)) }
    exit(0)
case .monitor(let options):
    runMonitor(options)
case .notifications(let subcommand):
    runAsync { await runNotifications(subcommand) }
case .fleet(let subcommand):
    runFleet(subcommand)
}
