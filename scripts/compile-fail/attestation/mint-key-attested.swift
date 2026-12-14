// expect-error: 'KeyAttested.Mint' initializer is inaccessible due to 'fileprivate' protection level
import Stoic
import StoicAttestation

let forger = Minter<KeyAttested>(KeyAttested.Mint())
