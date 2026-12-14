// expect-error: binary operator '==' cannot be applied to two 'PermissionCheck<Edit>' operands
import Stoic

enum Edit: Permission {
    typealias Subject = Int
    typealias Principal = String
    static let name = "edit"
}

func draw(_ check: PermissionCheck<Edit>) -> Bool {
    check == .granted
}
