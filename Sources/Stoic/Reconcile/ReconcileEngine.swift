internal import Synchronization

enum ReconcileEngine<Key: Hashable & Comparable & Sendable>: Sendable {
    case keyed(KeyedEngine<Key>)
    case job(JobEngine<Key>)

    func nextChange() async -> Moment? {
        switch self {
        case .keyed(let keyed): await keyed.nextChange()
        case .job(let job): await job.nextDue?()
        }
    }
}

struct JobEngine<Key: Hashable & Sendable>: Sendable {
    let pass: @Sendable (ReconcileRequest<Key>) async throws -> ReconcileOutcome<Key>
    let nextDue: (@Sendable () async -> Moment?)?
}

enum CorrectionOutcome: Sendable {
    case applied
    case failed(any Error, outcome: String)
    case cancelled
}

struct PlannedCorrection<Key: Hashable & Sendable>: Sendable {
    let key: Key
    let kind: CorrectionKind
    let position: Int
    let apply: @Sendable (IdempotencyKey, Deadline) async -> CorrectionOutcome
}

struct KeyedReading<Key: Hashable & Sendable>: Sendable {
    let planned: [PlannedCorrection<Key>]
    let truthCount: Int
    let derivedKeys: Set<Key>
    let outsideScope: [(side: ReconcileSide, keys: Int)]
}

enum KeyedReadResult<Key: Hashable & Sendable>: Sendable {
    case read(KeyedReading<Key>)
    case unreadable(ReconcileSide, any Error)
    case cancelled
}

struct KeyedEngine<Key: Hashable & Comparable & Sendable>: Sendable {
    let read: @Sendable (ReconcileScope<Key>, Deadline) async -> KeyedReadResult<Key>
    let nextChange: @Sendable () async -> Moment?

    init<R: Reconciliation>(_ reconciliation: R, faults: ReconcilerFaults) where R.Key == Key {
        nextChange = { await reconciliation.nextChange() }
        read = { scope, deadline in
            await FaultPoint.hit("reconciler.read")
            var desired: [Key: R.Desired]
            switch await Self.perform(R.readsTruth, within: deadline, { attempt throws(R.Failure) in
                try await reconciliation.desired(scope, attempt: attempt)
            }) {
            case .success(let read):
                desired = read
            case .failure(let error):
                if Task.isCancelled || error.isCancellation { return .cancelled }
                guard faults.contains(.removesOnFailedTruthRead) else { return .unreadable(.truth, error) }
                desired = [:]
            }
            await FaultPoint.hit("reconciler.read")
            var actual: [Key: R.Actual]
            switch await Self.perform(R.readsDerived, within: deadline, { attempt throws(R.Failure) in
                try await reconciliation.actual(scope, attempt: attempt)
            }) {
            case .success(let read):
                actual = read
            case .failure(let error):
                if Task.isCancelled || error.isCancellation { return .cancelled }
                return .unreadable(.derived, error)
            }
            var outside: [(side: ReconcileSide, keys: Int)] = []
            if case .keys(let keys) = scope {
                let truthBefore = desired.count
                desired = desired.filter { keys.contains($0.key) }
                let derivedBefore = actual.count
                actual = actual.filter { keys.contains($0.key) }
                outside = [(.truth, truthBefore - desired.count), (.derived, derivedBefore - actual.count)]
            }
            let plan = ReconcilePlan(desired: desired, actual: actual, using: reconciliation)
            let planned = plan.corrections.enumerated().map { position, correction in
                PlannedCorrection(key: correction.key, kind: correction.kind, position: position) { key, deadline in
                    await Self.correct(correction, with: reconciliation, key: key, within: deadline)
                }
            }
            return .read(KeyedReading(planned: planned, truthCount: desired.count, derivedKeys: Set(actual.keys), outsideScope: outside))
        }
    }

    private static func perform<Value: Sendable, Failure: Error>(
        _ operation: Backend.Operation, within pass: Deadline, key: IdempotencyKey? = nil,
        _ body: @escaping @Sendable (Attempt) async throws(Failure) -> Value
    ) async -> Result<Value, OperationError<Failure>> {
        let own = Deadline.after(operation.policy(at: Urgency.current).deadline, clock: pass.clock)
        return await withDeadline(own.earlier(pass)) { () async -> Result<Value, OperationError<Failure>> in
            do throws(OperationError<Failure>) {
                return .success(try await operation.perform(idempotencyKey: key) { attempt throws(Failure) in try await body(attempt) })
            } catch {
                return .failure(error)
            }
        }
    }

    private static func correct<R: Reconciliation>(
        _ correction: Correction<R.Key, R.Desired, R.Actual>, with reconciliation: R, key: IdempotencyKey, within pass: Deadline
    ) async -> CorrectionOutcome {
        switch await perform(R.corrects, within: pass, key: key, { attempt throws(R.Failure) in
            try await reconciliation.correct(correction, attempt: attempt)
        }) {
        case .success:
            return .applied
        case .failure(let error):
            return error.isCancellation ? .cancelled : .failed(error, outcome: error.outcome.description)
        }
    }

    func correct(
        _ planned: [PlannedCorrection<Key>], passKey: IdempotencyKey, concurrency: Int, deadline: Deadline
    ) async -> [Int: CorrectionOutcome] {
        guard !planned.isEmpty else { return [:] }
        let outcomes = Mutex<[Int: CorrectionOutcome]>([:])
        do throws(Rejection) {
            _ = try await withDeadline(deadline) { () async throws(Rejection) -> [Result<Void, Never>] in
                try await mapConcurrentResults(planned, limit: concurrency, label: "reconciler.corrections") { correction in
                    await FaultPoint.hit("reconciler.correct")
                    let outcome = await correction.apply(.reconciliation(pass: passKey, position: correction.position), deadline)
                    outcomes.withLock { $0[correction.position] = outcome }
                }
            }
        } catch {
            return outcomes.withLock { $0 }
        }
        return outcomes.withLock { $0 }
    }
}
