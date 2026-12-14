import Stoic

func useScopeInsideItsBody() async {
    await withScope { (scope: borrowing Scope) async in
        scope.onExit { _ in }
    }
}
