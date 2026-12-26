# 03 · Structured concurrency

Swift's task groups are the right foundation and the wrong altitude. This
contract adds the shapes apps keep hand-rolling — "only the latest", "at most
n at once", "first good answer", "everyone shares one fetch" — with the
cancellation and failure semantics written down.

## Origin

- **Effect.** `race`, `Effect.all({ concurrency })`, `Semaphore`, request
  deduplication.
- **Go.** `errgroup` with a limit; `singleflight`.
- **"The Tail at Scale" (Dean and Barroso).** Hedged requests cut BigTable's
  p99.9 latency from 1,800 ms to 74 ms for 2% extra load (figure from prior
  knowledge, not re-checked).
- **In apps.** Generation counters compared in every callback to stop a
  superseded request from publishing its result — one forgotten comparison
  is a stale UI. Single-flight written by hand around a shared optional
  task. `DispatchSemaphore` used to bound async work, which blocks a thread
  of the cooperative pool.

## API

```swift
// Only the newest work delivers, to its owner, on the caller's actor.
public final class TaskSlot<Success: Sendable, Failure: Error>: Sendable {
    public init(label: String)
    public func run<Owner: AnyObject>(for owner: Owner,                    // held weakly; handed to deliver
                    isolation: isolated any Actor = #isolation,            // an actor is required
                    @_inheritActorContext _ operation: sending @escaping @isolated(any) () async throws(Failure) -> Success,
                    deliver: sending @escaping (Owner, Result<Success, Failure>) -> Void)
    public func runExclusively(…)            // waits for the superseded work to finish first
    public func cancel(); public func cancelAndWait() async
    public var isRunning: Bool
}

// First success wins; losers cancelled and awaited. Fixed arities plus [Racer].
public func race<R: Sendable, Failure: Error>(label:, _ first: @escaping @concurrent @Sendable () async throws(Failure) -> R,
                                               _ second: …) async throws(Failure) -> R   // and 3, 4, [Racer<R, Failure>]

// Second attempt after a delay if the first is slow. Only for idempotent work.
// Throws the first failure, as race does; the contract is design/10.
public nonisolated(nonsending) func hedge<R: Sendable, Failure: Error>(
    _ idempotency: Idempotency,            // must be .idempotent — the argument is the acknowledgement
    after delay: Duration,
    maxAttempts: Int = 2,
    budget: RetryBudget = .perCallSite,
    label: String? = nil,
    operation: @escaping @concurrent @Sendable (Attempt) async throws(Failure) -> R
) async throws(Failure) -> R

// Bounded parallel map; results in input order, one per element or none.
public func mapConcurrent<C: Collection, R: Sendable, Failure: Error>(_ elements: C, limit: Int, label: String? = nil,
    transform: @escaping @concurrent @Sendable (C.Element) async throws(Failure) -> R) async throws(PolicyError<Failure>) -> [R]
public func mapConcurrentResults<…>(…) async throws(Rejection) -> [Result<R, Failure>]

// FIFO, cancellation- and deadline-aware. Scoped use only.
public final class AsyncSemaphore: Sendable {
    public init(permits: Int, label: String)
    public func withPermit<R, Failure: Error>(_ body: nonisolated(nonsending) () async throws(Failure) -> R) async throws(PolicyError<Failure>) -> R
}
public final class AsyncMutex: Sendable { public func withLock<R, Failure>(…) async throws(PolicyError<Failure>) -> R }

// One holder at a time, holding a lease a supervisor can take back.
public final class RevocableLock: Sendable {
    public struct Lease: Sendable, Hashable { public let holder: String }
    public struct Holding: Sendable { public let lease: Lease; public let since: AnyClock.Instant; public let heldFor: Duration }
    public init(label: String, livenessClock: AnyClock? = nil)      // nil: Ambient.livenessClock
    public func acquire(as holder: String, timeout: Duration? = nil) async throws(Rejection) -> Lease
    public func acquireBlocking(as holder: String, timeout: Duration, clock: BlockingClock = .real) throws(Rejection) -> Lease
    public func withLease<R, Failure: Error>(as holder: String, timeout: Duration? = nil,
                                             _ body: (Lease) async throws(Failure) -> R) async throws(PolicyError<Failure>) -> R
    public func release(_ lease: Lease)                            // a lease that no longer holds: nothing
    @discardableResult public func revoke(_ lease: Lease, because reason: String) -> Bool
    public func holds(_ lease: Lease) -> Bool
    public var holding: Holding? { get }
    public var waiterCount: Int { get }
}

// Concurrent callers for the same key share one execution.
public final class SingleFlight<Key: Hashable & Sendable, Value: Sendable, Failure: Error>: Sendable {
    public func run(_ key: Key, operation: @escaping @concurrent @Sendable () async throws(Failure) -> Value) async throws(PolicyError<Failure>) -> Value
}
```

## Semantics

**TaskSlot.** `run` supersedes the current work — cancelled with cause
`superseded` — and starts the new work at once; `runExclusively` waits for
the superseded work to finish first, for work that must never overlap (two
uses of one microphone). `deliver` runs on the actor that called `run`, and
the is-this-still-the-newest check happens there, synchronously with the
delivery, so no newer `run` can slip between them. The work does not
inherit the caller's deadline (it outlives any `withTimeout` it was started
in; SingleFlight, StateMachine and Supervisor make the same reset). Late results from
superseded work are dropped and reported (`slot.superseded_late`). The work
holds the slot weakly, and a released slot cancels its work: a view model
that goes away takes its in-flight request with it.

That promise needs the work not to hold the view model, and the first design
made holding it the natural spelling: `deliver` had to capture `self` to
reach the model's state, the running work held `deliver`, and the slot held
the work, so the model could not go until its request ended. So the owner is
part of the call: `run(for: self)` holds it weakly and hands it to `deliver`
(`{ @MainActor model, result in model.hits = … }`), and an owner that has
gone gets nothing. The work captures what it needs (`[api]`), not `self`.

`run` requires an actor (`isolated any Actor`, not optional). The check and
the delivery are atomic only because one actor runs both, with any `run`
that could come between; from nonisolated code there is no such actor, and
the alternative, calling `deliver` under the slot's lock, would run user
code under a lock. The compiler refuses the call (`#isolation` is `nil`
there); a caller without an actor passes one.

**race.** Every operation runs as a child task. The first success wins; the
rest are cancelled (`superseded`) and then awaited, so `race` never returns
while a loser runs. If every operation fails, the first failure is thrown —
passthrough, not a wrapper, because `throws(Failure)` has no room for a
`ConcurrentFailure` — and every failure is reported in `race.all_failed`
(`first`, then `also_1`, `also_2`, … in completion order, at most nine). A
cancelled caller cancels every racer; what they throw then passes through
(`CancellationError` where `Failure` allows) and is not reported, since
cancellation is not a failure. The natural variadic spelling crashes the Swift 6.4 compiler at call sites (a
SILGen assertion), and array literals of closures are not inferred
`@Sendable`, hence fixed arities and `Racer`.

**hedge.** Its full contract is in design/10. Starts attempt 1; if it has not finished after `delay`, starts
attempt 2 without cancelling attempt 1, and so on up to `maxAttempts`. The
first success wins and the rest are cancelled and awaited. Each hedge draws
from the retry budget, so hedging cannot amplify load during an outage
beyond the budget's ratio. The `Idempotency` argument has a single case,
`.idempotent`: it exists so that hedging non-idempotent work requires
writing a lie in the source. A latency-percentile delay (read from a rolling histogram the caller
owns) is future work; the delay is a fixed `Duration` for now.

**mapConcurrent.** At most `limit` transforms run; elements start in
order; results return in input order. On the first failure the rest are
cancelled (`siblingFailed`) and that failure is thrown as `.failed` —
failures caused by the cancellation are not failures. Failures of their own
that the others hit while winding down are not thrown (`throws(Failure)`
inside `PolicyError` has room for one) but reported with the first in
`map.failed` (`first`, then `also_1`, `also_2`, …, at most nine).
`mapConcurrentResults` runs everything and returns each outcome.

Neither ever returns an array shorter than its input. A cancelled caller
starts no further element: the running ones are cancelled and awaited, and
if any element is left without a result (unstarted, or failed because the
caller was cancelled) the map throws `.rejected(.cancelled)` —
`.deadlineExceeded` when an enclosing deadline cancelled it — and
`mapConcurrentResults` throws that `Rejection`. A caller cancelled after every
element has finished gets them all. The thrown type is `PolicyError<Failure>`
for every `Failure`, as for every primitive whose error type cannot be a
`CancellationError` (see Cancellation of the caller): the map refuses to run
the elements it never started, which is what `.rejected` says. The earlier
design threw `CancellationError` when `Failure` could hold one and otherwise
returned the leading results, a shorter array that an index lookup trips on.

**mapConcurrentResults** is the settled fan-out. It takes the same limit,
starts elements in the same order, and returns every element's outcome in
input order, `.success` or `.failure`. A failure cancels no sibling and is
not reported in `map.failed`: the caller holds every failure, so none is
lost and there is nothing to report. Cancellation is `mapConcurrent`'s. A
cancelled caller starts no further element, and the running ones are
cancelled and awaited. If that left an element without an outcome, it
throws the `Rejection` (`.cancelled`, or `.deadlineExceeded` for an
enclosing deadline) rather than return a shorter array. The outcomes of
elements that had finished are not returned then. Work whose completion
must be known after a cancellation is not a fan-out's to record: send the
emails as lifecycle effects (design/27), and let the outbox know.

**Child-task closures are `@concurrent`.** They run concurrently by design;
the explicit attribute keeps that true under `NonisolatedNonsendingByDefault`.

**AsyncSemaphore and AsyncMutex.** Strict FIFO, counted from arrival: a
waiter that has found no permit but not yet queued keeps its place, so a
newcomer never takes a permit freed in that moment. A waiter that is cancelled,
or whose `Deadline.current` passes, leaves the queue and never consumes a
permit — arrivals are tracked so even a cancellation that lands before the
waiter queues is honoured. Cancellation caused by an enclosing deadline is
reported as `deadlineExceeded`. `withPermit` is the only way to hold a
permit. Re-acquiring a semaphore the task already holds is reported as
`semaphore.reentrant` — a self-deadlock in waiting. The task's child tasks
count as holding it; tasks Stoic starts on its own (a slot's work, a flight,
a fork) do not, since nothing waits for them as for a child. A hand-written
`Task {}` copies task-locals, so it counts. `AsyncMutex` is the
one-permit form: the cure for actor reentrancy's check–await–act race.

**RevocableLock.** `AsyncMutex` holds for exactly the length of a body, which
is what makes it safe, and what a resource shared with abandonable work
cannot live with: work given up on at its deadline keeps running, and keeps
the mutex, until it returns, which may be never. Lodestar's GPU met it: two
users evaluated on it unaware of each other, the editor's generations overran
and were abandoned still running, and the editor refused every question for
as long as the app ran, up to 50 minutes. So a holder here is handed a
`Lease`, a value, and whoever supervises the holder can `revoke` it: the next
waiter is handed the lock in the same critical section, and the stuck
holder's own `release`, if it ever comes, does nothing
(`lease.stale_release`, `revoked: true`). A second release of a lease that
was released is the same no-op (`revoked: false`, at debug level). A revoked
holder may never release, so the lock remembers only its latest 64
revocations, and takes the stale release of any older lease as a revoked
holder's: the second release of a lease from before them is the one case
reported wrongly. Revocation ends mutual exclusion with the revoked holder on
purpose, since it may still be running: revoke only work that has been
abandoned, have a holder that might be revoked ask `holds(lease)` before it
commits, and where overlap is never acceptable use `AsyncMutex`, which cannot
be revoked and whose `withLock` is unchanged.

Waiting is the semaphore's, one line for async and blocking waiters alike:
strict FIFO counted from arrival (an async waiter on its way to the queue
keeps its place, with the same `Arrivals` bookkeeping and the fault point
`lease.arriving`); a waiter that is cancelled, or whose `timeout` on the
ambient clock or `Deadline.current` passes, leaves without the lease and
never takes it from the one behind (`lease.rejected`); an enclosing deadline's
cancellation is `.deadlineExceeded`. `acquireBlocking` is for a thread that may
block, a Dispatch queue of the caller's own: it queues in the critical
section that gives it its place, and its wait is bounded by `timeout` of real
time (`BlockingClock`, design/35), since a blocked thread can neither be
cancelled nor wait on a test clock; it is refused at once from a task already
cancelled, and reported as `blocking.in_task` from a pool thread. The thrown
type is `Rejection` (`PolicyError` for `withLease`, whose body may fail).
`holding` says who holds, since when and for how long on the liveness clock
(a Mac asleep is not a holder stuck), for the supervisor that decides; it is
not automatic, because only the supervisor knows the holder was abandoned.
`withLease` reports `lease.reentrant` in debug builds when its holder asks
again.

**SingleFlight.** The flight owns the operation. Callers leave with a
rejection (`cancelled` or `deadlineExceeded`) when they stop waiting; the
operation is cancelled only when the last caller leaves, and the key is
retired at once so newcomers start fresh instead of joining a flight being
cancelled. The operation's cancellation cause is why that last caller left:
`deadline` when its deadline passed, and when it was cancelled, the cause an
enclosing Stoic scope recorded for it (`userRequested` only when none did).
The operation runs without the first caller's deadline; each
caller's wait is bounded by its own. The operation runs at the most urgent
priority any waiting caller has: a caller waits on a continuation, which
escalates nothing, so the flight escalates the task itself when a
higher-priority caller joins or a waiting caller is escalated.

**Cancellation of the caller.** These primitives throw `PolicyError` (or
`Rejection`), whose type cannot hold a `CancellationError`: a typed throw has
exactly the cases it declares. So the caller's own cancellation reaches the
caller as `.rejected(.cancelled)` — the library's spelling of cancellation,
the same one every policy uses (design/10). It is cancellation in every way
that matters, and Stoic reads it so: `retry` stops on it, a breaker does not
count it, a scope whose body (or fork) ends with it is `Exit.cancelled`, not a
failure, and `Rejection.isCancellation` / `PolicyError.isCancellation` ask
the question that `error is CancellationError` asks elsewhere. It is never
`.deadlineExceeded` (the caller's own deadline) and never a failure of the
operation. `mapConcurrent` is one of them, whatever its `Failure`. Where the
error type is not a policy's — `race`, `Channel.receive()` (which returns
`nil`), a supervisor — cancellation is a plain `CancellationError`, or the
documented `nil`.

**Channel.** A bounded queue between any number of producers and
consumers; each element reaches exactly one consumer, in order. The
producer chooses what a full channel means: `suspend` (backpressure — FIFO,
cancellation- and deadline-aware, a rejected sender sent nothing),
`dropOldest` (latest state wins: progress, location), `dropNewest`, or
`reject` (the producer sheds load). Drops are counted and reported
(`channel.dropped`). `finish()` rejects waiting senders with `closed`, and
consumers drain what is buffered before seeing the end. It is an
`AsyncSequence`; `receive()` returns `nil` at the end or when the receiving
task is cancelled. Principle 2 says no queue is unbounded; this is the queue
that keeps the promise, and the lint rule against
`AsyncStream(bufferingPolicy: .unbounded)` points to it.

## Failure modes

| What happens if…                                                      | Behaviour                                                                                                                                                                                                        |
| --------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| a superseded `TaskSlot` task finishes after the new one               | Its result is dropped inside the slot; `slot.superseded_late` event                                                                                                                                              |
| a `TaskSlot` task ignores cancellation forever                        | Next `run` does not wait for it (it is not structured to the slot's caller); it stays in `unfinishedCount` and the task ledger, so `stoicTasksStillRunning` names it; if it ever returns, `slot.superseded_late` |
| the owner of a TaskSlot's work goes away                              | Nothing the slot keeps holds it, so it goes; its slot goes with it and cancels the work; a result that arrives anyway is not delivered                                                                           |
| a TaskSlot is called off an actor                                     | A compile error: `run` and `runExclusively` take `isolated any Actor`, which nonisolated code does not have                                                                                                      |
| every racer fails                                                     | The first failure is thrown; `race.all_failed` carries all of them, completion order                                                                                                                             |
| the caller of a race is cancelled                                     | Every racer is cancelled and awaited; the first racer's error passes through; no `race.all_failed`                                                                                                               |
| a racer ignores cancellation after another won                        | `race` waits for it (structured); give such work its own timeout                                                                                                                                                 |
| the hedge budget is empty                                             | No further hedges; the attempts already running continue                                                                                                                                                         |
| `mapConcurrent` caller is cancelled                                   | No further element starts; children cancelled and awaited; `.rejected(.cancelled)` if an element has no result; no `map.failed`, no `siblingFailed`                                                              |
| `mapConcurrent` with a typed failure is cancelled midway              | `.rejected(.cancelled)`, as for any `Failure`; never an array shorter than the input                                                                                                                             |
| `mapConcurrent` siblings fail while the first failure winds them down | The first is thrown as `.failed`; `map.failed` carries it and every other failure that was not a cancellation                                                                                                    |
| a `mapConcurrentResults` element fails                                | Its outcome is `.failure`; the others run on, none cancelled; no `map.failed`                                                                                                                                    |
| every `mapConcurrentResults` element fails                            | Every outcome is `.failure`, in input order; nothing thrown                                                                                                                                                      |
| a `mapConcurrentResults` caller is cancelled midway                   | No further element starts; the running ones are cancelled and awaited; the `Rejection` is thrown; finished outcomes are not returned                                                                             |
| a `mapConcurrentResults` caller is cancelled after every element finished | Every outcome is returned                                                                                                                                                                                    |
| a semaphore waiter is cancelled while queued                          | Removed from the queue; no permit consumed; `.rejected(.cancelled)` (`isCancellation`; see Cancellation of the caller)                                                                                           |
| a semaphore waiter's deadline passes while queued                     | Removed; `.rejected(.deadlineExceeded)`                                                                                                                                                                          |
| a permit frees while a waiter is on its way to the queue              | The waiter keeps its place: the permit is kept for it, and a newcomer queues behind it                                                                                                                           |
| a waiter on its way to the queue is cancelled                         | It leaves without a permit; the waiters it held up are let through at once                                                                                                                                       |
| a body inside `withPermit` throws                                     | Permit returned; error passed through as `.failed`                                                                                                                                                               |
| a lease holder is stuck and its supervisor revokes it                  | The next waiter is handed the lock at once; `lease.revoked` (holder, held for, why, who is next); `holds` is false for the old lease                                    |
| a revoked lease holder releases late                                  | Nothing: the new holder keeps the lock; `lease.stale_release` with `revoked: true`                                                                               |
| a lease is released twice                                             | The second release does nothing; `lease.stale_release` with `revoked: false`                                                                                     |
| revoked lease holders never release                                   | The lock remembers only the latest 64 revocations; a late release of an older one is still `revoked: true`                                                       |
| a lease waiter is cancelled while queued                              | Removed; never holds the lease; `.cancelled`; `lease.rejected`                                                                                                   |
| a lease waiter's timeout passes while queued                          | Removed; `.deadlineExceeded`; the lock goes to the next waiter, or stays free                                                                                    |
| a lease frees while a waiter is on its way to the queue               | The waiter keeps its place: the lock is kept for it, and a newcomer queues behind it                                                                             |
| a blocking lease waiter's timeout passes                              | It leaves the queue: `.deadlineExceeded`, `lease.rejected`; the waiter behind it is next                                                                         |
| async and blocking lease waiters queue together                       | One line, first in, first out, whichever way each waits                                                                                                          |
| two single-flight waiters, the first cancels                          | The operation continues for the second                                                                                                                                                                           |
| every single-flight waiter cancels                                    | The operation is cancelled                                                                                                                                                                                       |
| a higher-priority caller joins a single flight                        | The shared operation is escalated to that priority (SE-0462); it is never lowered when that caller leaves                                                                                                        |

## Events

`slot.superseded`, `slot.superseded_late`, `race.won` (index, latency),
`race.all_failed`, `map.failed`, `hedge.started` (attempt), `hedge.won`, `semaphore.rejected`,
`semaphore.reentrant`, `lease.rejected`, `lease.revoked`, `lease.stale_release`,
`lease.reentrant`, `singleflight.joined`, `singleflight.abandoned`,
`channel.dropped`.

Considered and not built: `slot.dropped` and `slot.stragglers` (a slot has
exactly one answer for late work, `slot.superseded_late`, and the task
ledger already lists a superseded task still running), `race.slow_loser` (it
needs a notion of "overrun" the API does not take; a loser that ignores
cancellation is a timeout the caller should write), and `semaphore.wait` (it
needs a caller-chosen threshold; `semaphore.rejected` and the deadline cover
the waits that matter, and `waiterCount` shows the queue).

## Testing

- Model-based tests for `AsyncSemaphore` against a reference FIFO model
  under random arrivals, cancellations and deadlines; invariant: permits in
  use + available = capacity, at every step.
- `TaskSlot` property: across random sequences of `run`, completion and
  cancellation, `deliver` is called only with the newest task's result and
  at most once per task.
- `race` and `hedge`: no child is running when the function returns (checked
  by the test kit's task ledger), under seeded random completion orders.
- `SingleFlight` reference-counting model test.
- `RevocableLock` against a reference model: async and blocking waiters in one
  line, random cancellations, timeouts, releases, revocations and stale
  releases, compared at every step; and tasks and threads racing for it, with
  one lease at a time and no lost wake-up.

## Non-goals

Actor-style mailboxes, channels and `AsyncSequence` operators
(swift-async-algorithms covers them); work stealing or custom executors.
