// expect-error: 'OwnClock.Mint' initializer is inaccessible due to 'fileprivate' protection level
import Stoic

let proof = Moment.stamped()
let forged = Minter<OwnClock>(OwnClock.Mint()).verified(Moment.epoch, proof.evidence)
