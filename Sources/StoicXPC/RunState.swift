#if os(macOS)
public import Stoic
internal import Synchronization

final class RunState: Sendable {
    enum Readiness: Sendable {
        case live(XPCRun)
        case lost
        case retry
        case unavailable(XPCUnavailable)
        case buildMismatch(expected: String, found: String)
    }

    struct EndNote: Sendable {
        let reason: String
        let askedAt: AnyClock.Instant
        let byApp: Bool
        fileprivate(set) var outcome: Gate<XPCEndResult>?
    }

    private struct Pending {
        enum Reply {
            case awaited
            case answered
            case abandoned
        }

        var fail: @Sendable () -> Void
        var reply = Reply.awaited
    }

    private struct Mutable {
        var connection: (any XPCConnection)?
        var info: XPCRun?
        var lingering: XPCRun?
        var pending: [UInt64: Pending] = [:]
        var ended = false
        var end: EndNote?
    }

    let number: Int
    let startedAt: AnyClock.Instant

    let ready = Gate<Readiness>()

    let settled = Gate<Bool>()

    private let mutable = Mutex(Mutable())

    init(number: Int, startedAt: AnyClock.Instant) {
        self.number = number
        self.startedAt = startedAt
    }

    var connection: (any XPCConnection)? {
        mutable.withLock { $0.connection }
    }

    var info: XPCRun? {
        mutable.withLock { $0.info }
    }

    var hasEnded: Bool {
        mutable.withLock { $0.ended }
    }

    var endNote: EndNote? {
        mutable.withLock { $0.end }
    }

    func attach(_ connection: any XPCConnection) -> Bool {
        mutable.withLock { state in
            guard !state.ended else { return false }
            state.connection = connection
            return true
        }
    }

    func setInfo(_ info: XPCRun) {
        mutable.withLock { $0.info = info }
    }

    func setLingering(_ process: XPCRun) {
        mutable.withLock { $0.lingering = process }
    }

    var process: XPCRun? {
        mutable.withLock { $0.info ?? $0.lingering }
    }

    func askToEnd(reason: String, byApp: Bool, at instant: AnyClock.Instant) -> (outcome: Gate<XPCEndResult>, first: Bool) {
        mutable.withLock { state in
            if let outcome = state.end?.outcome { return (outcome, false) }
            let outcome = Gate<XPCEndResult>()
            var end = state.end ?? EndNote(reason: reason, askedAt: instant, byApp: byApp)
            end.outcome = outcome
            state.end = end
            return (outcome, true)
        }
    }

    func noteEnd(reason: String, byApp: Bool, at instant: AnyClock.Instant) {
        mutable.withLock { state in
            if state.end == nil { state.end = EndNote(reason: reason, askedAt: instant, byApp: byApp) }
        }
    }

    func end() -> (failures: [@Sendable () -> Void], connection: (any XPCConnection)?)? {
        mutable.withLock { state in
            guard !state.ended else { return nil }
            state.ended = true
            let failures = state.pending.values.filter { $0.reply == .awaited }.map(\.fail)
            state.pending = [:]
            defer { state.connection = nil }
            return (failures, state.connection)
        }
    }

    func register(_ id: UInt64, fail: @escaping @Sendable () -> Void) -> Bool {
        mutable.withLock { state in
            guard !state.ended, state.end == nil else { return false }
            state.pending[id] = Pending(fail: fail)
            return true
        }
    }

    func answered(_ id: UInt64) {
        mutable.withLock { state in
            guard let pending = state.pending[id] else { return }
            if pending.reply == .abandoned {
                state.pending[id] = nil
            } else {
                state.pending[id]?.reply = .answered
            }
        }
    }

    func finished(_ id: UInt64) {
        mutable.withLock { _ = $0.pending.removeValue(forKey: id) }
    }

    func abandon(_ id: UInt64) -> Bool {
        mutable.withLock { state in
            guard let pending = state.pending[id] else { return false }
            if pending.reply == .answered {
                state.pending[id] = nil
                return false
            }
            state.pending[id]?.reply = .abandoned
            return true
        }
    }

    func isStillUnanswered(_ id: UInt64) -> Bool {
        mutable.withLock { state in
            guard !state.ended, let pending = state.pending[id] else { return false }
            return pending.reply != .answered
        }
    }
}
#endif
