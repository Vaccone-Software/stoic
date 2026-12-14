#if STOIC_LINT
import SwiftSyntax

final class DiscardedTryRule: RuleVisitor {
    override func visit(_ node: CodeBlockItemSyntax) -> SyntaxVisitorContinueKind {
        guard !reporter.isTestFile, let tried = discardedOptionalTry(in: node) else { return .visitChildren }
        reporter.report(
            .discardedTry, at: tried,
            message:
                "`try?` discards the error: nothing records that this failed, why, or what the code was doing.",
            fixIt:
                "handle the error, or keep its story with `withContext(\"what I was doing\") { … }` and let it propagate")
        return .visitChildren
    }

    private func discardedOptionalTry(in item: CodeBlockItemSyntax) -> TryExprSyntax? {
        guard case .expr(let expression) = item.item else { return nil }

        if let sequence = expression.as(SequenceExprSyntax.self) {
            let elements = Array(sequence.elements)
            guard elements.count == 3, elements[0].is(DiscardAssignmentExprSyntax.self),
                elements[1].is(AssignmentExprSyntax.self)
            else { return nil }
            return Self.optionalTry(elements[2])
        }

        guard let tried = Self.optionalTry(expression) else { return nil }
        return Self.isValueOfEnclosingBody(item) ? nil : tried
    }

    private static func optionalTry(_ expression: ExprSyntax) -> TryExprSyntax? {
        if let awaited = expression.as(AwaitExprSyntax.self) { return optionalTry(awaited.expression) }
        guard let tried = expression.as(TryExprSyntax.self),
            tried.questionOrExclamationMark?.tokenKind == .postfixQuestionMark
        else { return nil }
        return tried
    }

    private static func isValueOfEnclosingBody(_ item: CodeBlockItemSyntax) -> Bool {
        guard let list = item.parent?.as(CodeBlockItemListSyntax.self), list.count == 1,
            let owner = list.parent
        else { return false }

        if let closure = owner.as(ClosureExprSyntax.self) {
            return !Self.isStatementTask(closure)
        }
        if owner.is(AccessorBlockSyntax.self) { return true }
        if let switchCase = owner.as(SwitchCaseSyntax.self) {
            guard let switchExpr = switchCase.parent?.parent?.as(SwitchExprSyntax.self) else { return false }
            return Self.isUsedAsValue(ExprSyntax(switchExpr))
        }
        guard let block = owner.as(CodeBlockSyntax.self), let parent = block.parent else { return false }
        if let function = parent.as(FunctionDeclSyntax.self) {
            return function.signature.returnClause.map { !Self.isVoid($0.type) } ?? false
        }
        if let accessor = parent.as(AccessorDeclSyntax.self) { return accessor.accessorSpecifier.tokenKind == .keyword(.get) }
        if let ifExpr = parent.as(IfExprSyntax.self) { return Self.isUsedAsValue(ExprSyntax(ifExpr)) }
        return false
    }

    private static func isVoid(_ type: TypeSyntax) -> Bool {
        type.trimmedDescription == "Void" || type.trimmedDescription == "()"
    }

    private static func isUsedAsValue(_ expression: ExprSyntax) -> Bool {
        var current = Syntax(expression)
        while let parent = current.parent, parent.is(IfExprSyntax.self) { current = parent }
        guard var parent = current.parent else { return false }
        if parent.is(ExpressionStmtSyntax.self), let wrapper = parent.parent { parent = wrapper }
        guard let item = parent.as(CodeBlockItemSyntax.self) else { return true }
        return isValueOfEnclosingBody(item)
    }

    private static func isStatementTask(_ closure: ClosureExprSyntax) -> Bool {
        guard let call = closure.parent?.as(FunctionCallExprSyntax.self) else { return false }
        let isTask =
            call.calledExpression.referencedName == "Task"
            || (call.memberCall.map { $0.base.referencedName == "Task" && $0.name == "detached" } ?? false)
        guard isTask else { return false }
        return call.parent?.is(CodeBlockItemSyntax.self) == true
    }
}

final class ForceTryRule: RuleVisitor {
    override func visit(_ node: TryExprSyntax) -> SyntaxVisitorContinueKind {
        guard node.questionOrExclamationMark?.tokenKind == .exclamationMark,
            !reporter.isTestFile, !Self.isLiteralRegex(node.expression)
        else { return .visitChildren }
        reporter.report(
            .forceTry, at: node,
            message: "`try!` crashes the process on any error, with no context about what failed.",
            fixIt:
                "propagate with `try`, or handle the error; if it truly cannot fail, say why with `// stoic:allow(force-try): <why>`")
        return .visitChildren
    }

    private static func isLiteralRegex(_ expression: ExprSyntax) -> Bool {
        guard let call = expression.strippingEffects.as(FunctionCallExprSyntax.self),
            let name = call.calledExpression.referencedName
        else { return false }
        let pattern: ExprSyntax?
        switch name {
        case "Regex": pattern = call.arguments.first?.expression
        case "NSRegularExpression": pattern = call.argument(labeled: "pattern")
        default: return false
        }
        guard let literal = pattern?.as(StringLiteralExprSyntax.self) else { return false }
        return literal.segments.allSatisfy { $0.is(StringSegmentSyntax.self) }
    }
}

#endif
