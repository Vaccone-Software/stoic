// expect-error: 'OwnClock.Mint' initializer is inaccessible due to 'fileprivate' protection level
@testable import Stoic

let forger = Minter<OwnClock>(OwnClock.Mint())
