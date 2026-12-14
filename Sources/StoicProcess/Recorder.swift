#if os(macOS)
internal import Stoic

struct Recorder: Sendable {
    let ambient: Ambient

    init() { ambient = Ambient.current }

    func record(_ event: @autoclosure () -> Event) {
        let instrumentation = ambient.instrumentation
        let made = event()
        guard instrumentation.isEnabled(made.level) else { return }
        instrumentation.record(made)
    }

    var clock: AnyClock { ambient.clock }

    func pause(for duration: Duration) async {
        let clock = ambient.clock
        let until = clock.now.advanced(by: duration)
        await Task { () async -> Void in
            do {
                try await clock.sleep(until: until, tolerance: nil)
            } catch {
                return
            }
        }.value
    }
}
#endif
