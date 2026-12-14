// expect-error: is consuming
import Stoic

func keep() async {
    var kept: Scope? = nil
    await withScope { (scope: borrowing Scope) async in
        kept = scope
    }
    _ = kept
}
