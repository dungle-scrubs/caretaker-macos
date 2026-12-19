import Foundation
import Testing
@testable import CaretakerCore

// Seam (machine-made): bounded(seconds:gate:_:), the hard deadline used for every native
// UserNotifications call. The operation below never returns and ignores cancellation.

private final class Parked: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Int, Never>] = []

    func park() async -> Int {
        await withCheckedContinuation { continuation in lock.withLock { continuations.append(continuation) } }
    }

    func release(_ value: Int) {
        let all = lock.withLock { defer { continuations.removeAll() }; return continuations }
        for continuation in all { continuation.resume(returning: value) }
    }
}

@Test func deadlineBoundsANonCooperativeCallAndRefusesToStackAnother() async {
    let gate = NativeCallGate()
    let parked = Parked()
    let started = Date()
    let first = await bounded(seconds: 0.2, gate: gate) { await parked.park() }
    let elapsed = Date().timeIntervalSince(started)
    guard case .timedOut = first else { Issue.record("expected timedOut, got \(first)"); return }
    #expect(elapsed < 2)

    // The hung call still holds the gate: a second call is refused instead of queued behind it.
    guard case .busy = await bounded(seconds: 0.2, gate: gate, { 1 }) else { Issue.record("expected busy"); return }

    // Once the native call finally returns, the gate reopens; the late value is discarded.
    parked.release(7)
    try? await Task.sleep(nanoseconds: 100_000_000)
    guard case .value(5) = await bounded(seconds: 1, gate: gate, { 5 }) else { Issue.record("expected value 5"); return }
}
