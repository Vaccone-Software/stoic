#if STOIC_LINT
import SwiftSyntax

final class SwallowedCancellationRule: RuleVisitor {
    override func visit(_ node: CatchClauseSyntax) -> SyntaxVisitorContinueKind {
        guard !reporter.isTestFile, node.matchesCancellation, !node.body.leaves,
            !node.fallsOffTheEndOfABody
        else { return .visitChildren }
        reporter.report(
            .swallowedCancellation, at: node.catchKeyword,
            message:
                "This `catch` swallows cancellation: the work carries on after its owner asked it to stop, and nothing above it learns it was cancelled.",
            fixIt:
                "let `CancellationError` propagate (rethrow it, or remove the clause); to stop quietly, `return` instead of carrying on")
        return .visitChildren
    }
}

final class SwallowedErrorRule: RuleVisitor {
    private static let printers: Set<String> = ["print", "debugPrint", "dump", "NSLog"]

    override func visit(_ node: CatchClauseSyntax) -> SyntaxVisitorContinueKind {
        guard !reporter.isTestFile, node.catchesEverything, !node.onlySleepsThrow, !node.isSecondaryToARethrow
        else { return .visitChildren }
        let statements = node.body.statements
        let message: String
        if statements.isEmpty {
            message = "This `catch` discards every error: nothing records that the work failed, why, or what it was doing."
        } else if statements.allSatisfy(Self.isPrint) {
            message = "This `catch` only prints the error, which goes nowhere in a shipped app; the failure is otherwise discarded."
        } else {
            return .visitChildren
        }
        reporter.report(
            .swallowedError, at: node.catchKeyword,
            message: message,
            fixIt:
                "handle the error, or let it propagate with `withContext(\"what I was doing\") { … }`; if ignoring it is right, say why with `// stoic:allow(swallowed-error): <why>`")
        return .visitChildren
    }

    private static func isPrint(_ item: CodeBlockItemSyntax) -> Bool {
        guard case .expr(let expression) = item.item,
            let call = expression.strippingEffects.as(FunctionCallExprSyntax.self),
            let name = call.calledExpression.referencedName
        else { return false }
        return printers.contains(name)
    }
}

extension CatchClauseSyntax {
    fileprivate var matchesCancellation: Bool {
        let named = catchItems.contains { item in
            item.pattern?.tokens(viewMode: .sourceAccurate).contains { $0.tokenKind == .identifier("CancellationError") }
                ?? false
        }
        return named || (catchesEverything && onlySleepsThrow)
    }

    private var doStatement: DoStmtSyntax? { parent?.parent?.as(DoStmtSyntax.self) }

    fileprivate var onlySleepsThrow: Bool {
        guard let body = doStatement?.body else { return false }
        let finder = EffectFinder(viewMode: .sourceAccurate)
        finder.walk(body.statements)
        return !finder.tries.isEmpty && !finder.hasThrow
            && finder.tries.allSatisfy { tried in
                tried.expression.strippingEffects.as(FunctionCallExprSyntax.self)?.calledExpression.trailingName == "sleep"
            }
    }

    fileprivate var isSecondaryToARethrow: Bool {
        var current = parent
        while let ancestor = current {
            if ancestor.is(ClosureExprSyntax.self) || ancestor.is(FunctionDeclSyntax.self) { return false }
            if let outer = ancestor.as(CatchClauseSyntax.self) {
                let finder = EffectFinder(viewMode: .sourceAccurate)
                finder.walk(outer.body.statements)
                return finder.hasThrow
            }
            current = ancestor.parent
        }
        return false
    }

    fileprivate var catchesEverything: Bool {
        if catchItems.isEmpty { return true }
        guard catchItems.count == 1, let item = catchItems.first, item.whereClause == nil,
            let pattern = item.pattern
        else { return false }
        if pattern.is(WildcardPatternSyntax.self)
            || pattern.as(ExpressionPatternSyntax.self)?.expression.is(DiscardAssignmentExprSyntax.self) == true
        {
            return true
        }
        guard let binding = pattern.as(ValueBindingPatternSyntax.self) else { return false }
        return binding.pattern.is(IdentifierPatternSyntax.self) || binding.pattern.is(WildcardPatternSyntax.self)
    }

    fileprivate var fallsOffTheEndOfABody: Bool {
        guard let doStmt = doStatement else { return false }
        return Self.endsItsBody(Syntax(doStmt))
    }

    private static func endsItsBody(_ statement: Syntax) -> Bool {
        var statement = statement
        if let wrapper = statement.parent, wrapper.is(ExpressionStmtSyntax.self) { statement = wrapper }
        guard let item = statement.parent?.as(CodeBlockItemSyntax.self),
            let list = item.parent?.as(CodeBlockItemListSyntax.self), list.last?.id == item.id,
            let owner = list.parent
        else { return false }
        if owner.is(ClosureExprSyntax.self) || owner.is(AccessorBlockSyntax.self) { return true }
        if owner.is(SwitchCaseSyntax.self), let switchExpr = owner.parent?.parent, switchExpr.is(SwitchExprSyntax.self) {
            return endsItsBody(switchExpr)
        }
        guard let block = owner.as(CodeBlockSyntax.self), let construct = block.parent else { return false }
        if construct.is(FunctionDeclSyntax.self) || construct.is(InitializerDeclSyntax.self)
            || construct.is(AccessorDeclSyntax.self) || construct.is(DeinitializerDeclSyntax.self)
        {
            return true
        }
        if construct.is(IfExprSyntax.self) {
            var outermost = construct
            while let parent = outermost.parent, parent.is(IfExprSyntax.self) { outermost = parent }
            return endsItsBody(outermost)
        }
        if construct.is(DoStmtSyntax.self) { return endsItsBody(construct) }
        if construct.is(CatchClauseSyntax.self), let outerDo = construct.parent?.parent, outerDo.is(DoStmtSyntax.self) {
            return endsItsBody(outerDo)
        }
        return false
    }
}

extension CodeBlockSyntax {
    fileprivate var leaves: Bool {
        let finder = ExitFinder(viewMode: .sourceAccurate)
        finder.walk(statements)
        return finder.found
    }
}

private final class ExitFinder: SyntaxVisitor {
    private static let neverReturning: Set<String> = ["fatalError", "preconditionFailure", "exit", "abort"]
    var found = false

    override func visit(_ node: ThrowStmtSyntax) -> SyntaxVisitorContinueKind { found = true; return .skipChildren }
    override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind { found = true; return .skipChildren }
    override func visit(_ node: BreakStmtSyntax) -> SyntaxVisitorContinueKind { found = true; return .skipChildren }
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let name = node.calledExpression.referencedName, Self.neverReturning.contains(name) { found = true }
        return .visitChildren
    }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}

private final class EffectFinder: SyntaxVisitor {
    var tries: [TryExprSyntax] = []
    var hasThrow = false

    override func visit(_ node: TryExprSyntax) -> SyntaxVisitorContinueKind {
        if node.questionOrExclamationMark == nil { tries.append(node) }
        return .visitChildren
    }
    override func visit(_ node: ThrowStmtSyntax) -> SyntaxVisitorContinueKind { hasThrow = true; return .visitChildren }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}

#endif
