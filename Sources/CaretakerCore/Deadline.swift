import Foundation

public enum Bounded<Value: Sendable>: Sendable {
    case value(Value)
    case timedOut
    /// An earlier native call has not returned; no second call was started.
    case busy
}

/// Admits at most one outstanding native call per process. A call that never returns keeps the gate
/// closed, so hung calls cannot pile up; callers see `busy` instead of waiting.
public final class NativeCallGate: @unchecked Sendable {
    private let lock = NSLock()
    private var outstanding = false

    public init() {}

    public func enter() -> Bool {
        lock.withLock {
            guard !outstanding else { return false }
            outstanding = true
            return true
        }
    }

    public func leave() { lock.withLock { outstanding = false } }
}

/// Resumes its continuation exactly once: with the native result, or with nil at the deadline.
private final class OneShot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value?, Never>?

    init(_ continuation: CheckedContinuation<Value?, Never>) { self.continuation = continuation }

    func resume(_ value: Value?) {
        let pending: CheckedContinuation<Value?, Never>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}

/// Runs a native call with a hard deadline. The caller resumes at the deadline even if the call never
/// returns; that does not rely on cooperative cancellation. The abandoned call keeps the gate closed.
public func bounded<Value: Sendable>(seconds: Double, gate: NativeCallGate,
                              _ operation: @escaping @Sendable () async -> Value) async -> Bounded<Value> {
    guard gate.enter() else { return .busy }
    let result: Value? = await withCheckedContinuation { continuation in
        let shot = OneShot(continuation)
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { shot.resume(nil) }
        Task.detached {
            let value = await operation()
            gate.leave()
            shot.resume(value)
        }
    }
    return result.map(Bounded.value) ?? .timedOut
}
