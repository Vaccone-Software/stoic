@testable import Stoic
import StoicTesting
import Synchronization
import Testing

@Suite("Operation breakers")
struct OperationBreakerTests {
    static func breaker(_ backend: Backend) -> CircuitBreaker? {
        Ambient.current.backends.existing(backend)?.breaker
    }

    static func trip(_ operation: Backend.Operation) async {
        for _ in 0..<10 {
            _ = await withUrgency(.interactive) { await performing(operation, Script([.fail(Transient())])) }
        }
    }

    @Test(.failureMode("design/22", "the breaker is open and the call is interactive"))
    func anOpenBreakerFailsAnInteractiveCallAtOnce() async throws {
        let backend = Backend.remote("breaker.interactive")
        let fetch = backend.readOnly("fetch")
        let script = Script([.succeed])
        let run = try await simulated { context in
            await Self.trip(fetch)
            let opened = context.clock.now.offset
            let refused = await withUrgency(.interactive) { await performing(fetch, script) }
            return (refused, opened, context.clock.now.offset)
        }
        let (refused, opened, finished) = run.value
        let error = try #require(refused.error)
        #expect(error.stopName == "circuit_open")
        #expect(error.attempts == 0)
        #expect(error.outcome == .notExecuted)
        #expect(finished == opened)
        #expect(script.count == 0)
    }

    @Test(.failureMode("design/22", "the breaker is open and the call is background"))
    func aBackgroundCallWaitsOutAnOpenBreaker() async throws {
        let backend = Backend.remote("breaker.background")
        let fetch = backend.readOnly("fetch")
        let script = Script([.succeed])
        let run = try await simulated { context in
            await Self.trip(fetch)
            let retryAfter = Self.breaker(backend)!.snapshot.retryAfter!
            let opened = context.clock.now.offset
            let retries = context.events.events(named: "retry.attempt_failed").count
            let result = await withUrgency(.background) { await performing(fetch, script) }
            return (result, retryAfter, opened, context.events.events(named: "retry.attempt_failed").count - retries)
        }
        let (result, retryAfter, opened, retries) = run.value
        #expect(result.success == 1)
        let started = try #require(script.calls.first?.at) - opened
        #expect(started >= retryAfter)
        #expect(started <= retryAfter + retryAfter * 0.1)
        #expect(script.count == 1)
        #expect(retries == 0)
    }

    @Test func aBackgroundCallWaitsAtMostThreeTimes() async throws {
        let backend = Backend.remote("breaker.three-waits")
        let fetch = backend.readOnly("fetch")
        let script = Script([.succeed])
        let run = try await simulated { context in
            _ = await performing(fetch, Script([.succeed]))
            Self.breaker(backend)!.forceOpen()
            let start = context.clock.now.offset
            let result = await withUrgency(.background) { await performing(fetch, script) }
            return (result, context.clock.now.offset - start)
        }
        let error = try #require(run.value.0.error)
        #expect(error.stopName == "circuit_open")
        #expect(error.attempts == 0)
        #expect(run.value.1 == .seconds(180))
        #expect(script.count == 0)
    }

    @Test func aWaitThatWouldPassTheDeadlineIsNotTaken() async throws {
        let backend = Backend.remote("breaker.wait-past-deadline")
        let fetch = backend.readOnly("fetch")
        let run = try await simulated { context in
            await Self.trip(fetch)
            let start = context.clock.now.offset
            let result = await withUrgency(.background) {
                await withDeadline(.after(.seconds(5))) { await performing(fetch, Script([.succeed])) }
            }
            return (result, context.clock.now.offset - start)
        }
        #expect(run.value.0.error?.stopName == "circuit_open")
        #expect(run.value.1 == .zero)
    }

    @Test func aCallRefusedByAHalfOpenBreakerWaitsForTheProbesVerdict() async throws {
        let backend = Backend.remote("breaker.half-open")
        let fetch = backend.readOnly("fetch")
        let waiter = Script([.succeed])
        let run = try await simulated { context in
            await Self.trip(fetch)
            let retryAfter = Self.breaker(backend)!.snapshot.retryAfter!
            try? await Ambient.sleep(for: retryAfter)
            return await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    _ = await withUrgency(.interactive) { await performing(fetch, Script([.after(.seconds(2), .succeed)])) }
                }
                try? await Ambient.sleep(for: .seconds(1))
                let probeOut = context.clock.now.offset
                let result = await withUrgency(.utility) { await performing(fetch, waiter) }
                await group.waitForAll()
                return (result, probeOut)
            }
        }
        #expect(run.value.0.success == 1)
        #expect(waiter.calls.first?.at == run.value.1 + .seconds(1))
    }

    @Test(.failureMode("design/22", "a remote backend answers 404 (a permanent failure)"))
    func aPermanentFailureIsTheBackendAnswering() async throws {
        let backend = Backend.remote("breaker.permanent")
        let fetch = backend.readOnly("fetch")
        let run = try await simulated { _ in
            for _ in 0..<25 { _ = await performing(fetch, Script([.fail(Permanent())])) }
            return Self.breaker(backend)!.snapshot
        }
        #expect(run.value.state == .closed)
        #expect(run.value.calls == 25)
        #expect(run.value.failures == 0)
    }

    @Test(.failureMode("design/22", "a window full of slow .long calls"))
    func slowLongCallsDoNotOpenTheBreaker() async throws {
        let backend = Backend.remote("breaker.slow-long", capacity: 30)
        let download = backend.readOnly("download", length: .long)
        let run = try await simulated { _ in
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<25 {
                    group.addTask {
                        _ = await withUrgency(.interactive) { await performing(download, Script([.after(.seconds(20), .succeed)])) }
                    }
                }
            }
            return Self.breaker(backend)!.snapshot
        }
        #expect(run.value.state == .closed)
        #expect(run.value.calls == 25)
        #expect(run.value.slowCalls == 0)
    }

    @Test(.failureMode("design/22", "the device is offline (neverReachedBackend)"))
    func aFailureThatNeverReachedTheBackendIsNotRecorded() async throws {
        let backend = Backend.remote("breaker.offline")
        let fetch = backend.readOnly("fetch")
        let run = try await simulated { _ in
            for _ in 0..<15 { _ = await withUrgency(.interactive) { await performing(fetch, Script([.fail(Offline())])) } }
            return Self.breaker(backend)!.snapshot
        }
        #expect(run.value.state == .closed)
        #expect(run.value.calls == 0)
    }

    @Test(.failureMode("design/22", "an attempt fails with a failure the caller decided"))
    func aFailureTheCallerDecidedIsNotRecorded() async throws {
        let backend = Backend.remote("breaker.caller_decided")
        let fetch = backend.readOnly("fetch")
        let run = try await simulated { _ in
            for _ in 0..<15 { _ = await withUrgency(.interactive) { await performing(fetch, Script([.fail(EndedByCaller())])) } }
            return Self.breaker(backend)!.snapshot
        }
        #expect(run.value.state == .closed)
        #expect(run.value.calls == 0)
    }

    @Test func anAttemptTimeoutCountsAndTheCallsDeadlineDoesNot() async throws {
        let backend = Backend.remote("breaker.timeouts")
        let fetch = backend.readOnly("fetch")
        let run = try await simulated { _ in
            _ = await withUrgency(.interactive) { await performing(fetch, Script([.hang])) }
            let afterTimeouts = Self.breaker(backend)!.snapshot
            _ = await withUrgency(.interactive) {
                await withDeadline(.after(.seconds(1))) { await performing(fetch, Script([.hang])) }
            }
            return (afterTimeouts, Self.breaker(backend)!.snapshot)
        }
        #expect(run.value.0.calls == 2)
        #expect(run.value.0.failures == 2)
        #expect(run.value.1.calls == 2)
    }

    @Test(.failureMode("design/22", "a test opens a breaker"))
    func eachTestSeesItsOwnBreaker() async throws {
        let backend = Backend.remote("breaker.isolated")
        let fetch = backend.readOnly("fetch")
        let first = try await simulated { _ in
            await Self.trip(fetch)
            return Self.breaker(backend)!.state
        }
        #expect(first.value == .open)
        let clock = TestClock()
        let second = await withTestAmbient(clock: clock) {
            (Self.breaker(backend), await performing(fetch, Script([.succeed])), Self.breaker(backend)?.state)
        }
        #expect(second.0 == nil)
        #expect(second.1.success == 1)
        #expect(second.2 == .closed)
    }

    @Test func aSystemBackendsBreakerOpensBriefly() async throws {
        let backend = Backend.system("breaker.system")
        let call = backend.readOnly("call")
        let run = try await simulated { _ in
            for _ in 0..<10 {
                _ = await withUrgency(.interactive) { await performing(call, Script([.fail(Transient())])) }
            }
            return Self.breaker(backend)!.snapshot
        }
        #expect(run.value.state == .open)
        #expect(try #require(run.value.retryAfter) <= .seconds(1))
    }
}

struct EndedByCaller: Error, Retryable, CallerDecidedFailure, Equatable {
    var retryDecision: RetryDecision { .retry }
    var isCallerDecided: Bool { true }
}
