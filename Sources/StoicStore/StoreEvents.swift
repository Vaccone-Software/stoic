internal import Stoic

enum StoreEvents {
    static func record(_ event: Event) {
        Ambient.current.instrumentation.record(event)
    }
}
