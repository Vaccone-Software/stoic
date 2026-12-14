// expect-error: requires that 'Grant<Edit>' conform to 'ContentEvidence'
import Stoic

enum Edit: Permission {
    typealias Subject = Int
    typealias Principal = String
    static let name = "edit"
}

func widen(_ grant: Granted<Edit>) {
    _ = grant.deriving { $0 + 1 }
}
