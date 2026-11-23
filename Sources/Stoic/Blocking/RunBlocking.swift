internal import Synchronization

/// Runs async work to its end from a thread that cannot await, under a
/// deadline, and stops waiting for it if the work cannot be started or does
/// not stop.
///
/// Some callers have a thread and no task: a Dispatch queue's block, a
/// delegate method that must answer before it returns, the launch path,
/// `main` running a command-line verb. Each needs an `async` answer, and the
/// hand-written bridge (a `DispatchSemaphore`, a task that signals it, a
/// mutex for the answer) is wrong in the same ways each time: it waits for
/// ever if the task never starts, because the cooperative pool has no thread
/// to give it (every one is blocked, maybe by callers like this one) or the
/// work waits for an actor whose thread is the one blocked; it drops the
/// caller's ambient context, so the work's events go nowhere; and it leaves
/// whatever it gives up on running, uncounted.
///
///     // A command-line verb, on the main thread.
///     let status = try runBlocking(timeout: .seconds(30), label: "editor.check") {
///         await EditorCheck.run()
///     }
///
/// **The work** runs in a task of its own, at `priority` (the calling
/// thread's own by default: a thread that waits at user-initiated priority
/// for work running below it waits behind everything in between), off the
/// caller's thread, with the caller's ambient context (clock, instrumentation,
/// executor preference) bound in it. It runs under
/// ``withDeadline(_:tolerance:label:fileID:line:operation:)`` for `timeout`
/// on the ambient clock, narrowed by any deadline the caller is under: at
/// the deadline it is cancelled, with cause ``CancellationCause/deadline``,
/// and what it then returns or throws is the answer, as for any deadline.
///
/// **The caller's thread** waits at most `timeout + backstop` of real time
/// (``BlockingClock``). The backstop is for work that cannot answer by its
/// deadline. When it passes, the thread throws `.rejected(.deadlineExceeded)`,
/// and what becomes of the work depends on whether it had begun:
///
/// - *Begun, and deaf to cancellation*: it is abandoned, as
///   ``abandoningAsyncAfter(_:label:limit:clock:fileID:line:operation:)``
///   abandons work. It is listed in ``AbandonedWork/current`` until it ends,
///   counted in an enclosing scope's `abandonedWork`, and reported
///   (`abandoned.started`, then `abandoned.completed`); its answer is dropped.
/// - *Not begun*, because the pool had no thread to give it: it never runs,
///   however long after the pool reaches it, so nothing is done for a caller
///   that was told it was not. Reported as `blocking.starved` at error level:
///   nothing in the process that needs a task is being served. Its task holds
///   its place under the label until the pool reaches it.
///
/// **Bounded.** When `limit` calls under `label` have been given up on and
/// have not ended, the label is wedged: a call is refused at once
/// (`.rejected(.abandonmentLimit)`, `abandoned.wedged`) rather than block its
/// thread for the backstop again, as the last ones did. Calls still being
/// waited for are not counted: each holds its caller's own thread.
///
/// **Cancellation.** A thread is not cancelled; a call made inside a task
/// (which should not happen: it blocks a thread of the pool for the whole
/// wait, and is reported as `blocking.in_task`) is refused before anything
/// starts if the task is already cancelled. A deadline that has passed
/// already refuses the call the same way.
///
/// The work must not need the calling thread: a `@MainActor` hop in work
/// called from the main thread waits for the thread that is waiting for it.
/// The call ends at its backstop, and the work goes on once the thread is free.
///
/// - Parameters:
///   - timeout: The work's deadline, on the ambient clock.
///   - label: Names the call in events and in ``AbandonedWork/current``.
///   - backstop: How long past the deadline the thread waits for work that
///     has not answered.
///   - limit: How many calls under `label` may be given up on and not ended
///     before the label refuses calls.
///   - priority: The work's priority; the calling thread's by default.
///   - clock: The real time the thread's wait is measured by.
///   - fileID: Where the call is, for its events.
///   - line: Where the call is, for its events.
///   - operation: The work.
/// - Throws: `.failed` with the work's error; `.rejected(.deadlineExceeded)`
///   when the backstop passed, or the deadline had passed before the call;
///   `.rejected(.cancelled)` when the calling task was cancelled before the
///   call; `.rejected(.abandonmentLimit)` when the label is wedged.
public func runBlocking<R: Sendable, Failure: Error>(
    timeout: Duration,
    label: String,
    backstop: Duration = .seconds(1),
    limit: Int = 2,
    priority: TaskPriority? = nil,
    clock: BlockingClock = .real,
    fileID: String = #fileID,
    line: UInt = #line,
    operation: @escaping @concurrent @Sendable () async throws(Failure) -> R
) throws(PolicyError<Failure>) -> R {
    precondition(limit >= 1, "runBlocking \(label): limit must be at least one")
    precondition(backstop >= .zero, "runBlocking \(label): the backstop cannot be negative")
    reportBlockingOnTask("runBlocking", label: label, fileID: fileID, line: line)
    let ambient = Ambient.current
    let deadline = Deadline.after(max(.zero, timeout), clock: ambient.clock).narrowedByCurrent
    let ledger = AbandonedWork.ledger

    if Task.isCancelled {
        throw .rejected(Rejection(cancellationReason(), label: label))
    }
    if deadline.hasPassed {
        throw .rejected(Rejection(.deadlineExceeded, label: label))
    }
    if ledger.abandonedCount(label: label) >= limit {
        ambient.instrumentation.record(Event("abandoned.wedged", level: .error, label: label, fields: [
            .init("limit", .int(limit)),
        ], fileID: fileID, line: line))
        throw .rejected(Rejection(.abandonmentLimit, label: label))
    }

    let id = ledger.admit(label: label)
    let answer = ThreadHandoff<Result<R, Failure>>()
    let turn = Turn()
    let cause = CancellationCauseBox()
    let instrumentation = ambient.instrumentation
    let started = ambient.clock.now
    let ambientClock = ambient.clock
    let watch = AbandonmentWatch.current
    let task = Task(executorPreference: ambient.taskExecutor, priority: priority) {
        // Never started late: a caller that has left was told it did not run.
        guard turn.begin() else {
            _ = ledger.finish(id)
            return
        }
        let result: Result<R, Failure> = await withAmbient({ $0 = ambient }) {
            await CancellationCauseBox.$current.withValue(cause) {
                do throws(Failure) {
                    return .success(try await withDeadline(deadline, label: label, fileID: fileID, line: line) {
                        () async throws(Failure) -> R in try await operation()
                    })
                } catch {
                    return .failure(error)
                }
            }
        }
        // Handed over before the ledger hears of it: a waiter that finds the
        // work finished in the ledger finds its answer here.
        answer.put(result)
        if let lateness = ledger.finish(id) {
            instrumentation.record(Event("abandoned.completed", level: .notice, label: label, fields: [
                .init("ran_for", .duration(started.duration(to: ambientClock.now))),
                .init("late_by", .duration(lateness)),
            ], fileID: fileID, line: line))
        }
    }

    let end = clock.now() + deadline.remaining + backstop
    if let result = answer.wait(until: end, on: clock) {
        ledger.forget(id)
        return try unwrap(result)
    }
    if turn.leave() {
        // Nothing to abandon: the work never runs. Its task is still queued,
        // and keeps its place under the label until the pool reaches it.
        _ = ledger.abandon(id, deadline: deadline.instant, clock: deadline.clock, watch: nil)
        task.cancel()
        instrumentation.record(Event("blocking.starved", level: .error, label: label, fields: [
            .init("timeout", .duration(timeout)),
            .init("backstop", .duration(backstop)),
            .init("outstanding", .int(ledger.outstanding(label: label))),
        ], fileID: fileID, line: line))
        throw .rejected(Rejection(.deadlineExceeded, label: label))
    }
    guard ledger.abandon(id, deadline: deadline.instant, clock: deadline.clock, watch: watch) else {
        // It finished as the wait ran out; its answer is in.
        if let result = answer.current { return try unwrap(result) }
        preconditionFailure("runBlocking \(label): work the ledger saw finish handed over no answer")
    }
    instrumentation.record(Event("abandoned.started", level: .warning, label: label, fields: [
        .init("reason", .string(Rejection.Reason.deadlineExceeded.rawValue), privacy: .public),
        .init("outstanding", .int(ledger.outstanding(label: label))),
    ], fileID: fileID, line: line))
    cause.record(.deadline)
    task.cancel()
    throw .rejected(Rejection(.deadlineExceeded, label: label))
}

private func unwrap<R, Failure: Error>(_ result: Result<R, Failure>) throws(PolicyError<Failure>) -> R {
    switch result {
    case .success(let value): return value
    case .failure(let failure): throw .failed(failure)
    }
}

/// Who came first: the pool, to begin the work, or the caller, to leave.
/// Exactly one of ``begin()`` and ``leave()`` answers `true`, once.
private final class Turn: Sendable {
    private let taken = Atomic(false)

    /// Takes the work's turn to run; `false` if the caller has left.
    func begin() -> Bool { take() }

    /// Leaves before the work began; `false` if it has.
    func leave() -> Bool { take() }

    private func take() -> Bool {
        taken.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged
    }
}
