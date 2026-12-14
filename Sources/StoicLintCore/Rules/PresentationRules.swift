#if STOIC_LINT
import SwiftSyntax

final class ErrorTextShownRule: RuleVisitor {
    private static let seamDirectory = "/Sources/StoicFoundation/"

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        guard !reporter.isTestFile, !("/" + reporter.path).contains(Self.seamDirectory),
            node.declName.baseName.text == "localizedDescription", node.declName.argumentNames == nil,
            node.parent?.as(FunctionCallExprSyntax.self)?.calledExpression.id != Syntax(node).id
        else { return .visitChildren }
        reporter.report(
            .errorTextShown, at: node.declName,
            message: "`localizedDescription` is an error's raw text: it can hold private data, and it tells a person nothing they can act on.",
            fixIt: "present it with `error.presented()`: the words, what to do, and a reference that support can match to the event")
        return .visitChildren
    }
}

#endif
