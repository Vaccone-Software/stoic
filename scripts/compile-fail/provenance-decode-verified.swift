// expect-error: requires that 'Verified<Moment, OwnClock>' conform to 'Decodable'
import Stoic

func decode<T: Decodable>(_ type: T.Type) {}

decode(Verified<Moment, OwnClock>.self)
