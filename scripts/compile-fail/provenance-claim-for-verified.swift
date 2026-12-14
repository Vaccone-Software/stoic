// expect-error: cannot convert value of type 'Claimed<Moment>' to expected argument type 'Verified<Moment, OwnClock>'
import Stoic

func accept(at moment: Verified<Moment, OwnClock>) {}

let fromTheDevice = Claimed(Moment.epoch)
accept(at: fromTheDevice)
