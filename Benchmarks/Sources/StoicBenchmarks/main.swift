import Darwin
import Foundation
import Stoic
import StoicFuzzy
import Synchronization

let allocationCount = Atomic<Int>(0)

typealias MallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

func installAllocationCounter() {
    let hook: MallocLogger = { type, _, _, _, _, _ in
        if type & 2 != 0 { allocationCount.add(1, ordering: .relaxed) }
    }
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else {
        fatalError("malloc_logger is not available; allocations cannot be counted")
    }
    symbol.assumingMemoryBound(to: MallocLogger?.self).pointee = hook
}

struct Measurement {
    let name: String
    let nanoseconds: Double
    let median: Int
    let mean: Double
}

let collected = Mutex<[Measurement]>([])

func measure(_ name: String, iterations: Int = 200_000, _ body: () async throws -> Void) async rethrows {
    let clock = ContinuousClock()
    var counts = UnsafeMutableBufferPointer<Int>.allocate(capacity: iterations)
    counts.initialize(repeating: 0)
    defer { counts.deallocate() }
    var best = Duration.seconds(3600)
    var fewest = Double.infinity
    var least = Int.max
    for _ in 0..<3 {
        var total = 0
        let start = clock.now
        for call in 0..<iterations {
            let before = allocationCount.load(ordering: .relaxed)
            try await body()
            let allocated = allocationCount.load(ordering: .relaxed) - before
            counts[call] = allocated
            total += allocated
        }
        best = min(best, start.duration(to: clock.now))
        fewest = min(fewest, Double(total) / Double(iterations))
        counts.sort()
        least = min(least, counts[(iterations - 1) / 2])
    }
    let nanoseconds = Double(best.components.seconds) * 1e9 + Double(best.components.attoseconds) / 1e9
    let measurement = Measurement(
        name: name, nanoseconds: nanoseconds / Double(iterations), median: least, mean: fewest)
    collected.withLock { $0.append(measurement) }
}

struct Failure: Error {}

struct Project {
    let name: String
    let folder: String

    static let words = [
        "atlas", "beacon", "cedar", "delta", "ember", "falcon", "garnet", "harbor", "indigo", "juniper",
        "kestrel", "lantern", "meadow", "nimbus", "orchid", "pylon", "quartz", "raven", "summit", "tundra",
        "umber", "vertex", "willow", "yonder", "zephyr",
    ]

    static let corpus: [Project] = (0..<1_000).map { offset in
        if offset == 900 { return Project(name: "Lodestar", folder: "~/Developer/lodestar") }
        let first = words[offset % words.count]
        let second = words[(offset / words.count) % words.count]
        let parent = words[(offset * 7) % words.count]
        return Project(name: "\(first) \(second)", folder: "~/Developer/\(parent)/\(first)-\(second)-\(offset)")
    }
}

installAllocationCounter()

try await withAmbient({ $0.instrumentation = NoInstrumentation() }) {
    await measure("Ambient.current") { _ = Ambient.current.clock }

    let semaphore = AsyncSemaphore(permits: 8, label: "bench")
    try await measure("AsyncSemaphore.withPermit (uncontended)") {
        try await semaphore.withPermit { () throws(Never) in }
    }

    let breaker = CircuitBreaker(label: "bench")
    try await measure("CircuitBreaker.execute (closed, success)") {
        try await breaker.execute { () throws(Failure) in }
    }

    let counting = CircuitBreaker(label: "bench", .init(window: .calls(10_000), minimumCalls: 10_000))
    for _ in 0..<10_000 { try await counting.execute { () throws(Failure) in } }
    try await measure("CircuitBreaker.execute (closed, .calls(10_000) window)") {
        try await counting.execute { () throws(Failure) in }
    }

    var stepper = Schedule.exponential(base: .milliseconds(100)).makeStepper(random: RandomSource.seeded(1).generator())
    await measure("Schedule step (exponential, jittered)", iterations: 1_000_000) {
        _ = stepper.next(elapsed: .zero)
    }

    try await measure("retry, first attempt succeeds", iterations: 100_000) {
        _ = try await retry(.fixed(.seconds(1)).attempts(3), budget: .unlimited) { _ throws(Failure) in 1 }
    }

    let remoteRead = Backend.remote("bench.remote").readOnly("read")
    try await measure("perform, first attempt succeeds (remote)", iterations: 100_000) {
        _ = try await remoteRead.perform { _ throws(Failure) in 1 }
    }
    let localWrite = Backend.local("bench.local").idempotent("write")
    try await measure("perform, first attempt succeeds (local)", iterations: 100_000) {
        _ = try await localWrite.perform { _ throws(Failure) in 1 }
    }

    await measure("withScope, one finalizer", iterations: 50_000) {
        await withScope { scope in scope.onExit { _ in } }
    }

    let machine = StateMachine<Int, Int>(initial: 0, label: "bench", historyLimit: 1) { state, _ in .to(state &+ 1) }
    await measure("StateMachine.send", iterations: 200_000) { machine.send(1) }

    let recording = StateMachine<Int, Int>(initial: 0, label: "bench") { state, _ in .to(state &+ 1) }
    await measure("StateMachine.send (history of 64)", iterations: 200_000) { recording.send(1) }

    try await measure("withTimeout, completes at once", iterations: 20_000) {
        try await withTimeout(.seconds(10)) { () throws(Failure) in }
    }

    let projects = Project.corpus
    await measure("FuzzyIndex.init (1,000 items, 2 fields)", iterations: 300) {
        _ = FuzzyIndex(projects) { [$0.name, $0.folder] }
    }

    let index = FuzzyIndex(projects) { [$0.name, $0.folder] }
    await measure("FuzzyIndex.search (empty query, 1,000 items)", iterations: 3_000) {
        _ = index.search("")
    }

    let keystrokes = (1..."lodestar".count).map { String("lodestar".prefix($0)) }
    await measure("FuzzyIndex.search (typing lodestar, 8 searches)", iterations: 100) {
        for query in keystrokes { _ = index.search(query) }
    }
    await measure("FuzzyIndex.search (typing lodestar, 8 searches, limit 20)", iterations: 100) {
        for query in keystrokes { _ = index.search(query, limit: 20) }
    }
}

let results = collected.withLock { $0 }

func rounded(_ value: Double, places: Double = 1) -> Double {
    let scale = pow(10, places)
    return (value * scale).rounded() / scale
}

print("Stoic hot paths (release build, best of 3)\n")
for result in results {
    let padding = String(repeating: " ", count: max(1, 44 - result.name.count))
    print(
        result.name + padding
            + "\(rounded(result.nanoseconds)) ns    \(result.median) allocations (mean \(rounded(result.mean, places: 2)))")
}

let arguments = CommandLine.arguments.dropFirst()

let schedulerAllowance: [String: Int] = [
    "withTimeout, completes at once": 2,
    "perform, first attempt succeeds (remote)": 2,
    "perform, first attempt succeeds (local)": 2,
]

if let flag = arguments.first, let path = arguments.dropFirst().first {
    let url = URL(fileURLWithPath: path)
    switch flag {
    case "--record":
        let record = Dictionary(uniqueKeysWithValues: results.map { ($0.name, $0.median) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try (encoder.encode(record) + Data("\n".utf8)).write(to: url)
        print("\nrecorded median allocations for \(results.count) paths in \(path)")
    case "--check":
        let record = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: url))
        var regressions: [String] = []
        var improvements: [String] = []
        for result in results {
            guard let recorded = record[result.name] else {
                regressions.append("\(result.name): no recorded median allocation count; record one with --record")
                continue
            }
            let allowance = schedulerAllowance[result.name] ?? 0
            if result.median > recorded + allowance {
                let allowed = allowance > 0 ? " (+\(allowance) allowed)" : ""
                regressions.append(
                    "\(result.name): median \(result.median) allocations per call, recorded \(recorded)\(allowed)")
            } else if result.median < recorded {
                improvements.append("\(result.name): median \(result.median) allocations per call, recorded \(recorded)")
            }
        }
        for name in record.keys where !results.contains(where: { $0.name == name }) {
            regressions.append("\(name): recorded, but no longer measured; record again with --record")
        }
        if !improvements.isEmpty {
            print("\nFewer allocations than recorded; ratchet the record down with --record (on an idle machine):")
            improvements.forEach { print("  \($0)") }
        }
        if !regressions.isEmpty {
            print("\nAllocation regressions:")
            regressions.forEach { print("  \($0)") }
            exit(1)
        }
        print("\nmedian allocations within the record for all \(results.count) paths")
    default:
        print("usage: StoicBenchmarks [--check <file> | --record <file>]")
        exit(2)
    }
}
