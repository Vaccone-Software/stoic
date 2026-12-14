/// Something that decides whether, and when, an operation may run, and runs
/// it: a circuit breaker, a rate limiter, a bulkhead, a retry.
///
/// Every policy runs the operation inline, on the caller's actor, so the
/// operation may capture anything, and throws ``PolicyError``: `.failed` with
/// the operation's own error, or `.rejected` when the policy refused to run
/// it. Because the type is the same everywhere, policies compose in a
/// ``Pipeline`` without nesting their errors.
public protocol Policy: Sendable {
    /// Runs `operation` under this policy.
    nonisolated(nonsending) func execute<R, Failure: Error>(
        _ operation: nonisolated(nonsending) () async throws(Failure) -> R
    ) async throws(PolicyError<Failure>) -> R
}

extension Rejection {
    static func refusedBeforeStart(label: String) -> Rejection? {
        if Task.isCancelled {
            return Rejection(CancellationCause.current == .deadline ? .deadlineExceeded : .cancelled, label: label)
        }
        if let deadline = Deadline.current, deadline.hasPassed {
            return Rejection(.deadlineExceeded, label: label)
        }
        return nil
    }

    func attributingDeadline() -> Rejection {
        guard reason == .cancelled, CancellationCause.current == .deadline else { return self }
        return Rejection(.deadlineExceeded, label: label, retryAfter: retryAfter)
    }
}

extension Error {
    var unwrappedForClassification: any Error {
        var current: any Error = self
        while true {
            if let report = current as? Report {
                current = report.root
            } else if let policy = current as? any RejectionCarrying {
                if let rejection = policy.carriedRejection { return rejection }
                guard let inner = policy.carriedFailure else { return current }
                current = inner
            } else if let concurrent = current as? any PrimaryFailureCarrying {
                current = concurrent.primaryFailure
            } else if let operation = current as? any OperationErrorCarrying,
                operation.carriedNothingExecuted || operation.carriedDefersToEnclosing
            {
                if let rejection = operation.carriedRejection { return rejection }
                guard let last = operation.carriedLast else { return current }
                current = last
            } else {
                return current
            }
        }
    }
}
