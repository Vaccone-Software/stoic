#if os(macOS)
internal import Synchronization

final class ReplySlot<Value: Sendable>: Sendable {
    private enum State {
        case empty
        case early(Value)
        case waiting(CheckedContinuation<Value, Never>)
        case done
    }

    private let state = Mutex(State.empty)

    init() {}

    func wait(cancelled: @escaping @Sendable () -> Value) async -> Value {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value, Never>) in
                let early: Value? = state.withLock { state in
                    switch state {
                    case .empty:
                        state = .waiting(continuation)
                        return nil
                    case .early(let value):
                        state = .done
                        return value
                    case .waiting, .done:
                        preconditionFailure("a reply slot is waited on once")
                    }
                }
                if let early { continuation.resume(returning: early) }
            }
        } onCancel: {
            settle(cancelled())
        }
    }

    @discardableResult
    func settle(_ value: Value) -> Bool {
        let outcome: (settled: Bool, continuation: CheckedContinuation<Value, Never>?) = state.withLock { state in
            switch state {
            case .empty:
                state = .early(value)
                return (true, nil)
            case .waiting(let continuation):
                state = .done
                return (true, continuation)
            case .early, .done:
                return (false, nil)
            }
        }
        outcome.continuation?.resume(returning: value)
        return outcome.settled
    }
}
#endif
