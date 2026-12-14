// expect-error: cannot convert value of type 'String' to expected argument type 'Granted<EditEvent>'
import Stoic
import StoicLive

enum EditEvent: Permission {
    typealias Subject = String
    typealias Principal = String
    static let name = "edit-event"
}

@MainActor
func tapDelete(_ delete: Action<Granted<EditEvent>, Void>, event: String) {
    delete.trigger(event)
}
