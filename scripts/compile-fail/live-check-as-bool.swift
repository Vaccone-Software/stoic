// expect-error: to expected condition type 'Bool'
import Stoic
import StoicLive

enum EditEvent: Permission {
    typealias Subject = String
    typealias Principal = String
    static let name = "edit-event"
}

@MainActor
func showsEdit(_ canEdit: Live<PermissionCheck<EditEvent>>) -> Bool {
    if canEdit.check() { return true }
    return false
}
