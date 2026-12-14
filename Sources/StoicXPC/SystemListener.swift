#if os(macOS)
internal import Darwin
internal import Stoic
internal import Dispatch
internal import Foundation
internal import Synchronization
internal import XPC

enum SystemListener {
    static let exitQueue = DispatchQueue(label: "stoic.xpc.exit")

    static let watchdogQueue = DispatchQueue(label: "stoic.xpc.watchdog")

    static let exitDrain: UInt32 = 250_000

    static func run(_ host: XPCHost, service: String) -> Never {
        let exit = host.policy.exit
        host.attach(HostRuntime(
            pid: getpid(),
            exit: { code in
                exitQueue.async {
                    usleep(exitDrain)
                    exit(code)
                }
            },
            watch: { _ in }
        ))
        let watchdog = DispatchSource.makeTimerSource(queue: watchdogQueue)
        watchdog.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500), leeway: .milliseconds(100))
        watchdog.setEventHandler { host.checkWatchdog() }
        watchdog.resume()
        let listener: XPCListener
        do {
            listener = try XPCListener(service: service) { request in
                let session = host.openSession()
                return request.accept(
                    incomingMessageHandler: { (message: XPCReceivedMessage) -> (any Encodable)? in
                        host.receive(SystemMessage(message), on: session)
                        return nil
                    },
                    cancellationHandler: { _ in host.sessionEnded(session) }
                )
            }
        } catch {
            host.report("xpc.host_exiting", .error, label: nil, [
                .init("reason", .string("no listener for \(service)"), privacy: .public), .init("error", .error(error)),
            ])
            exit(1)
        }
        withExtendedLifetime((listener, watchdog)) { dispatchMain() }
    }
}

// stoic:allow(unchecked-sendable): the message is decoded only on the listener's queue, before it is shared; replying is thread-safe in libxpc, and the Mutex makes it happen once.
final class SystemMessage: HostMessage, @unchecked Sendable {
    private let message: XPCReceivedMessage
    private let answered = Mutex(false)

    init(_ message: XPCReceivedMessage) {
        self.message = message
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try message.decode(as: type)
    }

    var expectsReply: Bool {
        message.expectsReply
    }

    func reply(_ answer: some Encodable & Sendable) {
        let first = answered.withLock { answered in
            defer { answered = true }
            return !answered
        }
        if first, message.expectsReply { message.reply(answer) }
    }
}
#endif
