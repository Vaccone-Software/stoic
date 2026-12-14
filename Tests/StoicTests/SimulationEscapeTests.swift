import Dispatch
@testable import Stoic
@testable import StoicTesting
import Synchronization
import Testing

enum EscapePhase: Hashable, Sendable { case idle, on }

struct EscapeScenarioError: Error, CustomStringConvertible {
    var description: String { "the scenario's own error" }
}

@Suite("Simulation escapes")
struct SimulationEscapeTests {
    static func recordedIssues(_ body: () async throws -> Void) async rethrows -> [String] {
        let messages = Mutex<[String]>([])
        try await withKnownIssue(isIntermittent: true) {
            try await body()
        } matching: { issue in
            messages.withLock { $0.append(issue.comments.map(\.rawValue).joined(separator: "\n")) }
            return true
        }
        return messages.withLock { $0 }
    }

    static let patient = SimulationLimits(stall: .seconds(10), quietStall: .seconds(5))

    @Test func aRunInsideTheSimulationIsDeterministicAndRecordsNothing() async throws {
        let run = try await simulate(seed: 4) { _ in
            try await Ambient.sleep(for: .seconds(5))
            return await withTaskGroup(of: Int.self) { group in
                for index in 0..<3 { group.addTask { index } }
                return await group.reduce(0, +)
            }
        }
        #expect(run.value == 3)
        #expect(run.isDeterministic)
        #expect(run.outsideArrivals == 0)
        #expect(run.report.leftover.isEmpty && run.report.stuck.isEmpty)
        #expect(!run.report.hasEscapes)
    }

    @Test func aTaskStartedWithTheAmbientExecutorIsNotAnEscape() async throws {
        let run = try await simulate(seed: 2) { _ in
            let task = Task(executorPreference: Ambient.current.taskExecutor) { () async throws -> Int in
                try await Ambient.sleep(for: .seconds(3))
                return 7
            }
            return try await task.value
        }
        #expect(run.value == 7)
        #expect(run.isDeterministic)
    }

    @Test(.timeLimit(.minutes(1))) func anUnstructuredTaskThatSleepsOnTheAmbientClockNoLongerStalls() async throws {
        for limits in [SimulationLimits.standard, SimulationLimits(quietStall: .seconds(1))] {
            for seed in 0..<8 as Range<UInt64> {
                let run = try await simulate(seed: seed, limits: limits, allowEscapes: true) { _ in
                    let task = Task { () async throws -> Int in
                        try await Ambient.sleep(for: .seconds(3))
                        return 1
                    }
                    return try await task.value
                }
                #expect(run.value == 1)
                #expect(run.elapsed >= .seconds(3))
                #expect(run.report.outsideSleeps >= 1, "seed \(seed)")
                #expect(!run.isDeterministic)
            }
        }
    }

    @Test func anUnstructuredTaskThatSleepsOnTheAmbientClockIsReportedAsAnEscape() async throws {
        let issues = try await Self.recordedIssues {
            _ = try await simulate(seed: 1, limits: Self.patient) { _ in
                let task = Task { () async throws -> Int in
                    try await Ambient.sleep(for: .seconds(3))
                    return 1
                }
                return try await task.value
            }
        }
        #expect(issues.count == 1)
        let message = issues.first ?? ""
        #expect(message.contains("simulation with seed 1"))
        #expect(message.contains("work escaped the simulation"))
        #expect(message.contains("unstructured Task"))
        #expect(message.contains("Task.detached"))
        #expect(message.contains("DispatchQueue"))
        #expect(message.contains("Timer"))
        #expect(message.contains("real clock"))
        #expect(message.contains("Ambient.current.taskExecutor"))
        #expect(message.contains("Ambient.sleep(for:)"))
        #expect(message.contains("allowEscapes: true"))
    }

    @Test func aDetachedTaskOnARealClockIsReported() async throws {
        let run = try await simulate(seed: 0, limits: Self.patient, allowEscapes: true) { _ in
            let task = Task.detached { () async throws -> Int in
                try await Task.sleep(for: .milliseconds(5))
                return 2
            }
            return try await task.value
        }
        #expect(run.value == 2)
        #expect(run.report.outsideJobs >= 1)
        #expect(!run.isDeterministic)
    }

    @Test func dispatchIsReported() async throws {
        let run = try await simulate(seed: 0, limits: Self.patient, allowEscapes: true) { _ in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) { continuation.resume() }
            }
            return 3
        }
        #expect(run.value == 3)
        #expect(run.report.outsideJobs >= 1)
        #expect(!run.isDeterministic)
    }

    @Test func aRealClockSleepIsReported() async throws {
        let issues = try await Self.recordedIssues {
            _ = try await simulate(seed: 0, limits: Self.patient) { _ in
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(issues.count == 1)
    }

    @Test func workLeftRunningIsReportedAsALeak() async throws {
        let issues = try await Self.recordedIssues {
            _ = try await simulate(seed: 0, schedule: .uniform) { _ in
                let machine = StateMachine<EscapePhase, EscapePhase>(initial: .idle, label: "escape.leak") { _, to in .to(to) }
                machine.whileIn(.on, label: "humming") { _ in
                    try? await Ambient.sleep(for: .seconds(3600))
                }
                machine.send(.on)
                await Task.yield()
                return machine
            }
        }
        #expect(issues.count == 1)
        let message = issues.first ?? ""
        #expect(message.contains("escape.leak.humming"))
        #expect(message.contains("still running when the body returned"))
        #expect(message.contains("allowEscapes: true"))
    }

    @Test func allowEscapesSilencesTheIssueButNotTheReport() async throws {
        let run = try await simulate(seed: 0, limits: Self.patient, allowEscapes: true) { _ in
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(run.report.hasEscapes)
        #expect(run.report.description.contains("allowEscapes: true"))
        #expect(!run.isDeterministic)
    }

    @Test func aCleanReportSaysSo() async throws {
        let run = try await simulate(seed: 0) { _ in 1 }
        #expect(run.report.description.contains("nothing escaped"))
    }

    private final class Window: Sendable {
        let published = Atomic<Bool>(false)
        let armed = Atomic<Bool>(true)
        let suspended = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
    }

    @Test func theExecutorOutlivesTheEnqueueThatHandsItsLastJobToTheDriver() async throws {
        let window = Window()
        let run = try await simulate(seed: 3, limits: Self.patient, allowEscapes: true) { _ in
            let executor = try #require(Ambient.current.taskExecutor as? SimulationExecutor)
            let driver = currentThreadID()
            executor.afterPublishing.withLock {
                $0 = .init {
                    guard currentThreadID() != driver, window.armed.exchange(false, ordering: .acquiringAndReleasing) else { return }
                    window.published.store(true, ordering: .releasing)
                    window.release.wait()
                }
            }
            let spinner = Task(executorPreference: executor) {
                window.suspended.signal()
                while !window.published.load(ordering: .acquiring) { await Task.yield() }
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    window.suspended.wait()
                    continuation.resume()
                    window.finished.signal()
                }
            }
            await spinner.value
            return 1
        }
        #expect(run.value == 1)
        window.release.signal()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                window.finished.wait()
                continuation.resume()
            }
        }
    }

    @Test func manySeedsRecordOneIssueNotOnePerSeed() async throws {
        let issues = try await Self.recordedIssues {
            try await simulate(seeds: 0..<12, limits: Self.patient) { _ in
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        #expect(issues.count == 1)
        #expect(issues.first?.contains("simulation with seed 0") == true)
        #expect(issues.first?.contains("the other 11 seeds") == true)
    }

    @Test func manySeedsMayAllowEscapes() async throws {
        try await simulate(seeds: 0..<3, limits: Self.patient, allowEscapes: true) { _ in
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func aFailureKindCanBePrinted() async throws {
        let threw = await #expect(throws: SimulationFailure.self) {
            _ = try await simulate(seed: 0) { _ in throw EscapeScenarioError() }
        }
        #expect(threw?.kind.name == "threw")
        #expect(String(describing: threw!.kind) == "threw the scenario's own error")

        let stalled = await #expect(throws: SimulationFailure.self) {
            _ = try await simulate(seed: 0, limits: .init(quietStall: .milliseconds(10))) { _ in
                await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            }
        }
        #expect(stalled?.kind.name == "stalled")
        #expect(String(describing: stalled!.kind).hasPrefix("stalled"))

        let livelock = await #expect(throws: SimulationFailure.self) {
            _ = try await simulate(seed: 0, limits: .init(virtualTime: .seconds(10))) { _ in
                while true { try await Ambient.sleep(for: .seconds(1)) }
            }
        }
        #expect(livelock?.kind.name == "virtual time limit")
        #expect(String(describing: livelock!.kind) == "virtual time limit")
    }
}
