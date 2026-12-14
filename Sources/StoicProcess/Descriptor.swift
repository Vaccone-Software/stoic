#if os(macOS)
internal import Darwin
internal import Dispatch
internal import Synchronization

final class Descriptor: Sendable {
    enum Kind { case read, write }

    let fd: Int32
    private let state: Mutex<State>

    private struct State {
        var source: (any DispatchSourceProtocol)?
        var watching = false
        var waiter: CheckedContinuation<Void, Never>?
        var closed = false
        var nudged = false
        var users = 0
    }

    init(_ fd: Int32, _ kind: Kind, queue: DispatchQueue) {
        self.fd = fd
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        if kind == .write { _ = fcntl(fd, F_SETNOSIGPIPE, 1) }
        let source: any DispatchSourceProtocol = switch kind {
        case .read: DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        case .write: DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        }
        source.setCancelHandler { _ = Darwin.close(fd) }
        state = Mutex(State(source: source))
        state.withLock { $0.source?.setEventHandler { [weak self] in self?.fired() } }
    }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { state -> Bool in
                    if state.closed || state.nudged || Task.isCancelled { return true }
                    state.waiter = waiter
                    if !state.watching, let source = state.source {
                        state.watching = true
                        source.resume()
                    }
                    return false
                }
                if resumeNow { waiter.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiter.take() }?.resume()
        }
    }

    deinit {
        close()
    }

    func nudge() {
        state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.nudged = true
            return state.waiter.take()
        }?.resume()
    }

    var isNudged: Bool { state.withLock { $0.nudged } }

    func use<R>(_ body: (Int32) -> R) -> R? {
        let open = state.withLock { state -> Bool in
            guard !state.closed else { return false }
            state.users += 1
            return true
        }
        guard open else { return nil }
        let result = body(fd)
        state.withLock { state in
            state.users -= 1
            Self.cancelIfDue(&state)
        }
        return result
    }

    func close() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.closed else { return nil }
            state.closed = true
            Self.cancelIfDue(&state)
            return state.waiter.take()
        }
        waiter?.resume()
    }

    private static func cancelIfDue(_ state: inout State) {
        guard state.closed, state.users == 0, let source = state.source else { return }
        state.source = nil
        if !state.watching {
            state.watching = true
            source.resume()
        }
        source.cancel()
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    private func fired() {
        state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.closed, let source = state.source else { return nil }
            if state.watching {
                state.watching = false
                source.suspend()
            }
            return state.waiter.take()
        }?.resume()
    }
}
#endif
