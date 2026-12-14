// expect-error: type 'Waiver' does not conform to protocol 'Decodable'
import Stoic

struct Waiver: Decodable {
    let acceptedAt: Verified<Moment, OwnClock>
}
