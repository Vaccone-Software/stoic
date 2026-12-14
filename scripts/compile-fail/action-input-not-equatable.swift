// expect-error: requires that 'Opaque' conform to 'Equatable'
import Stoic
import StoicLive

struct Opaque: Sendable {}

@MainActor
func make() -> Action<Opaque, Int> {
    Action(Backend.remote("api").idempotent("save")) { (_: Opaque, _: Attempt) async throws -> Int in 1 }
}
