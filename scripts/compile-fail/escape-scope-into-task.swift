// expect-error: cannot be captured by an escaping closure
import Stoic

func escape() async {
    await withScope { (scope: borrowing Scope) async in
        Task {
            scope.onExit { _ in }
        }
    }
}
