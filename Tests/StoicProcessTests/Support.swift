import Dispatch
import Synchronization

/// A value shared between test tasks behind a lock.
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

/// A task executor that runs its jobs one at a time on a queue of its own,
/// so a test can wait until what it woke has run as far as it can.
final class QueueExecutor: TaskExecutor, Sendable {
    private let queue = DispatchQueue(label: "test.queue-executor")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = unsafe asUnownedTaskExecutor()
        // unsafe: each job is run exactly once, on this executor, as the
        // runtime requires of every executor.
        queue.async { unsafe job.runSynchronously(on: executor) }
    }

    /// Returns once every job enqueued before the call has run.
    func settle() {
        queue.sync {}
    }
}
