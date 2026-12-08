internal import Synchronization

/// A lock whose holding is a value, which a supervisor can take back.
///
/// ``AsyncMutex`` holds for exactly the length of a body, which is what makes
/// it safe, and is also what some resources cannot live with. A GPU, a
/// microphone, a model shared by two subsystems is held by work that may be
/// abandoned: a generation given up on at its deadline keeps running, and
/// keeps the mutex, until it returns, which may be never. Every other user
/// then waits for it, for as long as the process runs. So a holder here is
/// handed a ``Lease``, and whoever supervises the holder can ``revoke(_:because:)``
/// it: the next waiter goes at once, and the stuck holder's own release, if
/// it ever comes, does nothing (and is reported, `lease.stale_release`).
///
///     let gpu = RevocableLock(label: "gpu")
///
///     // The editor: scoped, the usual way.
///     try await gpu.withLease(as: "editor", timeout: .seconds(5)) { lease in
///         try await generate(prompt)
///     }
///
///     // Its supervisor, when it abandons a generation at its deadline:
///     if let holding = gpu.holding, holding.holder == "editor" {
///         gpu.revoke(holding.lease, because: "generation abandoned at its deadline")
///     }
///
///     // The dictation ear, on its own dispatch queue:
///     let lease = try gpu.acquireBlocking(as: "ear", timeout: .seconds(2))
///     defer { gpu.release(lease) }
///
/// Revocation ends mutual exclusion with the stuck holder on purpose: it may
/// still be running when the next holder starts. Revoke only work that has
/// been abandoned (or that the resource tolerates overlapping), and where
/// overlap is never acceptable use ``AsyncMutex``, which cannot be revoked.
///
/// Waiting is the semaphore's: strict first in, first out across async and
/// blocking waiters alike, counted from arrival, so a newcomer never takes a
/// lease freed in the moment a waiter is on its way to the queue; a waiter
/// that is cancelled, or whose timeout or ``Deadline/current`` passes, leaves
/// the queue and never takes the lease from the one behind it.
public final class RevocableLock: Sendable, CustomStringConvertible {
    /// Proof of holding the lock, until it is released or revoked.
    public struct Lease: Sendable, Hashable, CustomStringConvertible {
        /// Who holds it, as the holder said when it asked.
        public let holder: String
        let id: UInt64
        /// Which lock: a number never given to another, as an address may be.
        let lock: UInt64

        public var description: String { "Lease(\(holder) #\(id))" }
    }

    /// Who holds the lock right now, and since when.
    public struct Holding: Sendable {
        /// The holder's lease, to revoke it with.
        public let lease: Lease
        /// When it was granted, on the lock's liveness clock.
        public let since: AnyClock.Instant
        /// How long it has been held, on the liveness clock: a Mac asleep is
        /// not a holder stuck.
        public let heldFor: Duration

        /// Who holds it.
        public var holder: String { lease.holder }
    }

    /// Names the lock in events and diagnostics.
    public let label: String

    /// Where a waiter is woken: a task's continuation, or a blocked thread's handoff.
    private enum Wake: Sendable {
        case task(CheckedContinuation<Result<Lease, Rejection>, Never>)
        case thread(ThreadHandoff<Result<Lease, Rejection>>)

        func callAsFunction(_ outcome: Result<Lease, Rejection>) {
            switch self {
            case .task(let continuation): continuation.resume(returning: outcome)
            case .thread(let handoff): handoff.put(outcome)
            }
        }
    }

    private struct Waiter {
        let id: UInt64
        let holder: String
        let wake: Wake
    }

    private struct Held {
        let lease: Lease
        let since: AnyClock.Instant
    }

    private struct State {
        var nextID: UInt64 = 0
        var held: Held?
        // In arrival (id) order, which is not always the order waiters queue in.
        var queue: [Waiter] = []
        // Async waiters that have an id and have not queued yet, and those of
        // them whose cancellation or deadline came first. A blocking waiter
        // queues in the critical section that gives it its id, so it is never
        // on its way.
        var arrivals = Arrivals<Void, Rejection>()
        // The latest leases taken back whose holders have not released them
        // yet, oldest first: so their release can be told from a second
        // release, and reported as late. Held ids only grow, so this is in id
        // order. A holder that never releases must not keep its id for ever:
        // past `revocationMemory` the oldest is forgotten, and any stale
        // release of an id up to it is taken as a revoked holder's.
        var revoked: [UInt64] = []
        var forgottenRevocation: UInt64?
        static let revocationMemory = 64

        mutating func rememberRevocation(of id: UInt64) {
            if revoked.count == Self.revocationMemory { forgottenRevocation = revoked.removeFirst() }
            revoked.append(id)
        }

        mutating func forgetRevocation(of id: UInt64) -> Bool {
            if let index = revoked.firstIndex(of: id) {
                revoked.remove(at: index)
                return true
            }
            return forgottenRevocation.map { id <= $0 } ?? false
        }

        /// Whether waiter `id` may take a free lock: no waiter that arrived
        /// before it is still on its way to the queue.
        func isFirst(_ id: UInt64) -> Bool {
            arrivals.onTheirWay.allSatisfy { $0.id > id }
        }

        /// Gives a free lock to the queue's head while it is first in line.
        mutating func handOver(lock: UInt64, at now: AnyClock.Instant) -> (Wake, Lease)? {
            guard held == nil, let head = queue.first, isFirst(head.id) else { return nil }
            queue.removeFirst()
            let lease = Lease(holder: head.holder, id: head.id, lock: lock)
            held = Held(lease: lease, since: now)
            return (head.wake, lease)
        }

        /// Takes a free lock for a newcomer, if nobody is ahead of it.
        mutating func takeIfFree(as holder: String, lock: UInt64, at now: AnyClock.Instant) -> Lease? {
            guard held == nil, queue.isEmpty, arrivals.onTheirWayCount == 0 else { return nil }
            defer { nextID += 1 }
            let lease = Lease(holder: holder, id: nextID, lock: lock)
            held = Held(lease: lease, since: now)
            return lease
        }
    }

    private let state = Mutex(State())
    private let livenessClock: AnyClock
    private let number: UInt64

    /// A lock named `label`. How long a lease has been held is measured on
    /// `livenessClock`, the ambient liveness clock by default.
    public init(label: String, livenessClock: AnyClock? = nil) {
        self.label = label
        self.livenessClock = livenessClock ?? Ambient.current.livenessClock
        self.number = Self.locks.wrappingAdd(1, ordering: .relaxed).newValue
    }

    private static let locks = Atomic<UInt64>(0)

    // MARK: - Asking

    /// Who holds the lock, or `nil` when it is free.
    public var holding: Holding? {
        let now = livenessClock.now
        return state.withLock { state in
            state.held.map { Holding(lease: $0.lease, since: $0.since, heldFor: $0.since.duration(to: now)) }
        }
    }

    /// Waiters right now: those queued, and those on their way to the queue.
    public var waiterCount: Int {
        state.withLock { $0.queue.count + $0.arrivals.onTheirWayCount }
    }

    var revocationsRemembered: Int { state.withLock { $0.revoked.count } }

    /// Whether `lease` still holds the lock: not released, not revoked. A
    /// holder that may have been revoked asks before it commits what it did.
    public func holds(_ lease: Lease) -> Bool {
        state.withLock { $0.held?.lease == lease }
    }

    // MARK: - Acquiring

    /// Waits for the lock and returns its lease. Pair every lease with
    /// ``release(_:)``, or use ``withLease(as:timeout:_:)``.
    ///
    /// The wait ends at `timeout` on the ambient clock, if given, or at
    /// ``Deadline/current`` if that is sooner, or when the task is cancelled.
    /// A timeout of zero takes the lock only if it is free.
    ///
    /// - Parameters:
    ///   - holder: Who asks, for ``holding`` and the events.
    ///   - timeout: How long to wait, on the ambient clock.
    /// - Throws: `.cancelled` when the task was cancelled first;
    ///   `.deadlineExceeded` when the timeout or the deadline passed first.
    public nonisolated(nonsending) func acquire(as holder: String, timeout: Duration? = nil) async throws(Rejection) -> Lease {
        reportIfReentrant(holder)
        if Task.isCancelled {
            throw Rejection(cancellationReason(), label: label)
        }
        enum Admission { case granted(Lease), wait(UInt64) }
        let now = livenessClock.now
        let admission = state.withLock { state -> Admission in
            if let lease = state.takeIfFree(as: holder, lock: number, at: now) {
                return .granted(lease)
            }
            defer { state.nextID += 1 }
            state.arrivals.begin(state.nextID)
            return .wait(state.nextID)
        }
        let id: UInt64
        switch admission {
        case .granted(let lease): return lease
        case .wait(let ticket): id = ticket
        }
        // From arrival: the time on the way to the queue is part of the wait.
        let deadline = timeout.map { Deadline.after($0).narrowedByCurrent } ?? Deadline.current
        defer {
            // Whatever ended the wait, this waiter is gone: forget it, and let
            // through anyone it was holding up.
            let now = livenessClock.now
            let next = state.withLock { state -> (Wake, Lease)? in
                guard state.arrivals.forget(id) != nil else { return nil }
                return state.handOver(lock: number, at: now)
            }
            if let (wake, lease) = next { wake(.success(lease)) }
        }

        // Between deciding to wait and queueing: where a cancellation or a
        // deadline must find the waiter in `arrivals`.
        await FaultPoint.hit("lease.arriving")
        if let deadline, deadline.hasPassed {
            throw rejected(Rejection(.deadlineExceeded, label: label), holder: holder)
        }
        let outcome = await withTaskGroup(of: Void.self) { group in
            if let deadline {
                group.addTask {
                    do {
                        try await deadline.clock.sleep(until: deadline.instant, tolerance: nil)
                        self.leave(id, because: Rejection(.deadlineExceeded, label: self.label))
                    } catch {}
                }
            }
            let waited = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Result<Lease, Rejection>, Never>) in
                    enqueue(Waiter(id: id, holder: holder, wake: .task(continuation)))
                }
            } onCancel: {
                leave(id, because: Rejection(.cancelled, label: label))
            }
            group.cancelAll()
            return waited
        }
        switch outcome {
        case .success(let lease):
            return lease
        case .failure(let rejection):
            if rejection.reason == .cancelled, CancellationCause.current == .deadline {
                // Cancelled by an enclosing deadline: report it as one.
                throw rejected(Rejection(.deadlineExceeded, label: label), holder: holder)
            }
            throw rejected(rejection, holder: holder)
        }
    }

    /// Waits for the lock on a thread that may block (a Dispatch queue of the
    /// caller's own, never the cooperative pool) and returns its lease.
    ///
    /// The wait is bounded by `timeout` of real time (``BlockingClock``): a
    /// blocked thread cannot be cancelled, and a test clock does not advance
    /// while a thread waits on it. The waiter queues in the same line as
    /// async ones, first in, first out.
    ///
    /// - Throws: `.deadlineExceeded` when `timeout` passed first; `.cancelled`
    ///   when called from a task already cancelled (a task should await
    ///   ``acquire(as:timeout:)`` instead, and is reported as `blocking.in_task`).
    public func acquireBlocking(
        as holder: String,
        timeout: Duration,
        clock: BlockingClock = .real,
        fileID: String = #fileID,
        line: UInt = #line
    ) throws(Rejection) -> Lease {
        reportBlockingOnTask("acquireBlocking", label: label, fileID: fileID, line: line)
        reportIfReentrant(holder)
        if Task.isCancelled {
            throw Rejection(cancellationReason(), label: label)
        }
        let handoff = ThreadHandoff<Result<Lease, Rejection>>()
        enum Admission { case granted(Lease), queued(UInt64) }
        let now = livenessClock.now
        let admission = state.withLock { state -> Admission in
            if let lease = state.takeIfFree(as: holder, lock: number, at: now) {
                return .granted(lease)
            }
            defer { state.nextID += 1 }
            state.queue.append(Waiter(id: state.nextID, holder: holder, wake: .thread(handoff)))
            return .queued(state.nextID)
        }
        let id: UInt64
        switch admission {
        case .granted(let lease): return lease
        case .queued(let ticket): id = ticket
        }
        let end = clock.now() + max(.zero, timeout)
        if handoff.wait(until: end, on: clock) == nil {
            // Out of time: leave, unless the lock was handed over meanwhile.
            leave(id, because: Rejection(.deadlineExceeded, label: label))
        }
        guard let outcome = handoff.current else {
            preconditionFailure("RevocableLock \(label): a blocking waiter left without an answer")
        }
        switch outcome {
        case .success(let lease): return lease
        case .failure(let rejection): throw rejected(rejection, holder: holder)
        }
    }

    /// Runs `body` holding a lease, and releases it after, however `body`
    /// ends. If the lease was revoked meanwhile, the release does nothing.
    ///
    /// - Throws: `.failed` with the body's error, or `.rejected` when the wait
    ///   ended first, as ``acquire(as:timeout:)`` says.
    public nonisolated(nonsending) func withLease<R, Failure: Error>(
        as holder: String,
        timeout: Duration? = nil,
        _ body: nonisolated(nonsending) (Lease) async throws(Failure) -> R
    ) async throws(PolicyError<Failure>) -> R {
        let lease: Lease
        do throws(Rejection) {
            lease = try await acquire(as: holder, timeout: timeout)
        } catch {
            throw .rejected(error)
        }
        defer { release(lease) }
        #if DEBUG
        let held = HeldPermits.current + [ObjectIdentifier(self)]
        let result: Result<R, Failure> = await HeldPermits.$current.withValue(held) {
            do throws(Failure) {
                return .success(try await body(lease))
            } catch {
                return .failure(error)
            }
        }
        #else
        let result: Result<R, Failure>
        do throws(Failure) {
            result = .success(try await body(lease))
        } catch {
            result = .failure(error)
        }
        #endif
        switch result {
        case .success(let value): return value
        case .failure(let failure): throw .failed(failure)
        }
    }

    // MARK: - Giving back

    /// Gives the lock back, to the next waiter or to nobody.
    ///
    /// A lease that no longer holds does nothing: one released already, or
    /// one revoked, whose holder is late. That is reported
    /// (`lease.stale_release`, saying which), never an error: a late
    /// release can never free the lock from its new holder.
    public func release(_ lease: Lease) {
        precondition(lease.lock == number, "RevocableLock \(label): released \(lease), a lease of another lock")
        let now = livenessClock.now
        let (next, stale) = state.withLock { state -> ((Wake, Lease)?, Bool?) in
            guard state.held?.lease == lease else {
                return (nil, state.forgetRevocation(of: lease.id))
            }
            state.held = nil
            return (state.handOver(lock: number, at: now), nil)
        }
        if let (wake, granted) = next { wake(.success(granted)) }
        if let revoked = stale {
            Ambient.record(Event("lease.stale_release", level: revoked ? .notice : .debug, label: label, fields: [
                .init("holder", .string(lease.holder), privacy: .public),
                .init("revoked", .bool(revoked)),
            ]))
        }
    }

    /// Takes the lock back from the holder of `lease`, and gives it to the
    /// next waiter at once.
    ///
    /// For whoever supervises the holder and has decided it is lost: its work
    /// abandoned at a deadline, or quiet for longer than it could be alive.
    /// The holder is not stopped; it may still be running, and must not
    /// commit anything that needed the lock without asking ``holds(_:)``.
    ///
    /// - Parameters:
    ///   - lease: The holder's, from ``holding``.
    ///   - reason: Why, in the code's words (it is logged publicly).
    /// - Returns: `true` if `lease` held the lock and was revoked; `false` if
    ///   it no longer held it (released, or revoked already).
    @discardableResult
    public func revoke(_ lease: Lease, because reason: String) -> Bool {
        precondition(lease.lock == number, "RevocableLock \(label): revoked \(lease), a lease of another lock")
        let now = livenessClock.now
        let outcome = state.withLock { state -> (next: (Wake, Lease)?, heldFor: Duration)? in
            guard let held = state.held, held.lease == lease else { return nil }
            state.rememberRevocation(of: lease.id)
            state.held = nil
            return (state.handOver(lock: number, at: now), held.since.duration(to: now))
        }
        guard let outcome else { return false }
        var fields: [Event.Field] = [
            .init("holder", .string(lease.holder), privacy: .public),
            .init("held_for", .duration(outcome.heldFor)),
            .init("because", .string(reason), privacy: .public),
        ]
        if let next = outcome.next { fields.append(.init("next", .string(next.1.holder), privacy: .public)) }
        Ambient.record(Event("lease.revoked", level: .warning, label: label, fields: fields))
        if let (wake, granted) = outcome.next { wake(.success(granted)) }
        return true
    }

    // MARK: - The queue

    private func enqueue(_ waiter: Waiter) {
        let now = livenessClock.now
        let (rejection, next) = state.withLock { state -> (Rejection?, (Wake, Lease)?) in
            if let rejection = state.arrivals.arrive(waiter.id) {
                return (rejection, nil)
            }
            // Usually the newest id, so usually the end; a waiter that took
            // longer to get here than one that arrived after it goes ahead.
            let index = state.queue.lastIndex { $0.id < waiter.id }.map { $0 + 1 } ?? 0
            state.queue.insert(waiter, at: index)
            return (nil, state.handOver(lock: number, at: now))
        }
        if let rejection { waiter.wake(.failure(rejection)) }
        if let (wake, lease) = next { wake(.success(lease)) }
    }

    /// Takes waiter `id` out of the queue, if it is still waiting.
    private func leave(_ id: UInt64, because rejection: Rejection) {
        let now = livenessClock.now
        let (gone, next) = state.withLock { state -> (Waiter?, (Wake, Lease)?) in
            if let index = state.queue.firstIndex(where: { $0.id == id }) {
                return (state.queue.remove(at: index), nil)
            }
            if state.arrivals.leave(id, because: rejection) != nil {
                // Not queued yet: it will find this on arrival and leave, and
                // it no longer holds the line for those behind it.
                return (nil, state.handOver(lock: number, at: now))
            }
            // Otherwise it was handed the lease already, or has gone.
            return (nil, nil)
        }
        gone?.wake(.failure(rejection))
        if let (wake, lease) = next { wake(.success(lease)) }
    }

    /// Development aid, as the semaphore's: a holder inside ``withLease(as:timeout:_:)``
    /// that asks again waits for itself.
    private func reportIfReentrant(_ holder: String) {
        #if DEBUG
        if HeldPermits.current.contains(ObjectIdentifier(self)) {
            Ambient.record(Event("lease.reentrant", level: .error, label: label, fields: [
                .init("holder", .string(holder), privacy: .public),
            ]))
        }
        #endif
    }

    /// Reports a waiter that left without the lease, and returns why.
    private func rejected(_ rejection: Rejection, holder: String) -> Rejection {
        Ambient.record(Event("lease.rejected", level: .info, label: label, fields: [
            .init("reason", .string(rejection.reason.rawValue), privacy: .public),
            .init("holder", .string(holder), privacy: .public),
        ]))
        return rejection
    }

    public var description: String {
        let holding = holding
        let waiting = waiterCount
        guard let holding else { return "RevocableLock(\(label): free, \(waiting) waiting)" }
        return "RevocableLock(\(label): held by \(holding.holder) for \(holding.heldFor), \(waiting) waiting)"
    }
}
