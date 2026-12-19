import CaretakerCore
import Darwin

/// The original foreground sampler, unchanged in behavior.
func runSampler(_ options: Options) -> Never {
    let intervalNanoseconds = UInt64(options.intervalSeconds * 1e9)
    var previous: Snapshot?
    var sequence = 1
    while true {
        let started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let snapshot: Snapshot
        do {
            snapshot = try collectSnapshot()
        } catch {
            fail("sampling failed: \(error.description)", code: 1)
        }
        let observation = derive(previous: previous, current: snapshot, sequence: sequence)
        do {
            if options.json {
                let data: [UInt8]
                do { data = try jsonLine(observation) } catch { throw OutputError.encoding("\(error)") }
                try writeAll(STDOUT_FILENO, data)
            } else {
                try writeAll(STDOUT_FILENO, Array(textBlock(observation).utf8))
            }
        } catch let error as OutputError {
            fail(error.description, code: 1)
        } catch {
            fail("output failed: \(error)", code: 1)
        }
        previous = snapshot
        if let limit = options.samples, sequence >= limit { break }
        sequence += 1
        sleep(untilUptimeNanoseconds: started + intervalNanoseconds)
    }
    exit(0)
}
