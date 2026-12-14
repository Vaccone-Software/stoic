@testable import Stoic
import Testing

func unexpected(_ message: String = "this operation must not run") {
    Issue.record(Comment(rawValue: message))
}

func outcome<P: Policy, R, F: Error>(
    of policy: P,
    _ operation: nonisolated(nonsending) () async throws(F) -> R
) async -> Result<R, PolicyError<F>> {
    do throws(PolicyError<F>) {
        return .success(try await policy.execute(operation))
    } catch {
        return .failure(error)
    }
}

func rejection<P: Policy, R, F: Error>(
    from policy: P,
    _ operation: nonisolated(nonsending) () async throws(F) -> R
) async -> Rejection? {
    switch await outcome(of: policy, operation) {
    case .success: nil
    case .failure(let error): error.rejection
    }
}

func waitUntil(_ message: @autoclosure () -> String = "the condition never became true", _ condition: () -> Bool) async {
    var spins = 0
    while !condition() {
        spins += 1
        if spins > 2_000_000 {
            Issue.record(Comment(rawValue: message()))
            return
        }
        await Task.yield()
    }
}

extension Event {
    func text(_ key: String) -> String? {
        if case .string(let value)? = self[key] { value } else { nil }
    }

    func number(_ key: String) -> Int? {
        if case .int(let value)? = self[key] { value } else { nil }
    }

    func duration(_ key: String) -> Duration? {
        if case .duration(let value)? = self[key] { value } else { nil }
    }

    func flag(_ key: String) -> Bool? {
        if case .bool(let value)? = self[key] { value } else { nil }
    }
}
