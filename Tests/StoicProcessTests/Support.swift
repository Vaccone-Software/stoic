import Dispatch
import Synchronization

final class SendableBox<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>

    init(_ value: Value) {
        storage = Mutex(value)
    }

    var value: Value {
        storage.withLock { $0 }
    }

    func mutate<R: Sendable>(_ body: (inout Value) -> R) -> R {
        storage.withLock { body(&$0) }
    }
}

final class QueueExecutor: TaskExecutor, Sendable {
    private let queue = DispatchQueue(label: "test.queue-executor")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = unsafe asUnownedTaskExecutor()
        queue.async { unsafe job.runSynchronously(on: executor) }
    }

    func settle() {
        queue.sync {}
    }
}

final class HeldQueue: Sendable {
    private enum Hold { case held, released, expired }

    private let hold = Mutex(Hold.held)
    private let released = DispatchSemaphore(value: 0)

    init(_ queue: DispatchQueue, atMost limit: DispatchTimeInterval = .seconds(10)) async {
        await withCheckedContinuation { (held: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                held.resume()
                guard released.wait(timeout: .now() + limit) == .timedOut else { return }
                hold.withLock { if $0 == .held { $0 = .expired } }
            }
        }
    }

    @discardableResult
    func release() -> Bool {
        let wasHeld = hold.withLock { hold -> Bool in
            guard hold == .held else { return false }
            hold = .released
            return true
        }
        released.signal()
        return wasHeld
    }
}

func onAnotherThread(_ body: @escaping @Sendable () -> Void) -> SendableBox<Bool> {
    let returned = SendableBox(false)
    DispatchQueue.global().async {
        body()
        returned.mutate { $0 = true }
    }
    return returned
}
