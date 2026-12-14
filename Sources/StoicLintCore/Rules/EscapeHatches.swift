#if STOIC_LINT
import SwiftSyntax

final class UncheckedSendableRule: RuleVisitor {
    override func visit(_ node: AttributedTypeSyntax) -> SyntaxVisitorContinueKind {
        guard node.baseType.as(IdentifierTypeSyntax.self)?.name.text == "Sendable"
            || node.baseType.as(MemberTypeSyntax.self)?.name.text == "Sendable"
        else { return .visitChildren }
        for attribute in node.attributes {
            guard let attribute = attribute.as(AttributeSyntax.self),
                attribute.attributeName.as(IdentifierTypeSyntax.self)?.name.text == "unchecked"
            else { continue }
            reporter.report(
                .uncheckedSendable,
                at: attribute,
                message:
                    "`@unchecked Sendable` turns off the data-race check for this type and promises, unverified, that it is safe to share.",
                fixIt:
                    "make the type genuinely Sendable (a struct of Sendable values, an actor, or `Mutex`-guarded state), or justify it with `// stoic:allow(unchecked-sendable): <what makes it safe>`"
            )
        }
        return .visitChildren
    }
}

final class NonisolatedUnsafeRule: RuleVisitor {
    override func visit(_ node: DeclModifierSyntax) -> SyntaxVisitorContinueKind {
        if node.name.tokenKind == .keyword(.nonisolated), node.detail?.detail.text == "unsafe" {
            reporter.report(
                .nonisolatedUnsafe,
                at: node,
                message: "`nonisolated(unsafe)` exempts this declaration from data-race checking.",
                fixIt:
                    "guard the state with `Mutex` or an actor, or justify it with `// stoic:allow(nonisolated-unsafe): <what serializes access>`"
            )
        }
        return .visitChildren
    }
}

final class TaskDetachedRule: RuleVisitor {
    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if node.declName.baseName.text == "detached", node.base?.referencedName == "Task" {
            reporter.report(
                .taskDetached,
                at: node,
                message:
                    "`Task.detached` drops task-locals: the ambient context, deadlines and cancellation causes do not reach the new task.",
                fixIt: "use `Task {}`, or a structured child (`withTaskGroup`, `withTaskScope`)"
            )
        }
        return .visitChildren
    }
}

final class SleepForTimeoutRule: RuleVisitor {
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let call = node.memberCall, call.name == "asyncAfter",
            let member = node.calledExpression.as(MemberAccessExprSyntax.self)
        {
            reporter.report(
                .sleepForTimeout,
                at: member.declName,
                message:
                    "`asyncAfter` schedules a timer that no scope owns, no deadline bounds, and a test clock cannot advance.",
                fixIt: "use `withTimeout` to bound work, or `try await Ambient.sleep(for:)` inside a task the caller owns"
            )
        }
        return .visitChildren
    }
}

final class PreconcurrencyRule: RuleVisitor {
    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
        if node.attributeName.as(IdentifierTypeSyntax.self)?.name.text == "preconcurrency" {
            reporter.report(
                .preconcurrency,
                at: node,
                message:
                    "`@preconcurrency` silences the Sendable and isolation errors the compiler would report here.",
                fixIt:
                    "fix the isolation or Sendable gap, or justify it with `// stoic:allow(preconcurrency): <why the unchecked code is safe>`"
            )
        }
        return .visitChildren
    }
}

final class BareTaskSleepRule: RuleVisitor {
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard !reporter.isTestFile, let call = node.memberCall, call.name == "sleep",
            call.base.referencedName == "Task", node.argument(labeled: "clock") == nil,
            let member = node.calledExpression.as(MemberAccessExprSyntax.self)
        else { return .visitChildren }
        reporter.report(
            .bareTaskSleep,
            at: member.declName,
            message: "`Task.sleep` waits on the wall clock: a test cannot advance it, and the ambient clock is ignored.",
            fixIt: "use `try await Ambient.sleep(for:)`, or pass the clock you were given (`clock.sleep(for:)`)"
        )
        return .visitChildren
    }
}

final class UnsafeContinuationRule: RuleVisitor {
    private static let unsafe: Set<String> = ["withUnsafeContinuation", "withUnsafeThrowingContinuation"]

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let name = node.calledExpression.referencedName, Self.unsafe.contains(name) {
            reporter.report(
                .unsafeContinuation, at: node.calledExpression,
                message:
                    "An unsafe continuation resumed twice is undefined behaviour, and one never resumed hangs its task with no message.",
                fixIt:
                    "use `withCheckedContinuation` / `withCheckedThrowingContinuation`, or justify it with `// stoic:allow(unsafe-continuation): <why>`")
        }
        return .visitChildren
    }
}

final class UnboundedStreamRule: RuleVisitor {
    private static let streams: Set<String> = ["AsyncStream", "AsyncThrowingStream"]

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard isStreamCreation(node.calledExpression) else { return .visitChildren }
        guard node.argument(labeled: "unfolding") == nil else { return .visitChildren }

        let fixIt =
            "use `Channel(capacity:overflow:)` for a queue with a stated overflow, or pass `bufferingPolicy: .bufferingNewest(n)`"
        if let policy = node.argument(labeled: "bufferingPolicy") {
            if policy.as(MemberAccessExprSyntax.self)?.declName.baseName.text == "unbounded" {
                reporter.report(
                    .unboundedStream, at: policy,
                    message: "`bufferingPolicy: .unbounded` lets a fast producer grow memory without limit.",
                    fixIt: fixIt)
            }
        } else {
            reporter.report(
                .unboundedStream, at: node,
                message: "A stream created without `bufferingPolicy:` is unbounded by default.",
                fixIt: fixIt)
        }
        return .visitChildren
    }

    private func isStreamCreation(_ callee: ExprSyntax) -> Bool {
        if let name = callee.referencedName { return Self.streams.contains(name) }
        if let member = callee.as(MemberAccessExprSyntax.self), let base = member.base,
            let name = base.referencedName, Self.streams.contains(name)
        {
            return ["init", "makeStream"].contains(member.declName.baseName.text)
        }
        return false
    }
}

#endif
