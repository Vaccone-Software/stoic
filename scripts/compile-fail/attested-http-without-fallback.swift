// expect-error: missing argument for parameter 'ifUnsupported' in call
import StoicApple
import StoicAttestedHTTP

func make(_ attester: AppAttester) -> AppAttestAuthenticator {
    AppAttestAuthenticator(attester)
}
