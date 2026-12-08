internal import Synchronization

/// Wakes one waiting loop early: a reconciler's run loop sleeps until its
/// next due instant, and a trigger rings it so it looks again.
///
/// A ring with nobody waiting is kept, so the next wait returns at once:
/// a trigger that arrives while the loop is busy is never lost. It has one
/// waiter at a time; a second concurrent wait is a precondition failure.
final class Doorbell: Sendable {
    private enum Bell {
        case quiet
        case rung
        case waiting(UInt64, CheckedContinuation<Void, Never>)
    }

    private struct State {
        var bell = Bell.quiet
        var waits: UInt64 = 0
    }

    private let state = Mutex(State())

    func ring() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if case .waiting(_, let waiter) = state.bell {
                state.bell = .quiet
                return waiter
            }
            state.bell = .rung
            return nil
        }
        waiter?.resume()
    }

    /// Returns when the bell is rung (or was, since the last wait), or at
    /// `instant` on `clock`, whichever comes first. `nil` waits for the bell
    /// alone.
    func wait(until instant: AnyClock.Instant?, clock: AnyClock) async throws(CancellationError) {
        let wait = state.withLock { state -> UInt64? in
            if case .rung = state.bell {
                state.bell = .quiet
                return nil
            }
            state.waits &+= 1
            return state.waits
        }
        guard let wait else { return }
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                if let instant {
                    group.addTask { try await clock.sleep(until: instant, tolerance: nil) }
                }
                group.addTask { await self.rung(wait) }
                _ = try await group.next()
                group.cancelAll()
            }
        } catch {
            throw CancellationError()
        }
        if Task.isCancelled { throw CancellationError() }
    }

    /// Suspends until rung; returns at once when cancelled.
    private func rung(_ wait: UInt64) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now = state.withLock { state -> Bool in
                    switch state.bell {
                    case .rung:
                        state.bell = .quiet
                        return true
                    case .waiting:
                        preconditionFailure("a Doorbell has one waiter at a time")
                    case .quiet:
                        if Task.isCancelled { return true }
                        state.bell = .waiting(wait, continuation)
                        return false
                    }
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
                guard case .waiting(let waiting, let waiter) = state.bell, waiting == wait else { return nil }
                state.bell = .quiet
                return waiter
            }
            waiter?.resume()
        }
    }
}

/// How far a reconciler has got, for its tests: passes ended and times its
/// loop went to sleep, each awaitable without a real-time wait.
final class ReconcilerProgress: Sendable {
    enum Mark: Sendable { case passes, sleeps }

    private struct State {
        var passes = 0
        var sleeps = 0
        var waiters: [(mark: Mark, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    var passes: Int { state.withLock { $0.passes } }
    var sleeps: Int { state.withLock { $0.sleeps } }

    func note(_ mark: Mark) {
        let ready = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            switch mark {
            case .passes: state.passes += 1
            case .sleeps: state.sleeps += 1
            }
            let (passes, sleeps) = (state.passes, state.sleeps)
            var ready: [CheckedContinuation<Void, Never>] = []
            state.waiters.removeAll { waiter in
                let reached = waiter.count <= (waiter.mark == .passes ? passes : sleeps)
                if reached { ready.append(waiter.continuation) }
                return reached
            }
            return ready
        }
        for continuation in ready { continuation.resume() }
    }

    /// Returns once `count` of `mark` have happened since the reconciler was made.
    func wait(for mark: Mark, count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if count <= (mark == .passes ? state.passes : state.sleeps) { return true }
                state.waiters.append((mark, count, continuation))
                return false
            }
            if now { continuation.resume() }
        }
    }
}
