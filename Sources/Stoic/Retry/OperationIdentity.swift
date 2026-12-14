internal import Synchronization

final class OperationIdentity: Sendable {
    private struct Parent: Sendable {
        let identity: OperationIdentity
        let attempt: Int
        let ordinal: Int
        let derivation: Derivation
    }

    private enum Derivation: Sendable {
        case site
        case declared(backend: String, operation: String)
    }

    private struct Site: Hashable, Sendable {
        enum Place: Hashable, Sendable {
            case line(String, UInt)
            case declared(String, String)
        }

        let attempt: Int
        let place: Place
    }

    private struct State: Sendable {
        var key: IdempotencyKey?
        var keyRead = false
        var live: UInt64 = 0
        var settled: UInt64 = 0
        var borrowed: UInt64 = 0
        var ordinals: [Site: Int] = [:]
    }

    private let fileID: String
    private let line: UInt
    private let parent: Parent?
    let keyWasGiven: Bool
    private let state: Mutex<State>

    init(fileID: String, line: UInt) {
        self.fileID = fileID
        self.line = line
        self.parent = nil
        self.keyWasGiven = false
        self.state = Mutex(State())
    }

    init(key: IdempotencyKey, fileID: String, line: UInt) {
        self.fileID = fileID
        self.line = line
        self.parent = nil
        self.keyWasGiven = true
        self.state = Mutex(State(key: key))
    }

    private init(fileID: String, line: UInt, parent: Parent) {
        self.fileID = fileID
        self.line = line
        self.parent = parent
        self.keyWasGiven = false
        self.state = Mutex(State())
    }

    static func starting(fileID: String, line: UInt) -> OperationIdentity {
        guard let context = RetryContext.active, context.operation.isLive(attempt: context.attempt) else {
            return OperationIdentity(fileID: fileID, line: line)
        }
        let ordinal = context.operation.nextOrdinal(attempt: context.attempt, place: .line(fileID, line))
        return OperationIdentity(
            fileID: fileID, line: line,
            parent: Parent(identity: context.operation, attempt: context.attempt, ordinal: ordinal, derivation: .site)
        )
    }

    static func performing(backend: String, operation name: String, in context: RetryContext, fileID: String, line: UInt) -> OperationIdentity {
        let occurrence = context.operation.nextOrdinal(attempt: context.attempt, place: .declared(backend, name))
        return OperationIdentity(
            fileID: fileID, line: line,
            parent: Parent(
                identity: context.operation, attempt: context.attempt, ordinal: occurrence,
                derivation: .declared(backend: backend, operation: name)
            )
        )
    }

    var isSubOperation: Bool { parent != nil }

    var idempotencyKey: IdempotencyKey {
        key(markingRead: true)
    }

    var sentKey: IdempotencyKey? {
        if keyWasGiven { return key(markingRead: false) }
        return state.withLock { $0.keyRead ? $0.key : nil }
    }

    var keyWasRead: Bool {
        keyWasGiven || state.withLock { $0.keyRead }
    }

    private func key(markingRead: Bool) -> IdempotencyKey {
        state.withLock { state in
            if markingRead { state.keyRead = true }
            if let key = state.key { return key }
            let drawn: IdempotencyKey
            if let parent {
                let enclosing = parent.identity.idempotencyKey
                switch parent.derivation {
                case .site:
                    drawn = .derived(from: enclosing, fileID: fileID, line: line, ordinal: parent.ordinal)
                case .declared(let backend, let operation):
                    drawn = .derived(fromEnclosing: enclosing, backend: backend, operation: operation, occurrence: parent.ordinal)
                }
            } else {
                drawn = .random(fileID: fileID, line: line)
            }
            state.key = drawn
            return drawn
        }
    }

    nonisolated(nonsending) func running<R>(
        attempt number: Int,
        frame: PerformFrame? = RetryContext.active?.frame,
        _ body: nonisolated(nonsending) () async -> R
    ) async -> R {
        begin(attempt: number)
        defer { end(attempt: number) }
        return await RetryContext.$active.withValue(RetryContext(operation: self, attempt: number, frame: frame)) {
            await body()
        }
    }

    func begin(attempt number: Int) {
        state.withLock { state in
            state.live |= Self.bit(number)
            state.settled &= ~Self.bit(number)
            state.borrowed &= ~Self.bit(number)
        }
    }

    func end(attempt number: Int) {
        state.withLock { state in
            state.live &= ~Self.bit(number)
            if !state.ordinals.isEmpty {
                state.ordinals = state.ordinals.filter { $0.key.attempt != number }
            }
        }
    }

    func isLive(attempt number: Int) -> Bool {
        state.withLock { $0.live & Self.bit(number) != 0 }
    }

    func settle(attempt number: Int) {
        state.withLock { state in
            if state.live & Self.bit(number) != 0 { state.settled |= Self.bit(number) }
        }
    }

    func isSettled(attempt number: Int) -> Bool {
        state.withLock { $0.settled & Self.bit(number) != 0 }
    }

    func settleEnclosingAttempt() {
        guard let parent else { return }
        parent.identity.settle(attempt: parent.attempt)
    }

    func borrowSlot(attempt number: Int) -> Bool {
        state.withLock { state in
            guard state.borrowed & Self.bit(number) == 0 else { return false }
            state.borrowed |= Self.bit(number)
            return true
        }
    }

    func returnSlot(attempt number: Int) {
        state.withLock { $0.borrowed &= ~Self.bit(number) }
    }

    private func nextOrdinal(attempt: Int, place: Site.Place) -> Int {
        state.withLock { state in
            let site = Site(attempt: attempt, place: place)
            let ordinal = state.ordinals[site, default: 0]
            state.ordinals[site] = ordinal + 1
            return ordinal
        }
    }

    private static func bit(_ attempt: Int) -> UInt64 {
        1 << UInt64(attempt & 63)
    }
}

struct RetryContext: Sendable {
    let operation: OperationIdentity
    let attempt: Int
    let frame: PerformFrame?
    let task: Int?

    init(operation: OperationIdentity, attempt: Int, frame: PerformFrame?) {
        self.operation = operation
        self.attempt = attempt
        self.frame = frame
        self.task = Self.currentTask
    }

    func carried() -> RetryContext {
        RetryContext(operation: operation, attempt: attempt, frame: frame)
    }

    @TaskLocal static var active: RetryContext?

    var isLive: Bool {
        operation.isLive(attempt: attempt)
    }

    var isCurrentTask: Bool {
        task == Self.currentTask
    }

    static var isInsideAttempt: Bool {
        guard let active else { return false }
        return active.isLive
    }

    private static var currentTask: Int? {
        unsafe withUnsafeCurrentTask { task in unsafe task?.hashValue }
    }
}
