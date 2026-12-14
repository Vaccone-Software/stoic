@testable import Stoic
import StoicTesting
import Testing

@Suite("SingleFlight: priority")
struct SingleFlightPriorityTests {
    static func priority(awaiting target: TaskPriority) async -> TaskPriority {
        var spins = 0
        while Task.currentPriority < target, spins < 2_000_000 {
            spins += 1
            await Task.yield()
        }
        return Task.currentPriority
    }

    static func cancellable<T: Sendable>(
        _ work: @escaping @Sendable () async throws -> T,
        onCancel: @escaping @Sendable () -> Void = {}
    ) async throws -> T {
        let worker = Task { try await work() }
        let slot = SendableBox<(continuation: CheckedContinuation<T, any Error>?, cancelled: Bool)>((nil, false))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = slot.mutate { state -> Bool in
                    if state.cancelled { return true }
                    state.continuation = continuation
                    return false
                }
                if cancelled { return continuation.resume(throwing: CancellationError()) }
                Task {
                    let result = await worker.result
                    slot.mutate { state in
                        defer { state.continuation = nil }
                        return state.continuation
                    }?.resume(with: result)
                }
            }
        } onCancel: {
            worker.cancel()
            onCancel()
            slot.mutate { state in
                state.cancelled = true
                defer { state.continuation = nil }
                return state.continuation
            }?.resume(throwing: CancellationError())
        }
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/03", "a higher-priority caller joins a single flight"))
    func aHigherPriorityJoinerEscalatesTheFlight() async throws {
        let flight = SingleFlight<String, TaskPriority, Never>(label: "priority")
        let started = AsyncGate()
        let gate = AsyncGate()
        let events = RecordingInstrumentation()
        let operation: @concurrent @Sendable () async -> TaskPriority = {
            started.open()
            await gate.wait()
            return await Self.priority(awaiting: .high)
        }
        let low = Task(priority: .medium) {
            try await withTestAmbient(clock: TestClock(), events: events) { try await flight.run("k", operation: operation) }
        }
        try await Self.cancellable { await started.wait() }
        let high = Task(priority: .high) {
            try await withTestAmbient(clock: TestClock(), events: events) { try await flight.run("k", operation: operation) }
        }
        #expect(await eventually { events.names.contains("singleflight.joined") })
        gate.open()
        let seen = try await Self.cancellable({ try await low.value }, onCancel: { low.cancel() })
        #expect(try await Self.cancellable({ try await high.value }, onCancel: { high.cancel() }) == seen,
                "both callers get the one result")
        #expect(seen >= .high, "the operation ran at \(seen.rawValue), not escalated to the joiner's priority")
    }

    @Test(.timeLimit(.minutes(1))) func escalatingAWaitingCallerEscalatesTheFlight() async throws {
        let flight = SingleFlight<String, TaskPriority, Never>(label: "priority")
        let started = AsyncGate()
        let gate = AsyncGate()
        let low = Task(priority: .medium) {
            try await flight.run("k") { () async -> TaskPriority in
                started.open()
                await gate.wait()
                return await Self.priority(awaiting: .high)
            }
        }
        try await Self.cancellable { await started.wait() }
        #expect(await eventually { flight.waiterCount(for: "k") == 1 })
        low.escalatePriority(to: .high)
        gate.open()
        let seen = try await Self.cancellable({ try await low.value }, onCancel: { low.cancel() })
        #expect(seen >= .high, "the operation ran at \(seen.rawValue)")
    }
}
