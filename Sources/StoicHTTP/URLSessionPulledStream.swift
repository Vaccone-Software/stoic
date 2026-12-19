#if canImport(Darwin)
internal import Foundation
internal import Synchronization

final class PulledTransfer: Sendable {
    private enum End: Sendable {
        case finished
        case failed(any Error)
    }

    private enum Phase: Sendable {
        case live
        case ending(End)
        case endDelivered
        case abandoned

        var isAbandoned: Bool {
            if case .abandoned = self { true } else { false }
        }
    }

    private enum Pump: Sendable {
        case opening
        case running(pump: Task<Void, Never>, data: URLSessionDataTask)
        case stopped
    }

    private struct State: Sendable {
        var reader: CheckedContinuation<Void, Never>?
        var waitingPump: CheckedContinuation<Void, Never>?
        var phase = Phase.live
        var pump = Pump.opening
        var reading = false
    }

    static let chunkBytes = 65_536
    static let linger = Duration.milliseconds(1)

    private let limit: Int
    private let capacity: Int
    private let chunk: Int
    private let statistics: StreamStatistics
    private let method: HTTPMethod
    private let ring: ByteRing

    private let written = Atomic<Int>(0)
    private let read = Atomic<Int>(0)
    private let wakeAt = Atomic<Int>(.max)
    private let pumpWaiting = Atomic<Bool>(false)
    private let ended = Atomic<Bool>(false)
    private let state = Mutex(State())

    init(limit: Int, capacity: Int, statistics: StreamStatistics, method: HTTPMethod) {
        self.limit = limit
        self.capacity = capacity
        chunk = min(Self.chunkBytes, capacity)
        self.statistics = statistics
        self.method = method
        ring = ByteRing(capacity: capacity)
    }

    func open(_ request: URLRequest, on session: URLSession) async throws -> HTTPURLResponse {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        let task = bytes.task
        guard let http = response as? HTTPURLResponse else {
            task.cancel()
            throw URLError(.badServerResponse)
        }
        if ResponseBody.willBeTransferred(method: method, status: http.statusCode), response.expectedContentLength > Int64(limit) {
            task.cancel()
            throw HTTPTransportError.responseTooLarge(limit: limit)
        }
        let pump = Task { await self.pump(bytes) }
        let abandoned = state.withLock { state -> Bool in
            if state.phase.isAbandoned { return true }
            if case .opening = state.pump { state.pump = .running(pump: pump, data: task) }
            return false
        }
        if abandoned {
            pump.cancel()
            task.cancel()
        }
        return http
    }

    @concurrent
    private func pump(_ bytes: URLSession.AsyncBytes) async {
        var stored = 0
        var slot = 0
        var end = End.finished
        do {
            for try await byte in bytes {
                if stored == limit {
                    end = .failed(HTTPTransportError.responseTooLarge(limit: limit))
                    bytes.task.cancel()
                    break
                }
                if stored - read.load(ordering: .sequentiallyConsistent) == capacity {
                    guard await waitForRoom(stored) else { break }
                }
                ring.store(byte, at: slot)
                slot += 1
                if slot == capacity { slot = 0 }
                stored += 1
                written.store(stored, ordering: .sequentiallyConsistent)
                if stored >= wakeAt.load(ordering: .sequentiallyConsistent) { wakeReader() }
            }
        } catch {
            end = .failed(error)
        }
        state.withLock { state in
            if case .live = state.phase { state.phase = .ending(end) }
            state.pump = .stopped
        }
        ended.store(true, ordering: .sequentiallyConsistent)
        wakeReader()
    }

    private func waitForRoom(_ stored: Int) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if state.phase.isAbandoned { return true }
                pumpWaiting.store(true, ordering: .sequentiallyConsistent)
                if stored - read.load(ordering: .sequentiallyConsistent) < capacity {
                    pumpWaiting.store(false, ordering: .sequentiallyConsistent)
                    return true
                }
                state.waitingPump = continuation
                statistics.noteBuffered(capacity)
                statistics.noteSuspension()
                return false
            }
            if now { continuation.resume() }
        }
        return !isAbandoned
    }

    private func wakePump() {
        let pump = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer {
                state.waitingPump = nil
                pumpWaiting.store(false, ordering: .sequentiallyConsistent)
            }
            return state.waitingPump
        }
        if let pump {
            statistics.noteResumption()
            pump.resume()
        }
    }

    private func wakeReader() {
        let reader = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer {
                state.reader = nil
                wakeAt.store(.max, ordering: .sequentiallyConsistent)
            }
            return state.reader
        }
        reader?.resume()
    }

    private func park(until target: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if state.phase.isAbandoned { return true }
                wakeAt.store(target, ordering: .sequentiallyConsistent)
                if written.load(ordering: .sequentiallyConsistent) >= target || ended.load(ordering: .sequentiallyConsistent) {
                    wakeAt.store(.max, ordering: .sequentiallyConsistent)
                    return true
                }
                state.reader = continuation
                return false
            }
            if now { continuation.resume() }
        }
    }

    private var isAbandoned: Bool { state.withLock { $0.phase.isAbandoned } }

    func next() async throws -> [UInt8]? {
        let second = state.withLock { state -> Bool in
            defer { state.reading = true }
            return state.reading
        }
        precondition(!second, "two tasks are reading one response body")
        defer { state.withLock { $0.reading = false } }
        return try await withTaskCancellationHandler {
            try await take()
        } onCancel: {
            abandon()
        }
    }

    private func take() async throws -> [UInt8]? {
        if isAbandoned { throw CancellationError() }
        let taken = read.load(ordering: .relaxed)
        while written.load(ordering: .sequentiallyConsistent) == taken {
            if ended.load(ordering: .sequentiallyConsistent) {
                if written.load(ordering: .sequentiallyConsistent) > taken { break }
                return try deliverEnd()
            }
            await park(until: taken + 1)
            if isAbandoned { throw CancellationError() }
        }
        if written.load(ordering: .sequentiallyConsistent) - taken < chunk, !ended.load(ordering: .sequentiallyConsistent) {
            let clock = ContinuousClock()
            let lingerEnds = clock.now.advanced(by: Self.linger)
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    guard (try? await clock.sleep(until: lingerEnds, tolerance: .zero)) != nil else { return }
                    self.wakeReader()
                }
                while written.load(ordering: .sequentiallyConsistent) - taken < chunk, !ended.load(ordering: .sequentiallyConsistent),
                    !isAbandoned, clock.now < lingerEnds
                {
                    await park(until: taken + chunk)
                }
                group.cancelAll()
            }
            if isAbandoned { throw CancellationError() }
        }
        let available = written.load(ordering: .sequentiallyConsistent) - taken
        statistics.noteBuffered(available)
        let count = min(available, chunk)
        let bytes = ring.copy(from: taken % capacity, count: count)
        read.store(taken + count, ordering: .sequentiallyConsistent)
        if pumpWaiting.load(ordering: .sequentiallyConsistent) { wakePump() }
        return bytes
    }

    private func deliverEnd() throws -> [UInt8]? {
        let end = try state.withLock { state throws(CancellationError) -> End? in
            switch state.phase {
            case .live:
                preconditionFailure("the end is delivered only once the pump has stopped")
            case .ending(let end):
                state.phase = .endDelivered
                return end
            case .endDelivered:
                return nil
            case .abandoned:
                throw CancellationError()
            }
        }
        if case .failed(let failure)? = end { throw failure }
        return nil
    }

    func abandon() {
        let (reader, waitingPump, running) = state.withLock { state in
            guard !state.phase.isAbandoned else {
                return (CheckedContinuation<Void, Never>?.none, CheckedContinuation<Void, Never>?.none, Pump.stopped)
            }
            state.phase = .abandoned
            defer {
                state.reader = nil
                state.waitingPump = nil
            }
            return (state.reader, state.waitingPump, state.pump)
        }
        reader?.resume()
        waitingPump?.resume()
        if case .running(let pump, let data) = running {
            pump.cancel()
            data.cancel()
        }
    }
}

// stoic:allow(unchecked-sendable): one writer and one reader, never at the same slot: PulledTransfer's atomic `written` and `read` order every access
@safe
final class ByteRing: @unchecked Sendable {
    let capacity: Int
    private let storage: UnsafeMutablePointer<UInt8>

    init(capacity: Int) {
        precondition(capacity > 0, "a ring needs room for at least one byte")
        self.capacity = capacity
        unsafe storage = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
    }

    deinit {
        unsafe storage.deallocate()
    }

    @inline(__always)
    func store(_ byte: UInt8, at slot: Int) {
        unsafe storage[slot] = byte
    }

    func copy(from start: Int, count: Int) -> [UInt8] {
        let first = min(count, capacity - start)
        return unsafe [UInt8](unsafeUninitializedCapacity: count) { buffer, initialized in
            unsafe buffer.baseAddress!.initialize(from: storage + start, count: first)
            if first < count { unsafe (buffer.baseAddress! + first).initialize(from: storage, count: count - first) }
            initialized = count
        }
    }
}
#endif
