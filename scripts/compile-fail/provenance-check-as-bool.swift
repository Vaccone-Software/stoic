// expect-error: cannot convert value of type 'PermissionCheck<Edit>' to expected condition type 'Bool'
import Stoic

enum Edit: Permission {
    typealias Subject = Int
    typealias Principal = String
    static let name = "edit"
}

func draw(_ check: PermissionCheck<Edit>) {
    if check {}
}
