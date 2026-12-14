// expect-error: requires that 'Scope' conform to 'Copyable'
import Stoic

func leak() async {
    let _: Scope = await withScope { (scope: borrowing Scope) async -> Scope in
        return scope
    }
}
