import Dispatch
import Foundation
@testable import Stoic
import StoicTesting
import Synchronization
import Testing

/// Runs `body` on a thread of its own, outside any task, the way a Dispatch
/// queue or `main` calls a blocking bridge, and returns what it returned.
func onAThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread { continuation.resume(returning: body()) }.start()
    }
}

/// A task executor that runs nothing until it is released: the cooperative
/// pool with no thread to give.
final class StalledExecutor: TaskExecutor, Sendable {
    private struct State {
        var held: [UnownedJob] = []
        var released = false
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "test.stalled-executor")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let runNow = state.withLock { state -> Bool in
            if state.released { return true }
            state.held.append(job)
            return false
        }
        if runNow { run(job) }
    }

    /// Runs every job held so far, and every job after at once.
    func release() {
        let held = state.withLock { state -> [UnownedJob] in
            state.released = true
            defer { state.held = [] }
            return state.held
        }
        for job in held { run(job) }
    }

    var heldCount: Int { state.withLock { $0.held.count } }

    private func run(_ job: UnownedJob) {
        let executor = unsafe asUnownedTaskExecutor()
        // unsafe: each job is run exactly once, on this executor, as the
        // runtime requires of every executor.
        queue.async { unsafe job.runSynchronously(on: executor) }
    }
}

@Suite("runBlocking", .serialized)
struct RunBlockingTests {
    enum Failure: Error, Equatable { case boom }

    static func uniqueLabel(_ base: String) -> String { AbandoningTests.uniqueLabel(base) }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/35", "the work finishes before its deadline"))
    func returnsTheAnswerWithTheCallersAmbientContext() async throws {
        let events = RecordingInstrumentation()
        let outcome = await onAThread { () -> (Result<Bool, PolicyError<Never>>, Result<Int, PolicyError<Failure>>) in
            withAmbient({ $0.instrumentation = events }) {
                let sawAmbient = Result { () throws(PolicyError<Never>) -> Bool in
                    try runBlocking(timeout: .seconds(30), label: "test.ambient") {
                        (Ambient.current.instrumentation as? RecordingInstrumentation) === events
                    }
                }
                let failed = Result { () throws(PolicyError<Failure>) -> Int in
                    try runBlocking(timeout: .seconds(30), label: "test.ambient") { () async throws(Failure) -> Int in
                        throw .boom
                    }
                }
                return (sawAmbient, failed)
            }
        }
        #expect(try outcome.0.get() == true)
        guard case .failure(.failed(.boom)) = outcome.1 else {
            Issue.record("expected the work's own error, as .failed: \(outcome.1)")
            return
        }
        #expect(events.events(named: "blocking.in_task").isEmpty, "a thread outside any task is what it is for")
        #expect(events.events(named: "abandoned.started").isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/35", "the work's deadline passes and it honours cancellation"))
    func theDeadlineCancelsTheWorkWithCauseDeadline() async throws {
        let clock = TestClock()
        let label = Self.uniqueLabel("test.cooperative")
        let caller = Task {
            await onAThread {
                withAmbient({ $0.clock = clock.erased }) {
                    Result { () throws(PolicyError<Never>) -> String in
                        try runBlocking(timeout: .seconds(2), label: label) {
                            do {
                                try await Ambient.sleep(for: .seconds(60))
                                return "slept"
                            } catch {
                                return "cancelled by \(CancellationCause.current.map { "\($0)" } ?? "nothing")"
                            }
                        }
                    }
                }
            }
        }
        await clock.waitForSleepers(count: 2)   // the deadline's timer, and the work's sleep
        await clock.advance(by: .seconds(2))
        let answer = try await caller.value.get()
        #expect(answer == "cancelled by deadline")
        #expect(!AbandonedWork.current.contains { $0.label == label })
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/35", "the pool never starts the work"))
    func aPoolThatNeverStartsTheWorkCostsTheThreadTheBackstopAndTheWorkNeverRuns() async {
        let events = RecordingInstrumentation()
        let clock = TestClock()
        let stalled = StalledExecutor()
        let time = TestBlockingClock()
        let label = Self.uniqueLabel("test.starved")
        let ran = SendableBox(false)
        let outcome = await onAThread {
            withAmbient({ $0.instrumentation = events; $0.taskExecutor = stalled; $0.clock = clock.erased }) {
                Result { () throws(PolicyError<Never>) -> Int in
                    try runBlocking(timeout: .seconds(2), label: label, backstop: .seconds(1), clock: time.blockingClock) {
                        ran.mutate { $0 = true }
                        return 1
                    }
                }
            }
        }
        guard case .failure(let error) = outcome else {
            Issue.record("expected the wait to end without an answer")
            return
        }
        #expect(error.rejection?.reason == .deadlineExceeded)
        #expect(time.elapsed == .seconds(3), "the deadline plus the backstop, and no more")
        #expect(events.events(named: "blocking.starved").count == 1)
        #expect(events.events(named: "abandoned.started").isEmpty, "work that never runs is not abandoned")
        #expect(AbandonedWork.current.contains { $0.label == label }, "its task keeps the label's place")
        #expect(stalled.heldCount == 1)

        // The pool comes back: the caller was told the work did not run, so it does not.
        stalled.release()
        #expect(await eventually { !AbandonedWork.current.contains { $0.label == label } })
        #expect(!ran.value)
        #expect(events.events(named: "abandoned.completed").isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/35", "the work ignores cancellation past the backstop"))
    func workDeafToCancellationIsAbandonedNotStarved() async {
        let events = RecordingInstrumentation()
        let ambientClock = TestClock()
        let began = SendableBox(false)
        let cause = SendableBox<CancellationCause?>(nil)
        let finish = TestGate()
        let label = Self.uniqueLabel("test.deaf")
        let fake = TestBlockingClock()
        // Made-up time that moves only once the work has begun, so the thread
        // gives up on work that is running, not on work not yet started.
        let clock = BlockingClock(now: { fake.elapsed }, pause: { duration in
            while !began.value { usleep(1000) }   // bounded by the test's time limit
            fake.advance(by: duration)
        })
        let outcome = await onAThread {
            withAmbient({ $0.instrumentation = events; $0.clock = ambientClock.erased }) {
                Result { () throws(PolicyError<Never>) -> Int in
                    try runBlocking(timeout: .seconds(1), label: label, clock: clock) {
                        began.mutate { $0 = true }
                        await finish.wait()   // ignores cancellation
                        cause.mutate { $0 = CancellationCause.current }
                        return 1
                    }
                }
            }
        }
        guard case .failure(let error) = outcome else {
            Issue.record("expected the work to be abandoned")
            return
        }
        #expect(error.rejection?.reason == .deadlineExceeded)
        #expect(events.names.contains("abandoned.started"))
        #expect(events.events(named: "blocking.starved").isEmpty, "it started; it did not stop")
        #expect(AbandonedWork.current.contains { $0.label == label })

        finish.open()
        #expect(await eventually { events.names.contains("abandoned.completed") })
        #expect(await eventually { !AbandonedWork.current.contains { $0.label == label } })
        #expect(cause.value == .deadline, "it was told, in case it looked")
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/35", "a label has `limit` blocking calls given up on and not ended"))
    func aWedgedLabelRefusesAtOnce() async {
        let events = RecordingInstrumentation()
        let clock = TestClock()
        let stalled = StalledExecutor()
        let time = TestBlockingClock()
        let label = Self.uniqueLabel("test.wedged")
        let (first, second, elapsedBetween) = await onAThread {
            withAmbient({ $0.instrumentation = events; $0.taskExecutor = stalled; $0.clock = clock.erased }) {
                let first = Result { () throws(PolicyError<Never>) -> Int in
                    try runBlocking(timeout: .seconds(1), label: label, limit: 1, clock: time.blockingClock) { 1 }
                }
                let before = time.elapsed
                let second = Result { () throws(PolicyError<Never>) -> Int in
                    try runBlocking(timeout: .seconds(1), label: label, limit: 1, clock: time.blockingClock) { 2 }
                }
                return (first, second, time.elapsed - before)
            }
        }
        guard case .failure(let abandoned) = first, case .failure(let refused) = second else {
            Issue.record("expected the first to be given up on and the second refused")
            stalled.release()
            return
        }
        #expect(abandoned.rejection?.reason == .deadlineExceeded)
        #expect(refused.rejection?.reason == .abandonmentLimit)
        #expect(elapsedBetween == .zero, "refused without waiting")
        #expect(events.events(named: "abandoned.wedged").count == 1)
        #expect(stalled.heldCount == 1, "the refused call started nothing")
        stalled.release()
        #expect(await eventually { !AbandonedWork.current.contains { $0.label == label } })
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/35", "a blocking call is made from a task already cancelled"))
    func aCancelledTaskIsRefusedBeforeAnythingStarts() async {
        let ran = SendableBox(false)
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return Result { () throws(PolicyError<Never>) -> Int in
                try runBlocking(timeout: .seconds(5), label: "test.cancelled") {
                    ran.mutate { $0 = true }
                    return 1
                }
            }
        }
        task.cancel()
        guard case .failure(let error) = await task.value else {
            Issue.record("expected a refusal")
            return
        }
        #expect(error.isCancellation)
        #expect(await holdsThroughout { !ran.value })
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/35", "the deadline has passed before runBlocking is called"))
    func aPassedDeadlineIsRefusedBeforeAnythingStarts() async {
        let ran = SendableBox(false)
        let outcome = await onAThread {
            Result { () throws(PolicyError<Never>) -> Int in
                try runBlocking(timeout: .zero, label: "test.late") {
                    ran.mutate { $0 = true }
                    return 1
                }
            }
        }
        guard case .failure(let error) = outcome else {
            Issue.record("expected a refusal")
            return
        }
        #expect(error.rejection?.reason == .deadlineExceeded)
        #expect(await holdsThroughout { !ran.value })
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/35", "a blocking call is made on a thread of the cooperative pool"))
    func aCallOnAPoolThreadIsReported() async throws {
        let events = RecordingInstrumentation()
        let answer = try await withAmbient({ $0.instrumentation = events }) { () async throws(PolicyError<Never>) -> Int in
            try runBlocking(timeout: .seconds(30), label: "test.on-pool") { 7 }
        }
        #expect(answer == 7)
        let reported = events.events(named: "blocking.in_task")
        #expect(reported.count == 1)
        #expect(reported.first?.label == "test.on-pool")
    }

    /// `main` running a command-line verb: the main thread is not the pool's.
    @Test(.timeLimit(.minutes(1))) @MainActor
    func theMainThreadMayWaitAndIsNotReported() throws {
        let events = RecordingInstrumentation()
        let answer = try withAmbient({ $0.instrumentation = events }) { () throws(PolicyError<Never>) -> Int in
            try runBlocking(timeout: .seconds(30), label: "test.main") { 7 }
        }
        #expect(answer == 7)
        #expect(events.events(named: "blocking.in_task").isEmpty)
    }

    /// The work of one thread, given the deadline of the caller above it.
    @Test(.timeLimit(.minutes(1)))
    func anEnclosingDeadlineNarrowsTheTimeout() async {
        let clock = TestClock()
        let stalled = StalledExecutor()
        let time = TestBlockingClock()
        let outcome = await onAThread {
            withAmbient({ $0.clock = clock.erased; $0.taskExecutor = stalled; $0.instrumentation = NoInstrumentation() }) {
                Deadline.$stored.withValue(.after(.seconds(1), clock: clock.erased)) {
                    Result { () throws(PolicyError<Never>) -> Int in
                        try runBlocking(timeout: .seconds(60), label: Self.uniqueLabel("test.narrowed"), backstop: .zero,
                                        clock: time.blockingClock) { 1 }
                    }
                }
            }
        }
        stalled.release()
        guard case .failure(let error) = outcome else {
            Issue.record("expected the enclosing deadline to end the wait")
            return
        }
        #expect(error.rejection?.reason == .deadlineExceeded)
        #expect(time.elapsed == .seconds(1))
    }
}
