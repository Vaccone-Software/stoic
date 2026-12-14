// expect-error: to expected condition type 'Bool'
import Stoic
import StoicLive

@MainActor
func draw(_ roster: Live<[String]>) -> String {
    if roster.phase { return "ready" }
    return "waiting"
}
