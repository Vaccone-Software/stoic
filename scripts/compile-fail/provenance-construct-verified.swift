// expect-error: 'Verified<Value, Evidence>' initializer is inaccessible due to 'fileprivate' protection level
import Stoic

let forged = Verified<Int, OwnClock>(value: 1, evidence: Moment.stamped().evidence)
