import CaretakerCore
import Darwin

enum OutputError: Error, CustomStringConvertible {
    case write(errno: Int32)
    case encoding(String)

    var description: String {
        switch self {
        case .write(let code): return "write to stdout failed: \(errnoDescription(code))"
        case .encoding(let message): return "JSON encoding failed: \(message)"
        }
    }
}

func writeAll(_ fd: Int32, _ bytes: [UInt8]) throws(OutputError) {
    var offset = 0
    while offset < bytes.count {
        let written = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if written < 0 {
            if errno == EINTR { continue }
            throw .write(errno: errno)
        }
        offset += written
    }
}

func fail(_ message: String, code: Int32) -> Never {
    try? writeAll(STDERR_FILENO, Array("caretaker: \(message)\n".utf8))
    exit(code)
}

/// Sleeps until the awake-clock deadline, resuming after signals.
func sleep(untilUptimeNanoseconds deadline: UInt64) {
    while true {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard now < deadline else { return }
        let remaining = deadline - now
        var request = timespec(tv_sec: Int(remaining / 1_000_000_000), tv_nsec: Int(remaining % 1_000_000_000))
        _ = nanosleep(&request, nil)
    }
}
