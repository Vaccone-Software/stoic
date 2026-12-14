internal import Foundation
internal import Stoic
internal import Synchronization

struct PreparedRequest: Sendable {
    var request: HTTPRequest
    var host: String
    var hostKey: String
    var path: String
    var query: String?
    var safeToRepeat: Bool
    var overrides: HTTPOverrides
    var source: HTTPRequest
    var sourceKey: IdempotencyKey?
    var generation: Int
    var clientHeadersAllowed: Bool
    var carriesClientHeaders: Bool

    var fields: [Event.Field] {
        [
            .init("method", .string(request.method.rawValue), privacy: .public),
            .init("host", .string(host), privacy: .public),
            .init("path", .string(path), privacy: .public),
        ]
    }
}

enum BodyMode: Sendable {
    case buffered
    case streamed(limit: Int, accepted: Set<Int>)
}

enum ResponseBody {
    static func willBeTransferred(method: HTTPMethod, status: Int) -> Bool {
        if method == .head { return false }
        switch status {
        case 204, 304: return false
        default: return true
        }
    }
}

struct Received: Sendable {
    var response: HTTPResponse
    var stream: HTTPBodyStream?
}

struct Delivered: Sendable {
    var response: HTTPResponse
    var stream: HTTPBodyStream?
    var attempts: Int
    var label: String
    var fields: [Event.Field]
}

final class GuardedBody: Sendable {
    private let source: HTTPBodyStream
    private let limit: Int
    private let attempts: Int
    private let label: String
    private let fields: [Event.Field]
    private let received = Mutex(0)
    private let abandoned = Mutex(false)

    init(_ source: HTTPBodyStream, limit: Int, attempts: Int, label: String, fields: [Event.Field]) {
        self.source = source
        self.limit = limit
        self.attempts = attempts
        self.label = label
        self.fields = fields
    }

    var stream: HTTPBodyStream {
        HTTPBodyStream(next: { try await self.next() }, cancel: {
            self.abandoned.withLock { $0 = true }
            self.source.cancel()
        })
    }

    private func next() async throws -> [UInt8]? {
        let chunk: [UInt8]?
        do {
            chunk = try await source.read()
        } catch {
            throw failure(for: error)
        }
        guard let chunk else { return nil }
        let total = received.withLock { count -> Int in
            count += chunk.count
            return count
        }
        if total > limit {
            source.cancel()
            throw tooLarge()
        }
        return chunk
    }

    private func tooLarge() -> HTTPError {
        Ambient.record(Event("http.response_too_large", level: .warning, label: label, fields: fields + [.init("limit", .int(limit))]))
        return .responseTooLarge(limit: limit, attempts: attempts)
    }

    private func failure(for error: any Error) -> any Error {
        if let error = error as? HTTPError { return error }
        if abandoned.withLock({ $0 }) { return CancellationError() }
        switch AttemptError(classifying: error) {
        case .cancelled:
            if CancellationCause.current == .deadline || Deadline.current?.hasPassed == true {
                return HTTPError.rejected(Rejection(.deadlineExceeded, label: label), attempts: attempts)
            }
            return CancellationError()
        case .tooLarge:
            return tooLarge()
        case .timedOut:
            return HTTPError.timedOut(attempt: attempts)
        case .transport(let code):
            return HTTPError.transport(code, attempts: attempts)
        case .status, .authentication:
            return HTTPError.transport(.unknown, attempts: attempts)
        }
    }
}

final class HostState: Sendable {
    let label: String
    let breaker: CircuitBreaker?
    let limiter: RateLimiter?
    let bulkhead: Bulkhead?

    init(label: String, breaker: CircuitBreaker?, limiter: RateLimiter?, bulkhead: Bulkhead?) {
        self.label = label
        self.breaker = breaker
        self.limiter = limiter
        self.bulkhead = bulkhead
    }
}

struct Credentials: Sendable {
    var generation = 0
    var headers = HTTPHeaders()
}

struct ReauthenticationFailure: Error, Sendable {
    var kind: String
}

struct HostTable {
    static let limit = 256

    private struct Entry {
        var state: HostState
        var leases: Int
    }

    private var hosts: [String: Entry] = [:]
    private var order: [String] = []

    var count: Int { hosts.count }

    func existing(_ key: String) -> HostState? { hosts[key]?.state }

    mutating func lease(_ key: String, orMake make: () -> HostState) -> HostState {
        let state = hosts[key]?.state ?? make()
        hosts[key] = Entry(state: state, leases: (hosts[key]?.leases ?? 0) + 1)
        if let index = order.lastIndex(of: key) { order.remove(at: index) }
        order.append(key)
        evict()
        return state
    }

    mutating func release(_ key: String) {
        hosts[key]?.leases -= 1
        evict()
    }

    private mutating func evict() {
        var index = 0
        while order.count > Self.limit, index < order.count {
            let key = order[index]
            if hosts[key]?.leases == 0 {
                hosts[key] = nil
                order.remove(at: index)
            } else {
                index += 1
            }
        }
    }
}

final class AttemptLog: Sendable {
    private struct State {
        var count = 0
        var sinceHop = 0
        var lastEnd: AnyClock.Instant?
        var lastReason = ""
    }

    private let state = Mutex(State())

    var count: Int { state.withLock { $0.count } }

    func begin(at now: AnyClock.Instant) -> (number: Int, retry: Bool, gap: Duration?, previous: String) {
        state.withLock { state in
            state.count += 1
            state.sinceHop += 1
            let retry = state.sinceHop > 1
            let gap = state.lastEnd.map { $0.duration(to: now) }
            return (state.count, retry, retry ? gap : nil, state.lastReason)
        }
    }

    func hop() {
        state.withLock { $0.sinceHop = 0 }
    }

    func end(at now: AnyClock.Instant, reason: String) {
        state.withLock { state in
            state.lastEnd = now
            state.lastReason = reason
        }
    }
}

final class RetryWatcher: Instrumentation {
    enum StopReason: Equatable {
        case budgetExhausted
        case deadlineSkip(wait: Duration)
    }

    private let inner: any Instrumentation
    private let label: String
    private let state = Mutex<StopReason?>(nil)

    init(forwardingTo inner: any Instrumentation, label: String) {
        self.inner = inner
        self.label = label
    }

    var stopReason: StopReason? { state.withLock { $0 } }

    func record(_ event: Event) {
        if event.label == label {
            switch event.name.rawValue {
            case "retry.budget_exhausted":
                state.withLock { $0 = .budgetExhausted }
            case "retry.deadline_skip":
                if case .duration(let delay)? = event["delay"] {
                    state.withLock { stopped in
                        switch stopped {
                        case .budgetExhausted?: break
                        case .deadlineSkip?, nil: stopped = .deadlineSkip(wait: delay)
                        }
                    }
                }
            default:
                break
            }
        }
        inner.record(event)
    }

    func isEnabled(_ level: Event.Level) -> Bool {
        inner.isEnabled(level)
    }
}

final class LedFlag: Sendable {
    private let led = Mutex(false)
    func mark() { led.withLock { $0 = true } }
    var value: Bool { led.withLock { $0 } }
}

struct FlightKey: Hashable, Sendable {
    var url: String
    var headers: [String]
    var attemptTimeout: Duration?
    var schedule: BoundedSchedule?
    var bypassBreaker: Bool
    var reauthenticate: Bool
    var authenticate: Bool

    init(_ request: HTTPRequest, ignoring ignored: [String], overrides: HTTPOverrides = .none) {
        url = request.url?.absoluteString ?? ""
        attemptTimeout = overrides.attemptTimeout
        schedule = overrides.schedule
        bypassBreaker = overrides.bypassBreaker
        reauthenticate = overrides.reauthenticate
        authenticate = overrides.authenticate
        let skipped = Set(ignored.map { $0.lowercased() })
        headers = request.headers.fields
            .map { (name: $0.name.lowercased(), value: $0.value) }
            .filter { !skipped.contains($0.name) }
            .map { "\($0.name)\u{0}\($0.value)" }
            .sorted()
    }
}

struct FlightFailure: Error, Sendable {
    var error: HTTPError
    var starterDeadline: AnyClock.Instant?
}

final class AuthenticationHop: Sendable {
    private struct State {
        var replayed = false
        var claimed = false
    }

    private let state = Mutex(State())

    func takeReplay() -> Bool {
        state.withLock { state in
            defer { state.replayed = true }
            return !state.replayed
        }
    }

    func claim() {
        state.withLock { $0.claimed = true }
    }

    var claimed: Bool { state.withLock { $0.claimed } }
}
