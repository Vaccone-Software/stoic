// expect-error: requires that 'AppAttested' conform to 'PrincipalEvidence'
import Stoic
import StoicAttestation

func checkIn<E: PrincipalEvidence>(by person: Verified<AttestedRequest, E>) {}

func handle(_ outcome: GateOutcome) {
    if case .attested(let request, _) = outcome { checkIn(by: request) }
}
