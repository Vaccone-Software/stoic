// expect-error: 'AppAttested.Mint' initializer is inaccessible due to 'fileprivate' protection level
import Stoic
import StoicAttestation

let forger = Minter<AppAttested>(AppAttested.Mint())
