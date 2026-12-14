#if os(macOS)
import Foundation
import Stoic
@testable import StoicXPC
import StoicTesting
import Synchronization
import Testing

func eventually(
    timeout: Duration = .seconds(10),
    _ message: @autoclosure () -> String = "the condition never became true",
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () -> Bool
) async {
    let clock = ContinuousClock()
    let limit = clock.now.advanced(by: timeout)
    while !condition() {
        if clock.now >= limit {
            Issue.record(Comment(rawValue: message()), sourceLocation: sourceLocation)
            return
        }
        do {
            try await clock.sleep(for: .milliseconds(1))
        } catch {
            return
        }
    }
}

extension RecordingInstrumentation {
    func count(_ name: EventName) -> Int { events(named: name).count }
}

extension Event {
    func text(_ key: String) -> String? {
        if case .string(let value)? = self[key] { value } else { nil }
    }

    func flag(_ key: String) -> Bool? {
        if case .bool(let value)? = self[key] { value } else { nil }
    }
}

struct Declined: Error, Codable, Sendable, Equatable {
    var why: String
}

enum Probe {
    static let backend = Backend.system("xpc.tests")

    static let echo = XPCMethod<String, String, Never>(backend.readOnly("echo"))
    static let store = XPCMethod<String, String, Never>(backend.idempotent("store"))
    static let charge = XPCMethod<String, String, Never>(backend.notRepeatable("charge"))
    static let decline = XPCMethod<String, String, Declined>(backend.readOnly("decline"))
    static let hang = XPCMethod<XPCEmpty, XPCEmpty, Never>(backend.readOnly("hang", length: .long))
    static let slow = XPCMethod<XPCEmpty, String, Never>(backend.readOnly("slow", length: .long))
    static let wedge = XPCMethod<XPCEmpty, XPCEmpty, Never>(
        backend.readOnly("wedge", length: .long), ifStuck: .endService(after: .seconds(1)))
    static let keyed = XPCMethod<String, String, Never>(backend.keyed("keyed"))
    static let load = XPCMethod<String, String, Never>(backend.idempotent("load"))
    static let unload = XPCMethod<String, String, Never>(backend.idempotent("unload"))
    static let missing = XPCMethod<XPCEmpty, XPCEmpty, Never>(backend.readOnly("missing"))
    static let mistyped = XPCMethod<Int, String, Never>(backend.readOnly("mistyped"))
    static let mistypedHost = XPCMethod<String, String, Never>(backend.readOnly("mistyped"))
}

final class Flag: Sendable {
    private let state = Mutex(false)

    var isSet: Bool {
        state.withLock { $0 }
    }

    func set() {
        state.withLock { $0 = true }
    }
}

final class Control: Sendable {
    private let seen = Mutex<[String: Int]>([:])
    let pause = TestGate()

    func note(_ event: String) {
        seen.withLock { $0[event, default: 0] += 1 }
    }

    func count(_ event: String) -> Int {
        seen.withLock { $0[event] ?? 0 }
    }

    static func untilCancelled() async {
        let gate = TestGate()
        await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            gate.open()
        }
    }
}

func makeHost(_ control: Control, build: String, policy: XPCHostPolicy) -> XPCHost {
    let host = XPCHost(build: build, policy: policy)
    host.handle(Probe.echo) { text, _ in
        control.note("echo")
        return text
    }
    host.handle(Probe.store) { text, _ in
        control.note("store")
        if control.count("store") == 1 { await control.pause.wait() }
        return text
    }
    host.handle(Probe.charge) { text, _ in
        control.note("charge")
        await control.pause.wait()
        return text
    }
    host.handle(Probe.decline) { text, _ throws(Declined) in
        control.note("decline")
        throw Declined(why: text)
    }
    host.handle(Probe.hang) { _, _ in
        control.note("hang")
        await Control.untilCancelled()
        control.note("hang.cancelled")
        return XPCEmpty()
    }
    host.handle(Probe.slow) { _, _ in
        control.note("slow")
        await control.pause.wait()
        return "late"
    }
    host.handle(Probe.wedge) { _, _ in
        control.note("wedge")
        await control.pause.wait()
        return XPCEmpty()
    }
    host.handle(Probe.keyed) { _, context in
        context.idempotencyKey?.rawValue ?? "no key"
    }
    host.handle(Probe.load) { [weak host] model, _ in
        host?.hold(model)
        return model
    }
    host.handle(Probe.unload) { [weak host] model, _ in
        host?.release(model)
        return model
    }
    host.handle(Probe.mistypedHost) { text, _ in text }
    return host
}

final class HoldingExecutor: TaskExecutor, Sendable {
    private struct State {
        var held: [UnownedJob] = []
        var holding = false
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "test.holding-executor")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let runNow = state.withLock { state -> Bool in
            if !state.holding { return true }
            state.held.append(job)
            return false
        }
        if runNow { run(job) }
    }

    func hold() {
        state.withLock { $0.holding = true }
    }

    func release() {
        let held = state.withLock { state -> [UnownedJob] in
            state.holding = false
            defer { state.held = [] }
            return state.held
        }
        for job in held { run(job) }
    }

    private func run(_ job: UnownedJob) {
        let executor = unsafe asUnownedTaskExecutor()
        queue.async { unsafe job.runSynchronously(on: executor) }
    }
}

struct Rig {
    let clock: TestClock
    let events: RecordingInstrumentation
    let control: Control
    let service: XPCSimulatedService
    let peer: XPCPeer

    func start<Request, Reply, Failure>(
        _ method: XPCMethod<Request, Reply, Failure>, _ request: Request, ifRunning: Bool = false
    ) -> Task<Reply, any Error> {
        let peer = peer
        return Task { try await peer.call(method, request, ifRunning: ifRunning) }
    }

    func failure<Reply, Failure>(of task: Task<Reply, any Error>, _: Failure.Type) async -> OperationError<XPCCallError<Failure>>? {
        switch await task.result {
        case .success: nil
        case .failure(let error): error as? OperationError<XPCCallError<Failure>>
        }
    }

    func value<Reply>(of task: Task<Reply, any Error>, limit: Int = 30) async throws -> Reply {
        let done = Flag()
        let watcher = Task {
            _ = await task.result
            done.set()
        }
        let real = ContinuousClock()
        for _ in 0..<limit where !done.isSet {
            await clock.advance(by: .seconds(1))
            let until = real.now.advanced(by: .milliseconds(50))
            while !done.isSet, real.now < until {
                do {
                    try await real.sleep(for: .milliseconds(1))
                } catch {
                    break
                }
            }
        }
        await watcher.value
        return try await task.value
    }

    func passBackoff(after count: Int) async {
        await eventually("attempt \(count) never failed") { events.count("retry.attempt_failed") >= count }
        await advance(by: .seconds(1))
    }

    func advance(
        by duration: Duration, expecting: Bool = true, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        if expecting {
            await eventually(timeout: .seconds(5), "nothing due within \(duration) went to sleep", sourceLocation: sourceLocation) {
                clock.pendingDeadlines.contains { clock.now.duration(to: $0) <= duration }
            }
        }
        await clock.advance(by: duration)
    }
}

func withRig(
    build: String = "1",
    hostBuild: String = "1",
    policy: XPCPeerPolicy = XPCPeerPolicy(endGrace: .seconds(2), killGrace: .seconds(1)),
    host hostPolicy: XPCHostPolicy = XPCHostPolicy(watchdogGrace: .seconds(1)),
    exitLag: Duration = .zero,
    permitsKill: Bool = true,
    peerExecutor: (any TaskExecutor)? = nil,
    _ body: (Rig) async throws -> Void
) async throws {
    let clock = TestClock()
    let events = RecordingInstrumentation()
    try await withTestAmbient(clock: clock, seed: 7, events: events) { () async throws in
        let control = Control()
        let service = XPCSimulatedService(exitLag: exitLag, permitsKill: permitsKill) {
            makeHost(control, build: hostBuild, policy: hostPolicy)
        }
        let peer = await withAmbient({ $0.taskExecutor = peerExecutor ?? $0.taskExecutor }) {
            XPCPeer(service: "xpc.tests", build: build, policy: policy, transport: service)
        }
        defer {
            peer.shutdown()
            control.pause.open()
        }
        try await body(Rig(clock: clock, events: events, control: control, service: service, peer: peer))
    }
}
#endif
