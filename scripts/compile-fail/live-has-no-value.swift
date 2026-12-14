// expect-error: value of type 'Live<[String]>' has no member 'value'
import Stoic
import StoicLive

@MainActor
func count(_ roster: Live<[String]>) -> Int {
    roster.value.count
}
