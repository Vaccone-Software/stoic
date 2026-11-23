# 35 · Blocking bridges

Most of an app is async, and some of its callers are not: a Dispatch queue's
block, a delegate method that must answer before it returns, the launch
path, `main` running a command-line verb. They need an async answer, or need
to wait for something nothing will announce, on a thread that cannot await.
By hand that is a `DispatchSemaphore`, a task that signals it and a mutex
for the answer, or a `while` with `usleep` and `Date()`: written again at
each place, and wrong the same ways each time. `runBlocking` and
`pollUntil` are those two waits once, with an end each can name.

## The ideal scenario

> `lodestar editor check` runs on the main thread and asks the models
> service, async, whether it can evaluate. On a loaded Mac every thread of
> the cooperative pool is blocked by something else, and the task that would
> ask is never started. The verb does not hang: thirty seconds and a backstop
> later it prints that the check could not run, and the log says the pool
> was starved, not that the service was slow. When the pool comes back, the
> check its caller gave up on does not run.

```swift
let status = try runBlocking(timeout: .seconds(30), label: "editor.check") {
    await EditorCheck.run()
}
```

> At launch, a second copy finds the first copy's control socket still
> answering. It waits up to two seconds for it to stop, asking every 50 ms
> and once more at the end, and takes the path, or says it could not.

```swift
guard pollUntil(timeout: .seconds(2), every: .milliseconds(50), { !isListening(at: path) }) else { … }
```

## Origin

- **Lodestar**, the pilot, wrote the first bridge six times
  (`Programs.runBlocking`, `FileSense.Handoff` with a backstop past the read's
  deadline, `ModelsClient.Mailbox`, `ReleaseRecords.diagnosis`, the `editor
check` verb, `MLXGate.acquireBlocking`) and the second three times
  (`ControlSocket.claim`, `SingleInstance`'s takeover with a clock seam,
  `EditorAX.settles`). Each copy chose its own priority, its own backstop or
  none, and its own way to lose the ambient context.
- **Kotlin's `runBlocking`**, which bridges the same gap and is documented
  as "not to be used from a coroutine": here that misuse is a lint finding
  and an event.
- **StoicSettings' blocking lock** (design/18), which first stated why a
  blocked thread measures real time and not the ambient clock, in a seam of
  its own that is now `BlockingClock`.

## API

```swift
public struct BlockingClock: Sendable {                  // real time for a blocked thread
    public var now: @Sendable () -> Duration
    public var pause: @Sendable (Duration) -> Void
    public init(now:pause:)
    public static let real: BlockingClock                // the continuous clock
}

public func runBlocking<R: Sendable, Failure: Error>(
    timeout: Duration, label: String,
    backstop: Duration = .seconds(1), limit: Int = 2,
    priority: TaskPriority? = nil, clock: BlockingClock = .real,
    operation: @escaping @concurrent @Sendable () async throws(Failure) -> R
) throws(PolicyError<Failure>) -> R

public func pollUntil<Failure: Error>(
    timeout: Duration, every interval: Duration, clock: BlockingClock = .real,
    _ condition: () throws(Failure) -> Bool
) throws(Failure) -> Bool

// StoicTesting
public final class TestBlockingClock: Sendable {         // a pause moves made-up time, at once
    public var blockingClock: BlockingClock
    public var elapsed: Duration; public var pauses: [Duration]
    public func advance(by: Duration)
}
```

`RevocableLock.acquireBlocking(as:timeout:clock:)` (design/03) is the third
blocking wait, and keeps the same rules.

## Semantics

**Two clocks, each for what it can measure.** The work runs on the ambient
clock, so a test drives its deadline with a `TestClock`. The thread's wait is
measured in real time by a `BlockingClock`, because a test clock does not
advance while the thread that would wait on it is blocked: a thread waiting
for a virtual deadline nothing advances waits for ever. The real clock is the
continuous one, which neither jumps with the wall clock nor stops while the
Mac sleeps; a thread parked on a Dispatch semaphore wakes at least once a
second to read it, since Dispatch counts uptime. A test passes its own
`BlockingClock` (`TestBlockingClock`), and a five-second wait costs nothing.

**runBlocking: the work.** It runs in a task of its own, off the calling
thread, at `priority` (the thread's own by default: a thread waiting at
user-initiated priority for work below it waits behind everything between),
with the caller's ambient context bound in it (clock, instrumentation,
executor preference), so its events reach the caller's sinks. It runs under
`withDeadline` for `timeout` on the ambient clock, narrowed by any deadline
the caller is under: at the deadline it is cancelled with cause `deadline`,
and what it returns or throws then is the answer, as for every deadline
(design/01). Its error passes through as `.failed`.

**runBlocking: the backstop.** The thread waits at most the deadline's
remaining time plus `backstop` (1 s by default) of real time, for work that
cannot answer by its deadline. When it passes, the thread throws
`.rejected(.deadlineExceeded)`. Whether the work had begun is decided once,
by whichever of the pool and the caller comes first:

- _Begun, and deaf to cancellation_ (or waiting for an actor whose thread is
  the one blocked): abandoned exactly as `abandoningAsyncAfter` abandons
  work. Listed in `AbandonedWork.current` until it ends, counted in an
  enclosing scope's `abandonedWork`, cancelled with cause `deadline` in case
  it looks, reported (`abandoned.started`, and `abandoned.completed` with
  how late), its answer dropped.
- _Not begun_, because the pool had no thread to give it: it never runs,
  however long after the pool reaches it. Design/01's rule (never started
  late) holds here too: the caller was told it did not run, and may have
  asked again. It is `blocking.starved`, at error level, because nothing in
  the process that needs a task is being served, and not
  `abandoned.started`. Its queued task is listed in `AbandonedWork.current`
  and keeps its place under the label until the pool reaches it.

An answer that lands as the wait runs out is used, not abandoned: the work
hands its answer over before the ledger hears it finished, so a waiter that
finds it finished finds its answer.

**runBlocking: bounded.** It shares `abandoningAfter`'s ledger and its rule:
when `limit` calls under `label` have been given up on and have not ended,
the label is wedged, and a call is refused at once
(`.rejected(.abandonmentLimit)`, `abandoned.wedged`) instead of blocking its
thread for another backstop, as the last ones did. A starved pool does not
start serving because it is asked again. Calls still being waited for are
not counted or queued, as `abandoningAfter`'s are: each already holds its
caller's thread, and a thread that cannot await cannot queue.

**runBlocking: refused before anything starts** when the calling task (if the
call is in one) is already cancelled (`.rejected(.cancelled)`, or
`.deadlineExceeded` for an enclosing deadline's cancellation), or the
deadline has passed already (`.rejected(.deadlineExceeded)`).

**pollUntil.** Asks at once, then after each `interval`, and once more at the
end of `timeout`, so a condition that comes true in the last interval is
seen; it never pauses past the end. The condition runs on the calling thread
and may do what a loop body would (try a lock, signal the holder it found);
an error it throws ends the wait and passes through untouched. `true` as soon
as it holds; `false` if it did not by the end. Neither it nor
`acquireBlocking` reads `Deadline.current`, which is on a clock the blocked
thread cannot wait on.

**Cancellation.** A thread cannot be cancelled. A blocking call should not be
made inside a task (see below), but if it is: `runBlocking` and
`acquireBlocking` are refused before they start if the task is cancelled
already, and `pollUntil` stops asking when the task is cancelled and returns
`false`, never `true`: cancellation is not success. None of them sees a
cancellation that lands while the thread is parked; that wait is bounded by
its timeout instead.

**On a task's thread.** Each of these blocks its thread for the whole wait.
On a thread of the cooperative pool, that takes a core's worth of the pool,
and the work that would end the wait may be queued behind it; it is the
deadlock the bridge exists to survive. The lint rule `stoic.blocking-in-async`
reports the call written in an async body; at run time, a call made on a
task's thread other than the main thread is reported as `blocking.in_task`
(warning), which catches the call reached through a synchronous helper. The
main thread is not the pool's, and a thread outside any task is what these
calls are for.

**Isolation.** The work is `@concurrent`: it never runs on the caller's
actor, which the caller's thread may be running and is blocking.

## Failure modes

| What happens if…                                            | Behaviour                                                                                                                                     |
| ----------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| the work finishes before its deadline                       | Its answer is returned (its error as `.failed`); the caller's ambient context was in force in it                                              |
| the work's deadline passes and it honours cancellation      | Cancelled with cause `deadline`; what it returns or throws then is the answer; the thread never waited for the backstop                       |
| the pool never starts the work                              | The thread stops at the deadline plus the backstop: `.rejected(.deadlineExceeded)`, `blocking.starved`; the work never runs, however late the pool reaches it |
| the work ignores cancellation past the backstop             | Abandoned: `.rejected(.deadlineExceeded)`, `abandoned.started` (not starved); `abandoned.completed` when it ends                              |
| a label has `limit` blocking calls given up on and not ended | The next call is refused at once: `.rejected(.abandonmentLimit)`, `abandoned.wedged`; nothing starts                                          |
| a blocking call is made from a task already cancelled       | Refused before anything starts: `.rejected(.cancelled)`; the work never runs                                                                  |
| the deadline has passed before runBlocking is called        | Refused before anything starts: `.rejected(.deadlineExceeded)`                                                                                |
| a blocking call is made on a thread of the cooperative pool | It runs, and `blocking.in_task` names the call                                                                                                |
| the polled condition comes true partway                     | `true` at the first ask that holds; no further pause                                                                                          |
| the polled condition never comes true                       | `false` after asking at every interval and once at the end; the pauses add up to the timeout exactly                                          |
| the polled condition throws                                 | The error passes through untouched; it is not asked again                                                                                     |
| the task running pollUntil is cancelled                     | It stops asking and returns `false`                                                                                                           |

## Events

`blocking.starved` (error), `blocking.in_task` (warning); and design/01's
`abandoned.started`, `abandoned.completed`, `abandoned.wedged` for the work
`runBlocking` abandons. `pollUntil` reports nothing of its own: it abandons
nothing, and its answer is the caller's to act on.

## Testing

`runBlocking` from a thread outside any task: on a `TestClock`, the deadline
cancels the work with cause `deadline`. A task executor that holds its jobs
plays the starved pool, a `TestBlockingClock` plays the backstop's real
time, and releasing the jobs afterwards shows that the work does not run.
`pollUntil` on a `TestBlockingClock`, asserting the exact pauses.

## Non-goals

Blocking on a value for ever: every wait here has a timeout. A
`pollUntil` that yields a value (a `T?` form): every pilot call site answered
yes or no, and a condition that sets a captured local covers the rest.
