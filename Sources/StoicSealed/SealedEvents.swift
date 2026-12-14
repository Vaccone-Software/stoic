#if STOIC_CRYPTO
internal import Stoic

enum SealedEvents {
    static func record(_ event: Event) {
        Ambient.current.instrumentation.record(event)
    }
}
#endif
