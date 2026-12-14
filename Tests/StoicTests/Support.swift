import Dispatch
import Foundation
import Synchronization

let testScale: Int = {
    ProcessInfo.processInfo.environment["STOIC_TEST_SCALE"].flatMap(Int.init).map { max(1, $0) } ?? 1
}()

let underSanitizer: Bool = {
    #if canImport(Darwin)
    let everywhere = unsafe UnsafeMutableRawPointer(bitPattern: -2)
    #else
    let everywhere: UnsafeMutableRawPointer? = nil
    #endif
    return unsafe dlsym(everywhere, "__tsan_init") != nil || dlsym(everywhere, "__asan_init") != nil
}()

struct ProgramRun: Sendable {
    let status: Int32
    let output: String
}

func runOffThePool(_ executable: URL, _ arguments: [String], timeout: Duration = .seconds(180)) async throws -> ProgramRun? {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let program = RunningProgram(process)
    let pending = SendableBox<CheckedContinuation<ProgramRun?, Never>?>(nil)
    @Sendable func settle(_ run: ProgramRun?) -> Bool {
        guard let continuation = pending.mutate({ waiting -> CheckedContinuation<ProgramRun?, Never>? in
            defer { waiting = nil }
            return waiting
        }) else { return false }
        continuation.resume(returning: run)
        return true
    }
    return await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<ProgramRun?, Never>) in
            pending.mutate { $0 = continuation }
            Thread {
                let output = pipe.fileHandleForReading.readDataToEndOfFile()
                program.process.waitUntilExit()
                _ = settle(ProgramRun(status: program.process.terminationStatus,
                                      output: String(decoding: output, as: UTF8.self)))
            }.start()
            let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                if settle(nil) { program.process.terminate() }
            }
        }
    } onCancel: {
        if settle(nil) { program.process.terminate() }
    }
}

private final class RunningProgram: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}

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

@discardableResult
func eventually(within limit: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: limit)
    while !condition() {
        if clock.now >= deadline { return false }
        try? await clock.sleep(for: .milliseconds(1))
    }
    return true
}

func holdsThroughout(for window: Duration = .milliseconds(30), _ invariant: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: window)
    while clock.now < end {
        if !invariant() { return false }
        try? await clock.sleep(for: .milliseconds(1))
    }
    return invariant()
}
