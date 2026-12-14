internal import Synchronization

final class AdmissionGate: Sendable {
    let label: String
    let capacity: Int
    let caps: [Int]
    let waiterLimit: Int

    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Rejection?, Never>
    }

    private struct State {
        var held = [0, 0, 0, 0]
        var queues: [[Waiter]] = [[], [], [], []]
        var waiting = [0, 0, 0, 0]
        var arrivals = Arrivals<Int, Rejection>()
        var nextID: UInt64 = 0

        func admits(_ rank: Int, caps: [Int]) -> Bool {
            var atOrBelow = 0
            for level in 0..<4 {
                atOrBelow += held[level]
                if level >= rank, atOrBelow + 1 > caps[level] { return false }
            }
            return true
        }

        func isArriving(atLeast rank: Int) -> Bool {
            arrivals.onTheirWay.contains { $0.tag >= rank }
        }

        mutating func grant(caps: [Int]) -> [Waiter] {
            var granted: [Waiter] = []
            var progress = true
            while progress {
                progress = false
                for rank in stride(from: 3, through: 0, by: -1) where admits(rank, caps: caps) {
                    if let head = queues[rank].first {
                        let earlierStillArriving = arrivals.onTheirWay.contains { $0.tag == rank && $0.id < head.id }
                        if earlierStillArriving { return granted }
                        granted.append(queues[rank].removeFirst())
                        held[rank] += 1
                        waiting[rank] -= 1
                        progress = true
                        break
                    }
                    if arrivals.onTheirWay.contains(where: { $0.tag == rank }) { return granted }
                }
            }
            return granted
        }
    }

    private let state = Mutex(State())

    init(label: String, capacity: Int, caps: [Int], waiterLimit: Int) {
        precondition(caps.count == 4 && caps.allSatisfy { $0 >= 1 && $0 <= capacity }, "admission caps must be within the capacity")
        self.label = label
        self.capacity = capacity
        self.caps = caps
        self.waiterLimit = waiterLimit
    }

    var isIdle: Bool {
        state.withLock { state in state.held.allSatisfy { $0 == 0 } && state.waiting.allSatisfy { $0 == 0 } }
    }

    var held: [Int] {
        state.withLock { $0.held }
    }

    var waiting: [Int] {
        state.withLock { $0.waiting }
    }

    var queued: [Int] {
        state.withLock { $0.queues.map(\.count) }
    }

    nonisolated(nonsending) func acquire(rank: Int) async -> Rejection? {
        if Task.isCancelled {
            return Rejection(CancellationCause.current == .deadline ? .deadlineExceeded : .cancelled, label: label)
        }
        enum Admission { case granted, full, wait(UInt64) }
        let admission = state.withLock { state -> Admission in
            if state.queues[rank].isEmpty, !state.isArriving(atLeast: rank), state.admits(rank, caps: caps) {
                state.held[rank] += 1
                return .granted
            }
            if state.waiting[rank] >= waiterLimit { return .full }
            defer { state.nextID += 1 }
            state.arrivals.begin(state.nextID, tag: rank)
            state.waiting[rank] += 1
            return .wait(state.nextID)
        }
        let id: UInt64
        switch admission {
        case .granted: return nil
        case .full: return Rejection(.bulkheadFull, label: label)
        case .wait(let ticket): id = ticket
        }
        defer {
            let granted = state.withLock { state -> [Waiter] in
                guard state.arrivals.forget(id) != nil else { return [] }
                state.waiting[rank] -= 1
                return state.grant(caps: caps)
            }
            for waiter in granted { waiter.continuation.resume(returning: nil) }
        }
        await FaultPoint.hit("admission.arriving")
        let deadline = Deadline.current
        if let deadline, deadline.hasPassed {
            return Rejection(.deadlineExceeded, label: label)
        }
        return await withTaskGroup(of: Void.self) { group in
            if let deadline {
                group.addTask {
                    do {
                        try await deadline.clock.sleep(until: deadline.instant, tolerance: nil)
                        self.leave(id, because: Rejection(.deadlineExceeded, label: self.label))
                    } catch {}
                }
            }
            let waited = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Rejection?, Never>) in
                    enqueue(Waiter(id: id, continuation: continuation), rank: rank)
                }
            } onCancel: {
                leave(id, because: Rejection(.cancelled, label: label))
            }
            group.cancelAll()
            if waited?.reason == .cancelled, CancellationCause.current == .deadline {
                return Rejection(.deadlineExceeded, label: label)
            }
            return waited
        }
    }

    func release(rank: Int) {
        let granted = state.withLock { state -> [Waiter] in
            precondition(state.held[rank] > 0, "AdmissionGate \(label): released a slot it does not hold")
            state.held[rank] -= 1
            return state.grant(caps: caps)
        }
        for waiter in granted { waiter.continuation.resume(returning: nil) }
    }

    private func enqueue(_ waiter: Waiter, rank: Int) {
        let (rejection, granted) = state.withLock { state -> (Rejection?, [Waiter]) in
            if let rejection = state.arrivals.arrive(waiter.id) {
                return (rejection, [])
            }
            let index = state.queues[rank].lastIndex { $0.id < waiter.id }.map { $0 + 1 } ?? 0
            state.queues[rank].insert(waiter, at: index)
            return (nil, state.grant(caps: caps))
        }
        if let rejection { waiter.continuation.resume(returning: rejection) }
        for waiter in granted { waiter.continuation.resume(returning: nil) }
    }

    private func leave(_ id: UInt64, because rejection: Rejection) {
        let (waiter, granted) = state.withLock { state -> (Waiter?, [Waiter]) in
            for rank in 0..<4 {
                if let index = state.queues[rank].firstIndex(where: { $0.id == id }) {
                    state.waiting[rank] -= 1
                    return (state.queues[rank].remove(at: index), [])
                }
            }
            if let arrived = state.arrivals.leave(id, because: rejection) {
                state.waiting[arrived] -= 1
                return (nil, state.grant(caps: caps))
            }
            return (nil, [])
        }
        waiter?.continuation.resume(returning: rejection)
        for waiter in granted { waiter.continuation.resume(returning: nil) }
    }
}
