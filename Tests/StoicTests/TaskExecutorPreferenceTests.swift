import Dispatch
@testable import Stoic
import StoicTesting
import Testing

final class QueueExecutor: TaskExecutor {
    let queue = DispatchQueue(label: "test.executor")
    let key = DispatchSpecificKey<Bool>()

    init() {
        queue.setSpecific(key: key, value: true)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = unsafe asUnownedTaskExecutor()
        queue.async { unsafe job.runSynchronously(on: executor) }
    }

    var isCurrent: Bool { DispatchQueue.getSpecific(key: key) == true }
}

@Suite("Task executor preference")
struct TaskExecutorPreferenceTests {
    @Test func everyTaskStoicStartsPrefersTheAmbientExecutor() async throws {
        let executor = QueueExecutor()
        let onExecutor = SendableBox<[String: Bool]>([:])
        @Sendable func probe(_ name: String) { onExecutor.mutate { $0[name] = executor.isCurrent } }

        try await withAmbient({ $0.taskExecutor = executor }) {
            enum Light: Hashable, Sendable { case off, on }
            let machine = StateMachine<Light, Light>(initial: .off, label: "light") { _, to in .to(to) }
            let ran = AsyncGate()
            machine.whileIn(.on, label: "probe") { _ in probe("state work"); ran.open() }
            machine.send(.on)
            await ran.wait()

            let slot = TaskSlot<Void, Never>(label: "probe")
            let owner = SlotOwner()
            let delivered = AsyncGate()
            await SlotCaller().run(slot, for: owner) { probe("slot work") } deliver: { _, _ in delivered.open() }
            await delivered.wait()

            let supervisor = Supervisor(label: "probe") {
                Child("child", restart: .temporary) { _ in probe("supervised child") }
            }
            try await supervisor.run()

            try await ExpiringWork().run { probe("expiring work") }
        }
        #expect(onExecutor.value == [
            "state work": true, "slot work": true, "supervised child": true, "expiring work": true,
        ])
    }

    @Test func withoutAPreferenceTasksRunWhereTheyAlwaysDid() async {
        let executor = QueueExecutor()
        let ran = AsyncGate()
        let onExecutor = SendableBox<Bool?>(nil)
        let slot = TaskSlot<Void, Never>(label: "probe")
        let owner = SlotOwner()
        await SlotCaller().run(slot, for: owner) { onExecutor.mutate { $0 = executor.isCurrent } } deliver: { _, _ in ran.open() }
        await ran.wait()
        #expect(onExecutor.value == false)
    }
}
