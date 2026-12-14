#if STOIC_LINT
import SwiftSyntax

final class KeyInsideRetryRule: RuleVisitor {
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard let call = node.memberCall, call.name == "random", call.base.referencedName == "IdempotencyKey",
            Self.isInsideRetryOperation(node)
        else { return .visitChildren }
        reporter.report(
            .keyInsideRetry, at: node,
            message:
                "A key drawn inside the retried operation is new on every attempt, so the server cannot recognise a retry as the same request.",
            fixIt:
                "use `attempt.idempotencyKey`, which is the same on every attempt, or draw the key before `retry` and capture it")
        return .visitChildren
    }

    private static func isInsideRetryOperation(_ node: some SyntaxProtocol) -> Bool {
        var closure: ClosureExprSyntax?
        var current = node.parent
        while let ancestor = current {
            if let found = ancestor.as(ClosureExprSyntax.self) {
                closure = found
            } else if let enclosing = closure, let call = ancestor.as(FunctionCallExprSyntax.self),
                call.calledExpression.trailingName == "retry",
                call.closures.contains(where: { $0.id == enclosing.id })
            {
                return true
            }
            current = ancestor.parent
        }
        return false
    }
}

#endif
