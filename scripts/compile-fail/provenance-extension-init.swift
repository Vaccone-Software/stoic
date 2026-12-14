// expect-error: 'let' property 'value' may not be initialized directly
import Stoic

extension Verified {
    init(forging value: Value, _ evidence: Evidence) {
        self.value = value
        self.evidence = evidence
    }
}
