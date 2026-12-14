internal import Dispatch
internal import Synchronization

#if canImport(Darwin)
internal import Darwin
#endif

/// Real time, as a thread that blocks measures and spends it.
///
/// The ambient clock cannot do this. Its `sleep` is `async`, so a thread that
/// cannot await has no way to use it; and its `now` is the wrong measure of a
/// blocked thread's wait, because the ambient clock may be a test clock, which
/// does not advance while a thread is blocked on it: a thread waiting for a
/// virtual deadline that nothing advances would wait for ever. So every
/// blocking wait in Stoic (``runBlocking(timeout:label:backstop:limit:priority:clock:fileID:line:operation:)``,
/// ``pollUntil(timeout:every:clock:fileID:line:_:)``,
/// ``RevocableLock/acquireBlocking(as:timeout:clock:fileID:line:)``) counts
/// real time on the monotonic clock, which neither jumps with the wall clock
/// nor stops while the Mac sleeps.
///
/// It is a value so that a test can stand in for it: a pause that advances a
/// made-up time and returns at once, so a five-second wait costs nothing
/// (`TestBlockingClock` in StoicTesting).
///
///     func waitForExit(of pid: Int32, clock: BlockingClock = .real) -> Bool {
///         pollUntil(timeout: .seconds(5), every: .milliseconds(50), clock: clock) { !isRunning(pid) }
///     }
public struct BlockingClock: Sendable {
    /// The time since some fixed moment; only differences are meaningful.
    public var now: @Sendable () -> Duration

    /// Blocks the calling thread for about `duration`. It may return early;
    /// whoever pauses works out what is left of its wait.
    public var pause: @Sendable (Duration) -> Void

    let parksOnSignals: Bool

    /// A clock that reads `now` and spends time with `pause`.
    public init(now: @escaping @Sendable () -> Duration, pause: @escaping @Sendable (Duration) -> Void) {
        self.now = now
        self.pause = pause
        self.parksOnSignals = false
    }

    private init(real now: @escaping @Sendable () -> Duration, pause: @escaping @Sendable (Duration) -> Void) {
        self.now = now
        self.pause = pause
        self.parksOnSignals = true
    }

    /// Real time: the continuous clock.
    public static let real: BlockingClock = BlockingClock(
        real: { BlockingClock.origin.duration(to: ContinuousClock.now) },
        pause: { duration in
            _ = ThreadHandoff<Never>().wait(until: BlockingClock.real.now() + duration, on: .real)
        })

    private static let origin = ContinuousClock.now

    static let signalSlice = Duration.milliseconds(10)

    static let parkSlice = Duration.seconds(1)
}

final class ThreadHandoff<Value: Sendable>: Sendable {
    private let stored = Mutex<Value?>(nil)
    private let ready = DispatchSemaphore(value: 0)

    init() {}

    @discardableResult
    func put(_ value: Value) -> Bool {
        let first = stored.withLock { stored -> Bool in
            guard stored == nil else { return false }
            stored = value
            return true
        }
        if first { ready.signal() }
        return first
    }

    var current: Value? {
        stored.withLock { $0 }
    }

    func wait(until end: Duration, on clock: BlockingClock) -> Value? {
        while true {
            if let value = current { return value }
            let left = end - clock.now()
            guard left > .zero else { return current }
            if clock.parksOnSignals {
                let slice = min(left, BlockingClock.parkSlice).components
                let nanoseconds = Int(slice.seconds) * 1_000_000_000 + Int(slice.attoseconds / 1_000_000_000)
                _ = ready.wait(timeout: .now() + .nanoseconds(max(1, nanoseconds)))
            } else {
                clock.pause(min(left, BlockingClock.signalSlice))
            }
        }
    }
}

func reportBlockingOnTask(_ what: String, label: String?, fileID: String, line: UInt) {
    let onTask = unsafe withUnsafeCurrentTask { task in unsafe task != nil }
    guard onTask, !isMainThread() else { return }
    Ambient.record(Event("blocking.in_task", level: .warning, label: label, fields: [
        .init("call", .string(what), privacy: .public),
    ], fileID: fileID, line: line))
}

#if canImport(Darwin)
private func isMainThread() -> Bool {
    pthread_main_np() != 0
}
#else
private func isMainThread() -> Bool {
    DispatchQueue.getSpecific(key: mainQueueMark) == true
}

private let mainQueueMark: DispatchSpecificKey<Bool> = {
    let key = DispatchSpecificKey<Bool>()
    DispatchQueue.main.setSpecific(key: key, value: true)
    return key
}()
#endif
