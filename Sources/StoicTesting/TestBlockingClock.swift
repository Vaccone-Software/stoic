public import Stoic
internal import Synchronization

/// Made-up real time for a blocked thread: a pause moves it forward and
/// returns at once, so a five-second blocking wait costs a test nothing.
///
/// Pass ``blockingClock`` where a blocking call takes a `clock:`
/// (`runBlocking`, `pollUntil`, `RevocableLock.acquireBlocking`). Time moves
/// only when the thread waiting pauses, so the wait runs its whole course at
/// once: a `pollUntil` whose condition never holds returns `false` after
/// asking at every interval, and a `runBlocking` whose work has not answered
/// gives up on it straight away.
///
///     let time = TestBlockingClock()
///     let gone = pollUntil(timeout: .seconds(5), every: .milliseconds(50), clock: time.blockingClock) { false }
///     #expect(!gone)
///     #expect(time.elapsed == .seconds(5))
public final class TestBlockingClock: Sendable {
    private struct State {
        var elapsed: Duration = .zero
        var pauses: [Duration] = []
    }

    private let state = Mutex(State())

    public init() {}

    /// The clock to hand to a blocking call.
    public var blockingClock: BlockingClock {
        BlockingClock(
            now: { [self] in elapsed },
            pause: { [self] duration in
                state.withLock { state in
                    state.elapsed += max(.zero, duration)
                    state.pauses.append(duration)
                }
            })
    }

    /// The time the pauses have spent so far.
    public var elapsed: Duration {
        state.withLock { $0.elapsed }
    }

    /// Every pause so far, in order.
    public var pauses: [Duration] {
        state.withLock { $0.pauses }
    }

    /// Moves time forward without a pause, as another thread's work would.
    public func advance(by duration: Duration) {
        state.withLock { $0.elapsed += max(.zero, duration) }
    }
}
