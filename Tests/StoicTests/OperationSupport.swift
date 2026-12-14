@testable import Stoic
import StoicTesting
import Synchronization
import Testing

struct Transient: Error, Retryable, Equatable {
    var retryDecision: RetryDecision { .retry }
}

struct Permanent: Error, Retryable, Equatable {
    var retryDecision: RetryDecision { .stop }
}

struct Offline: Error, Retryable, Equatable {
    var retryDecision: RetryDecision { .retry }
    var neverReachedBackend: Bool { true }
}

struct Unclassified: Error, Equatable {}

struct Broken: Defect, Equatable {}

enum Step: Sendable {
    case succeed
    case fail(any Error & Sendable)
    indirect case after(Duration, Step)
    case hang
}

final class Script: Sendable {
    struct Call: Sendable {
        let attempt: Int
        let key: IdempotencyKey?
        let at: Duration
        let urgency: Urgency
    }

    private let steps: Mutex<[Step]>
    private let recorded = Mutex<[Call]>([])
    private let readsKey: Bool

    init(_ steps: [Step], readsKey: Bool = true) {
        self.steps = Mutex(steps)
        self.readsKey = readsKey
    }

    var calls: [Call] { recorded.withLock { $0 } }
    var count: Int { recorded.withLock { $0.count } }
    var keys: [IdempotencyKey] { calls.compactMap(\.key) }

    func call(_ attempt: Attempt) async throws -> Int {
        let at = Ambient.current.clock.now.offset
        recorded.withLock {
            $0.append(Call(attempt: attempt.number, key: readsKey ? attempt.idempotencyKey : nil, at: at, urgency: Urgency.current))
        }
        let step = steps.withLock { steps -> Step in
            steps.count > 1 ? steps.removeFirst() : steps[0]
        }
        return try await run(step, attempt: attempt.number)
    }

    private func run(_ step: Step, attempt: Int) async throws -> Int {
        switch step {
        case .succeed:
            return attempt
        case .fail(let error):
            throw error
        case .after(let delay, let next):
            try await Ambient.sleep(for: delay)
            return try await run(next, attempt: attempt)
        case .hang:
            try await Ambient.sleep(for: .seconds(1_000_000))
            return attempt
        }
    }
}

func performing(
    _ operation: Backend.Operation,
    _ script: Script,
    key: IdempotencyKey? = nil
) async -> Result<Int, OperationError<any Error>> {
    do throws(OperationError<any Error>) {
        return .success(try await operation.perform(idempotencyKey: key) { attempt throws(any Error) in
            try await script.call(attempt)
        })
    } catch {
        return .failure(error)
    }
}

extension Result {
    var success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }
}

extension OperationError {
    var stopName: String {
        switch stop {
        case .failed: "failed"
        case .rejected(let rejection): rejection.reason.rawValue
        case .cancelled: "cancelled"
        }
    }
}

func simulated<R: Sendable>(
    seed: UInt64 = 1,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ body: @escaping @Sendable (SimulationContext) async throws -> R
) async throws -> Simulated<R> {
    try await simulate(seed: seed, faults: .none, schedule: .uniform, sourceLocation: sourceLocation, body)
}
