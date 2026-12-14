internal import Synchronization

/// One attempt of a retried operation.
public struct Attempt: Sendable, Hashable, CustomStringConvertible {
    /// 1 for the first attempt, 2 for the first retry, and so on.
    public let number: Int

    /// Time since the first attempt began.
    public let elapsed: Duration

    /// Whether this is a retry rather than the first attempt.
    public var isRetry: Bool { number > 1 }

    /// The idempotency key of the operation this attempt belongs to: the same
    /// on every attempt of one `retry`, and on every attempt of one `hedge`.
    /// Each run of `recur` is an operation of its own and has its own key.
    /// An operation started inside another's attempt (a library's `retry`
    /// called from the app's) derives its key from the enclosing one, so it
    /// too is the same on every attempt of the operation actually retried.
    ///
    /// Send it with any request that changes something, and a server that
    /// deduplicates can recognise a retry as the request it already handled.
    /// Because `retry` hands it to every attempt, the key cannot be drawn
    /// afresh per attempt by mistake (the bug `stoic.key-inside-retry`
    /// catches when the key is drawn by hand):
    ///
    ///     try await retry(.exponential(base: .seconds(1)).attempts(5)) { attempt in
    ///         try await payments.charge(order, idempotencyKey: attempt.idempotencyKey)
    ///     }
    ///
    /// The key is drawn from the ambient random source the first time any
    /// attempt reads it, as ``IdempotencyKey/random(fileID:line:)`` would draw
    /// it at the call site of the `retry`: an operation that never asks costs
    /// nothing, and under a seed the key is reproducible.
    public var idempotencyKey: IdempotencyKey { operation.idempotencyKey }

    let operation: OperationIdentity

    init(number: Int, elapsed: Duration, operation: OperationIdentity) {
        self.number = number
        self.elapsed = elapsed
        self.operation = operation
    }

    public var description: String { "attempt \(number) at +\(elapsed)" }

    /// Attempts are equal when their number and elapsed time are; the
    /// operation they belong to is identity, not value.
    public static func == (lhs: Attempt, rhs: Attempt) -> Bool {
        lhs.number == rhs.number && lhs.elapsed == rhs.elapsed
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(number)
        hasher.combine(elapsed)
    }
}

/// What to do after an attempt fails.
public enum RetryDecision: Sendable, Hashable {
    /// Try again after the schedule's delay.
    case retry
    /// Try again after this delay instead of the schedule's own — a server's
    /// `Retry-After`, say. The schedule still bounds the number of attempts,
    /// the budget and the deadline still apply, and the wait is capped at five
    /// minutes, come what may (design/02).
    case retryAfter(Duration)
    /// Do not try again: the failure is permanent.
    case stop
}

/// An error that knows whether retrying could help.
///
/// Conform your own error types so every retry classifies them the same way:
///
///     extension SyncError: Retryable {
///         var retryDecision: RetryDecision {
///             switch self {
///             case .offline, .serverBusy: .retry
///             case .rateLimited(let after): .retryAfter(after)
///             case .unauthorized, .invalidPayload: .stop
///             }
///         }
///     }
///
/// An error that proves the operation never reached the backend — no
/// connection was made, nothing was written — says so with
/// ``neverReachedBackend``. A declared operation that is not safe to repeat
/// is repeated only on such proof, its breaker does not count it, and its
/// outcome stays `.notExecuted` (design/22).
public protocol Retryable: Error {
    /// Whether, and when, another attempt could help.
    var retryDecision: RetryDecision { get }

    /// True when the failure proves the operation never reached the
    /// backend: no connection was made, nothing was written. Default
    /// `false`: claim it only when it is certain, because a
    /// `.notRepeatable` operation is repeated on its word.
    var neverReachedBackend: Bool { get }
}

extension Retryable {
    public var neverReachedBackend: Bool { false }
}

/// Decides, for each failure, whether a retry could help.
public struct RetryClassifier<Failure: Error>: Sendable {
    private enum Kind: Sendable {
        case standard
        case transientOnly
        case never
        case custom(@Sendable (Failure) -> RetryDecision)
    }

    private let kind: Kind

    /// A classifier from a closure.
    public init(_ decide: @escaping @Sendable (Failure) -> RetryDecision) {
        self.kind = .custom(decide)
    }

    private init(kind: Kind) {
        self.kind = kind
    }

    func decision(for failure: Failure, attemptTimedOut: Bool) -> RetryDecision {
        if containsDefect(failure) { return .stop }
        if attemptTimedOut { return .retry }
        if containsCancellation(failure) { return .stop }
        switch kind {
        case .standard: return standardDecision(for: failure) ?? .retry
        case .transientOnly: return standardDecision(for: failure) ?? .stop
        case .never: return .stop
        case .custom(let decide): return decide(failure)
        }
    }

    func unwrapping<F: Error>(to _: F.Type) -> RetryClassifier<F> where Failure == any Error {
        switch kind {
        case .standard: RetryClassifier<F>(kind: .standard)
        case .transientOnly: RetryClassifier<F>(kind: .transientOnly)
        case .never: RetryClassifier<F>(kind: .never)
        case .custom(let decide): RetryClassifier<F> { decide($0.unwrappedForClassification) }
        }
    }

    /// The default: retry unless the failure is known to be permanent.
    ///
    /// - A ``Defect`` stops (always, whatever the classifier).
    /// - A ``Retryable`` error decides for itself.
    /// - A ``Rejection`` (or a rejected ``PolicyError``) retries after its
    ///   `retryAfter` when it has one, and stops when retrying cannot help:
    ///   an exhausted budget, a shutdown, a wedged label.
    /// - `DecodingError` and `EncodingError` stop: the same bytes fail the
    ///   same way.
    /// - Anything else retries. The schedule is bounded, the budget caps the
    ///   load, and nested retries collapse to one attempt, so an unknown
    ///   error retried in vain costs a few bounded attempts, not an outage.
    public static var standard: RetryClassifier {
        RetryClassifier(kind: .standard)
    }

    /// Retry only what is known to be transient: ``Retryable`` errors that
    /// say so, rejections with a `retryAfter`, and attempts that timed out.
    public static var transientOnly: RetryClassifier {
        RetryClassifier(kind: .transientOnly)
    }

    /// Never retry.
    public static var never: RetryClassifier {
        RetryClassifier(kind: .never)
    }
}

package protocol BridgedClassification {
    var bridgedRetryable: (any Retryable)? { get }
}

func retryableView(of error: any Error) -> (any Retryable)? {
    if let retryable = error as? any Retryable { return retryable }
    guard type(of: error) is AnyClass else { return nil }
    return (error as? any BridgedClassification)?.bridgedRetryable
}

func standardDecision(for failure: any Error) -> RetryDecision? {
    let failure = failure.unwrappedForClassification
    if let retryable = retryableView(of: failure) { return retryable.retryDecision }
    switch failure {
    case let rejection as Rejection:
        return decision(for: rejection)
    case is DecodingError, is EncodingError:
        return .stop
    default:
        return nil
    }
}

func containsDefect(_ error: any Error) -> Bool {
    var pending: [any Error] = [error]
    while let current = pending.popLast() {
        if current.isDefect { return true }
        if let report = current as? Report {
            pending.append(report.root)
        } else if let operation = current as? any OperationErrorCarrying {
            if let last = operation.carriedLast { pending.append(last) }
        } else if let policy = current as? any RejectionCarrying, let inner = policy.carriedFailure {
            pending.append(inner)
        } else if let concurrent = current as? any PrimaryFailureCarrying {
            pending.append(contentsOf: concurrent.allFailures)
        }
    }
    return false
}

func containsCancellation(_ error: any Error) -> Bool {
    var current = error
    while true {
        if current.isCancellation { return true }
        if let report = current as? Report {
            current = report.root
            continue
        }
        if let operation = current as? any OperationErrorCarrying { return operation.carriedIsCancellation }
        if let rejection = current as? Rejection { return rejection.reason == .cancelled }
        if let policy = current as? any RejectionCarrying {
            if let rejection = policy.carriedRejection { return rejection.reason == .cancelled }
            if let inner = policy.carriedFailure {
                current = inner
                continue
            }
        }
        if let concurrent = current as? any PrimaryFailureCarrying {
            current = concurrent.primaryFailure
            continue
        }
        return false
    }
}

protocol PrimaryFailureCarrying {
    var primaryFailure: any Error { get }
    var allFailures: [any Error] { get }
}

extension ConcurrentFailure: PrimaryFailureCarrying {
    var primaryFailure: any Error { primary }
    var allFailures: [any Error] { failures.map { $0 } }
}

func decision(for rejection: Rejection) -> RetryDecision {
    switch rejection.reason {
    case .budgetExhausted, .shuttingDown, .abandonmentLimit, .cancelled:
        return .stop
    default:
        return rejection.retryAfter.map(RetryDecision.retryAfter) ?? .retry
    }
}

protocol RejectionCarrying {
    var carriedRejection: Rejection? { get }
    var carriedFailure: (any Error)? { get }
}

extension PolicyError: RejectionCarrying {
    var carriedRejection: Rejection? { rejection }
    var carriedFailure: (any Error)? { failure }
}

/// What a retry inside another retry's attempt does.
public enum RetryNesting: Sendable, Hashable {
    /// Make one attempt and leave retrying to the outer retry. The default:
    /// retrying at more than one layer multiplies load (three layers of
    /// three attempts is 27 attempts per request).
    case singleAttempt
    /// Retry independently of the outer retry. Use only when the layers
    /// retry different dependencies.
    case allow
}

/// Runs `operation`, retrying failures on `schedule`.
///
/// Before each retry, in order, `retry` stops and rethrows the last error if:
///
/// 1. the task running the retry was cancelled (a cancelled *attempt* — one
///    whose own timeout fired — is retried; a cancelled *caller* is not);
/// 2. this retry is nested inside another retry's attempt and `nesting` is
///    `.singleAttempt`;
/// 3. the classifier says `.stop` (a ``Defect`` always stops);
/// 4. the schedule is exhausted;
/// 5. the retry could not finish before ``Deadline/current`` — it would
///    start after the deadline, or start so close to it that an attempt as
///    long as the last one could not finish;
/// 6. the budget has no token to spend.
///
/// Otherwise it sleeps the schedule's delay (or the error's `retryAfter`)
/// on the ambient clock and tries again. The error thrown is always the last
/// attempt's error, unwrapped. Every decision is reported as an event.
///
/// The operation runs inline, on the caller's actor, and may capture
/// anything. To bound each attempt with a timeout, use
/// ``retry(_:attemptTimeout:budget:classify:nesting:clock:label:fileID:line:operation:)``.
public nonisolated(nonsending) func retry<R, Failure: Error>(
    _ schedule: BoundedSchedule,
    budget: RetryBudget = .perCallSite,
    classify: RetryClassifier<Failure> = .standard,
    nesting: RetryNesting = .singleAttempt,
    clock: AnyClock? = nil,
    label: String? = nil,
    fileID: String = #fileID,
    line: UInt = #line,
    operation: nonisolated(nonsending) (Attempt) async throws(Failure) -> R
) async throws(Failure) -> R {
    do throws(RetryStopped<Failure>) {
        return try await retryInline(
            schedule, budget: budget, classify: classify, nesting: nesting, clock: clock,
            label: label, fileID: fileID, line: line, operation: operation
        )
    } catch {
        throw error.lastError
    }
}

package nonisolated(nonsending) func retry<R, Failure: Error>(
    _ schedule: BoundedSchedule,
    idempotencyKey: IdempotencyKey,
    budget: RetryBudget = .perCallSite,
    classify: RetryClassifier<Failure> = .standard,
    label: String? = nil,
    fileID: String = #fileID,
    line: UInt = #line,
    operation: nonisolated(nonsending) (Attempt) async throws(Failure) -> R
) async throws(Failure) -> R {
    do throws(RetryStopped<Failure>) {
        return try await retryInline(
            schedule, budget: budget, classify: classify, nesting: .singleAttempt, clock: nil,
            label: label, fileID: fileID, line: line,
            identity: OperationIdentity(key: idempotencyKey, fileID: fileID, line: line), operation: operation
        )
    } catch {
        throw error.lastError
    }
}

nonisolated(nonsending) func retryInline<R, Failure: Error>(
    _ schedule: BoundedSchedule,
    budget: RetryBudget,
    classify: RetryClassifier<Failure>,
    nesting: RetryNesting,
    clock: AnyClock?,
    label: String?,
    fileID: String,
    line: UInt,
    identity: OperationIdentity? = nil,
    operation: nonisolated(nonsending) (Attempt) async throws(Failure) -> R
) async throws(RetryStopped<Failure>) -> R {
    return try await retryLoop(
        schedule, budget: budget, classify: classify, nesting: nesting, clock: clock,
        label: label, fileID: fileID, line: line, identity: identity
    ) { attempt in
        await FaultPoint.hit("retry.attempt")
        let result: Result<R, Failure> = await attempt.operation.running(attempt: attempt.number) {
            do throws(Failure) {
                return .success(try await operation(attempt))
            } catch {
                return .failure(error)
            }
        }
        return (result, false)
    }
}

/// Runs `operation`, retrying failures on `schedule`, with each attempt
/// bounded by `attemptTimeout`.
///
/// Each attempt runs under ``withTimeout(_:clock:tolerance:label:fileID:line:operation:)``:
/// when an attempt's timeout fires, the attempt is cancelled and awaited,
/// and its failure counts as transient whatever the classifier says
/// (a ``Defect`` still stops). The outer ``Deadline/current`` still bounds
/// everything. The closure runs in a child task, so, as with `Task {}`, it
/// must be `Sendable` and its result must be too; it inherits the caller's
/// actor.
public nonisolated(nonsending) func retry<R: Sendable, Failure: Error>(
    _ schedule: BoundedSchedule,
    attemptTimeout: Duration,
    budget: RetryBudget = .perCallSite,
    classify: RetryClassifier<Failure> = .standard,
    nesting: RetryNesting = .singleAttempt,
    clock: AnyClock? = nil,
    label: String? = nil,
    fileID: String = #fileID,
    line: UInt = #line,
    @_inheritActorContext operation: @escaping @Sendable @isolated(any) (Attempt) async throws(Failure) -> R
) async throws(Failure) -> R {
    do throws(RetryStopped<Failure>) {
        return try await retryLoop(
            schedule, budget: budget, classify: classify, nesting: nesting, clock: clock,
            label: label, fileID: fileID, line: line
        ) { attempt in
            let outcome = await attempt.operation.running(attempt: attempt.number) {
                await runWithDeadline(
                    .after(attemptTimeout, clock: clock),
                    tolerance: nil,
                    label: label.map { "\($0) attempt \(attempt.number)" },
                    fileID: fileID,
                    line: line
                ) { () async throws(Failure) -> R in
                    try await operation(attempt)
                }
            }
            return (outcome.result, outcome.expired)
        }
    } catch {
        throw error.lastError
    }
}

nonisolated(nonsending) func retryBoundingEachAttempt<R, Failure: Error>(
    _ schedule: BoundedSchedule,
    attemptTimeout: Duration,
    budget: RetryBudget,
    classify: RetryClassifier<Failure>,
    nesting: RetryNesting,
    label: String?,
    fileID: String,
    line: UInt,
    operation: nonisolated(nonsending) () async throws(Failure) -> R
) async throws(RetryStopped<Failure>) -> R {
    let isolation = #isolation
    return try await retryLoop(
        schedule, budget: budget, classify: classify, nesting: nesting, clock: nil,
        label: label, fileID: fileID, line: line
    ) { attempt in
        nonisolated(nonsending) func bounded(
            _ escapable: nonisolated(nonsending) @escaping () async throws(Failure) -> R
        ) async -> DeadlineOutcome<AttemptResult<R>, Failure> {
            await AttemptHandoff(escapable).runBounded(
                on: isolation, attempt: attempt, timeout: attemptTimeout,
                label: label.map { "\($0) attempt \(attempt.number)" }, fileID: fileID, line: line
            )
        }
        let outcome = await withoutActuallyEscaping(operation, do: bounded)
        return (outcome.result.map { $0.value }, outcome.expired)
    }
}

nonisolated(nonsending) func runAttemptHandingOff<R, Failure: Error>(
    under deadline: Deadline,
    enforced: Bool,
    reportsExpiry: Bool,
    shielded: Bool,
    label: String?,
    fileID: String,
    line: UInt,
    operation: nonisolated(nonsending) () async throws(Failure) -> R
) async -> (result: Result<R, Failure>, expired: Bool) {
    let isolation = #isolation
    nonisolated(nonsending) func bounded(
        _ escapable: nonisolated(nonsending) @escaping () async throws(Failure) -> R
    ) async -> DeadlineOutcome<AttemptResult<R>, Failure> {
        let handoff = AttemptHandoff(escapable)
        guard shielded else {
            return await handoff.runUnder(deadline, enforced: enforced, reportsExpiry: reportsExpiry, on: isolation, label: label, fileID: fileID, line: line)
        }
        let attempt = Task.stoic {
            await handoff.runUnder(deadline, enforced: enforced, reportsExpiry: reportsExpiry, on: isolation, label: label, fileID: fileID, line: line)
        }
        return await withTaskCancellationShield { await attempt.value }
    }
    let outcome = await withoutActuallyEscaping(operation, do: bounded)
    return (outcome.result.map { $0.value }, outcome.expired)
}

// stoic:allow(unchecked-sendable): a hand-off between two tasks, never shared: the child finishes before the parent reads it
private struct AttemptResult<R>: @unchecked Sendable {
    let value: R
}

// stoic:allow(unchecked-sendable): a hand-off to one child task that the caller awaits; used by one task at a time, on the caller's actor
private final class AttemptHandoff<R, Failure: Error>: @unchecked Sendable {
    private let operation: nonisolated(nonsending) () async throws(Failure) -> R

    init(_ operation: nonisolated(nonsending) @escaping () async throws(Failure) -> R) {
        self.operation = operation
    }

    func runBounded(
        on isolation: (any Actor)?,
        attempt: Attempt,
        timeout: Duration,
        label: String?,
        fileID: String,
        line: UInt
    ) async -> DeadlineOutcome<AttemptResult<R>, Failure> {
        await attempt.operation.running(attempt: attempt.number) {
            await runWithDeadline(.after(timeout, clock: nil), tolerance: nil, label: label, fileID: fileID, line: line) { () async throws(Failure) -> AttemptResult<R> in
                try await self.run(on: isolation)
            }
        }
    }

    func runUnder(
        _ deadline: Deadline,
        enforced: Bool,
        reportsExpiry: Bool,
        on isolation: (any Actor)?,
        label: String?,
        fileID: String,
        line: UInt
    ) async -> DeadlineOutcome<AttemptResult<R>, Failure> {
        await runWithDeadline(
            deadline, tolerance: nil, label: label, fileID: fileID, line: line,
            enforced: enforced, reportsEnforcedExpiry: reportsExpiry
        ) { () async throws(Failure) -> AttemptResult<R> in
            try await self.run(on: isolation)
        }
    }

    private func run(on isolation: isolated (any Actor)?) async throws(Failure) -> AttemptResult<R> {
        AttemptResult(value: try await operation())
    }
}

struct RetryStopped<Failure: Error>: Error {
    typealias Reason = RetryStopReason

    let reason: Reason
    let lastError: Failure

    init(_ reason: Reason, _ lastError: Failure) {
        self.reason = reason
        self.lastError = lastError
    }
}

enum RetryStopReason: Sendable {
    case cancelled
    case nested
    case permanent
    case exhausted
    case deadline(Duration)
    case budgetExhausted
    case breakerOpen
    case innerSettled
}

private let retryAfterCap = Duration.seconds(300)

struct RetryPacer {
    enum Pace {
        case wait(Duration, BudgetStorage.Token?)
        case stop(RetryStopReason)
    }

    let ambient: Ambient
    let clock: AnyClock
    let schedule: BoundedSchedule
    let storage: BudgetStorage?
    let label: String?
    let fileID: String
    let line: UInt
    let start: AnyClock.Instant
    private var stepper: Schedule.Stepper?

    init(
        ambient: Ambient, clock: AnyClock, schedule: BoundedSchedule, storage: BudgetStorage?,
        label: String?, fileID: String, line: UInt
    ) {
        self.ambient = ambient
        self.clock = clock
        self.schedule = schedule
        self.storage = storage
        self.label = label
        self.fileID = fileID
        self.line = line
        self.start = clock.now
    }

    func report(_ name: EventName, _ fields: [Event.Field], level: Event.Level = .info) {
        ambient.instrumentation.record(Event(name, level: level, label: label, fields: fields, fileID: fileID, line: line))
    }

    mutating func pace(
        attempt number: Int, decision: RetryDecision, error: any Error, common: [Event.Field],
        attemptDuration: Duration, timedOut: Bool, stretches: Bool = true, sparesReserve: Bool = false
    ) -> Pace {
        let now = clock.now
        if stepper == nil {
            stepper = schedule.makeStepper(random: ambient.random.generator(fileID: fileID, line: line))
        }
        guard let scheduled = stepper!.next(elapsed: start.duration(to: now)) else {
            report("retry.exhausted", common + [.init("elapsed", .duration(start.duration(to: now)))], level: .notice)
            return .stop(.exhausted)
        }
        var delay = scheduled
        var retryAfterCeiling: Duration?
        if case .retryAfter(let requested) = decision,
            let rejection = error.unwrappedForClassification as? Rejection, rejection.reason == .circuitOpen
        {
            if requested > scheduled {
                report("retry.breaker_open", common + [
                    .init("retry_after", .duration(requested)),
                    .init("scheduled", .duration(scheduled)),
                ], level: .notice)
                return .stop(.breakerOpen)
            }
            retryAfterCeiling = retryAfterCap
            delay = Self.jitteredUpward(requested, random: ambient.random, discriminator: UInt64(number), fileID: fileID, line: line)
        } else if case .retryAfter(let requested) = decision {
            if requested > retryAfterCap {
                report("retry.after_capped", common + [
                    .init("requested", .duration(requested)),
                    .init("cap", .duration(retryAfterCap)),
                ], level: .notice)
            }
            retryAfterCeiling = retryAfterCap
            delay = max(.zero, requested)
        }
        let factor = stretches ? ambient.conditions.current.backoffFactor : 1
        if let ceiling = retryAfterCeiling {
            if factor > 1 { delay = delay.saturatingMultiplied(by: factor) }
            delay = min(delay, ceiling)
        } else if factor > 1 {
            delay = delay.stretched(by: factor, cap: schedule.schedule.node.delayCap)
        }
        if let deadline = Deadline.current {
            let needed = delay.saturatingAdding(attemptDuration)
            if needed >= deadline.remaining {
                report("retry.deadline_skip", common + [
                    .init("delay", .duration(delay)),
                    .init("remaining", .duration(deadline.remaining)),
                ], level: .notice)
                return .stop(.deadline(delay))
            }
        }
        let token = storage?.withdraw(clock: clock, sparingReserve: sparesReserve)
        if storage != nil, token == nil {
            report("retry.budget_exhausted", common, level: .warning)
            return .stop(.budgetExhausted)
        }
        report("retry.attempt_failed", common + [
            .init("delay", .duration(delay)),
            .init("timed_out", .bool(timedOut)),
            .init("decision", .string(decision == .retry ? "retry" : "retry_after"), privacy: .public),
        ])
        return .wait(delay, token)
    }

    func backoff(_ delay: Duration, token: BudgetStorage.Token?, common: [Event.Field]) async -> Bool {
        do {
            try await clock.sleep(until: clock.now.advanced(by: delay), tolerance: nil)
        } catch _ {
            if let storage, let token { storage.refund(token) }
            report("retry.cancelled", common, level: .debug)
            return false
        }
        if Task.isCancelled {
            if let storage, let token { storage.refund(token) }
            report("retry.cancelled", common, level: .debug)
            return false
        }
        return true
    }

    static func jitteredUpward(
        _ duration: Duration, random: RandomSource, discriminator: UInt64, fileID: String, line: UInt
    ) -> Duration {
        var generator = random.generator(discriminator: discriminator, fileID: fileID, line: line)
        let fraction = Double(generator.next() >> 11) / Double(UInt64(1) << 53)
        let base = max(.zero, duration)
        return base.saturatingAdding(base.saturatingMultiplied(by: 0.1 * fraction))
    }
}

private nonisolated(nonsending) func retryLoop<R, Failure: Error>(
    _ schedule: BoundedSchedule,
    budget: RetryBudget,
    classify: RetryClassifier<Failure>,
    nesting: RetryNesting,
    clock explicitClock: AnyClock?,
    label: String?,
    fileID: String,
    line: UInt,
    identity: OperationIdentity? = nil,
    runAttempt: nonisolated(nonsending) (Attempt) async -> (result: Result<R, Failure>, timedOut: Bool)
) async throws(RetryStopped<Failure>) -> R {
    let ambient = Ambient.current
    let clock = explicitClock ?? ambient.clock
    let storage = budget.resolved(fileID: fileID, line: line, registry: ambient.budgets)
    let operation = identity ?? OperationIdentity.starting(fileID: fileID, line: line)
    let nested = operation.isSubOperation && nesting == .singleAttempt
    var pacer = RetryPacer(ambient: ambient, clock: clock, schedule: schedule, storage: storage, label: label, fileID: fileID, line: line)
    var number = 1

    storage?.deposit()

    while true {
        let attemptStart = clock.now
        let attempt = Attempt(number: number, elapsed: pacer.start.duration(to: attemptStart), operation: operation)
        let (result, timedOut) = await runAttempt(attempt)

        let error: Failure
        switch result {
        case .success(let value):
            if number > 1 {
                pacer.report("retry.succeeded", [.init("attempts", .int(number)), .init("elapsed", .duration(pacer.start.duration(to: clock.now)))])
            }
            return value
        case .failure(let failure):
            error = failure
        }

        let attemptDuration = attemptStart.duration(to: clock.now)
        let common: [Event.Field] = [.init("attempt", .int(number)), .init("error", .error(error))]

        if operation.isSettled(attempt: number) {
            operation.settleEnclosingAttempt()
            pacer.report("retry.stopped", common + [.init("reason", .string("inner_settled"), privacy: .public)])
            throw RetryStopped(.innerSettled, error)
        }
        if Task.isCancelled {
            pacer.report("retry.cancelled", common, level: .debug)
            throw RetryStopped(.cancelled, error)
        }
        if nested {
            pacer.report("retry.nested", common, level: .notice)
            throw RetryStopped(.nested, error)
        }
        let decision = classify.decision(for: error, attemptTimedOut: timedOut)
        if decision == .stop {
            let defect = containsDefect(error)
            pacer.report(defect ? "retry.defect" : "retry.permanent", common, level: defect ? .error : .info)
            throw RetryStopped(.permanent, error)
        }
        switch pacer.pace(attempt: number, decision: decision, error: error, common: common, attemptDuration: attemptDuration, timedOut: timedOut) {
        case .stop(let reason):
            throw RetryStopped(reason, error)
        case .wait(let delay, let token):
            guard await pacer.backoff(delay, token: token, common: common) else {
                throw RetryStopped(.cancelled, error)
            }
        }
        number += 1
    }
}

/// An unbounded retry does not compile; this overload exists only to say how
/// to fix it.
@available(*, unavailable, message: "retry needs a bounded schedule: end it with .attempts(n), e.g. .exponential(base: .seconds(1)).attempts(5)")
public func retry<R, Failure: Error>(
    _ schedule: Schedule,
    budget: RetryBudget = .perCallSite,
    classify: RetryClassifier<Failure> = .standard,
    operation: (Attempt) async throws(Failure) -> R
) async throws(Failure) -> R {
    fatalError("unavailable")
}
