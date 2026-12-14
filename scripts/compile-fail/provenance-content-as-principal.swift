// expect-error: requires that 'Attested' conform to 'PrincipalEvidence'
import Stoic

struct Attested: ContentEvidence {
    struct Mint { fileprivate init() {} }
    static let proves = "a genuine app sent these bytes"
}
private let attester = Minter<Attested>(Attested.Mint())

func record<E: PrincipalEvidence>(by principal: Verified<String, E>) {}

record(by: attester.verified("volunteer-7", Attested()))
