#if STOIC_LINT
import SwiftSyntax

final class BlockingInAsyncRule: RuleVisitor {
    private enum Scope {
        case type(actor: Bool)
        case body(async: Bool)
    }

    private var scopes: [Scope] = []
    private var asyncClosures: Set<SyntaxIdentifier> = []

    private static let asyncBodyCallees: Set<String> = [
        "Task", "withTaskGroup", "withThrowingTaskGroup", "withDiscardingTaskGroup",
        "withThrowingDiscardingTaskGroup", "withTimeout", "withDeadline", "retry", "recur",
        "withScope", "withTaskScope", "race", "hedge", "mapConcurrent", "withContext",
    ]
    private static let asyncBodyMembers: Set<String> = [
        "addTask", "addTaskUnlessCancelled", "detached", "immediate", "withPermit",
    ]

    private var inAsyncBody: Bool {
        for scope in scopes.reversed() {
            if case .body(let isAsync) = scope { return isAsync }
        }
        return false
    }

    private var directlyInActor: Bool {
        if case .type(let isActor)? = scopes.last { return isActor }
        return false
    }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        scopes.append(.type(actor: true))
        return .visitChildren
    }
    override func visitPost(_ node: ActorDeclSyntax) { scopes.removeLast() }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        scopes.append(.type(actor: false))
        return .visitChildren
    }
    override func visitPost(_ node: ClassDeclSyntax) { scopes.removeLast() }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        scopes.append(.type(actor: false))
        return .visitChildren
    }
    override func visitPost(_ node: StructDeclSyntax) { scopes.removeLast() }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        scopes.append(.type(actor: false))
        return .visitChildren
    }
    override func visitPost(_ node: EnumDeclSyntax) { scopes.removeLast() }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        scopes.append(.type(actor: false))
        return .visitChildren
    }
    override func visitPost(_ node: ExtensionDeclSyntax) { scopes.removeLast() }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        let isAsync =
            node.signature.effectSpecifiers?.asyncSpecifier != nil
            || (directlyInActor && isActorIsolated(node.modifiers))
        scopes.append(.body(async: isAsync))
        return .visitChildren
    }
    override func visitPost(_ node: FunctionDeclSyntax) { scopes.removeLast() }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        let isAsync =
            node.signature.effectSpecifiers?.asyncSpecifier != nil
            || (directlyInActor && isActorIsolated(node.modifiers))
        scopes.append(.body(async: isAsync))
        return .visitChildren
    }
    override func visitPost(_ node: InitializerDeclSyntax) { scopes.removeLast() }

    override func visit(_ node: DeinitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        scopes.append(.body(async: false))
        return .visitChildren
    }
    override func visitPost(_ node: DeinitializerDeclSyntax) { scopes.removeLast() }

    override func visit(_ node: AccessorBlockSyntax) -> SyntaxVisitorContinueKind {
        var isAsync = false
        if directlyInActor, let variable = node.parent?.parent?.parent?.as(VariableDeclSyntax.self) {
            isAsync = isActorIsolated(variable.modifiers)
        }
        if case .accessors(let accessors) = node.accessors,
            accessors.contains(where: { $0.effectSpecifiers?.asyncSpecifier != nil })
        {
            isAsync = true
        }
        scopes.append(.body(async: isAsync))
        return .visitChildren
    }
    override func visitPost(_ node: AccessorBlockSyntax) { scopes.removeLast() }

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
        let isAsync =
            node.signature?.effectSpecifiers?.asyncSpecifier != nil || asyncClosures.contains(node.id)
        scopes.append(.body(async: isAsync))
        return .visitChildren
    }
    override func visitPost(_ node: ClosureExprSyntax) { scopes.removeLast() }

    private func isActorIsolated(_ modifiers: DeclModifierListSyntax) -> Bool {
        !modifiers.contains(.nonisolated) && !modifiers.contains(.static) && !modifiers.contains(.class)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        markAsyncClosures(of: node)
        guard inAsyncBody else { return .visitChildren }

        if let call = node.memberCall {
            checkMember(call.base, call.name, node)
        } else if let name = node.calledExpression.referencedName, node.calledExpression.is(DeclReferenceExprSyntax.self) {
            checkFreeFunction(name, node)
        }
        return .visitChildren
    }

    private func markAsyncClosures(of call: FunctionCallExprSyntax) {
        let runsAsTask: Bool
        if let member = call.memberCall {
            if member.name == "run" {
                runsAsTask = member.base.referencedName == "MainActor"
            } else {
                runsAsTask = Self.asyncBodyMembers.contains(member.name)
            }
        } else if let name = call.calledExpression.referencedName {
            runsAsTask = Self.asyncBodyCallees.contains(name)
        } else {
            runsAsTask = false
        }
        if runsAsTask {
            for closure in call.closures { asyncClosures.insert(closure.id) }
        }
    }

    private func checkFreeFunction(_ name: String, _ call: FunctionCallExprSyntax) {
        if name == "runBlocking" || name == "pollUntil" {
            guard call.arguments.first?.label?.text == "timeout" else { return }
            reporter.report(
                .blockingInAsync, at: call,
                message:
                    "`\(name)` blocks its thread for the whole wait: inside async code, a thread of the cooperative pool, which what it waits for may need.",
                fixIt: name == "runBlocking"
                    ? "`await` the work directly, under `withTimeout`"
                    : "`await` what changes the condition, or loop on `try await Ambient.sleep(for:)` under `withTimeout`")
            return
        }
        guard name == "sleep" || name == "usleep", call.arguments.count == 1,
            call.arguments.first?.label == nil
        else { return }
        reporter.report(
            .blockingInAsync, at: call,
            message:
                "`\(name)` blocks a thread of the cooperative pool inside async code, and cannot be cancelled or run on a test clock.",
            fixIt: "use `try await Ambient.sleep(for:)`")
    }

    private func checkMember(_ base: ExprSyntax, _ name: String, _ call: FunctionCallExprSyntax) {
        switch name {
        case "wait":
            guard Self.looksLikeBlockingWaiter(base), Self.hasWaitArguments(call) else { return }
            reporter.report(
                .blockingInAsync, at: call,
                message:
                    "`wait()` parks a thread of the cooperative pool inside async code; under load that starves or deadlocks the pool.",
                fixIt: "use `AsyncSemaphore` / `AsyncMutex`, or `await` the work directly")
        case "sleep", "usleep":
            if name == "sleep", base.referencedName == "Thread" || base.trailingName == "Thread" {
                reporter.report(
                    .blockingInAsync, at: call,
                    message:
                        "`Thread.sleep` blocks a thread of the cooperative pool inside async code, and cannot be cancelled or run on a test clock.",
                    fixIt: "use `try await Ambient.sleep(for:)`")
            } else if let module = base.referencedName, ["Darwin", "Glibc", "Musl", "Foundation"].contains(module) {
                checkFreeFunction(name, call)
            }
        case "acquireBlocking":
            reporter.report(
                .blockingInAsync, at: call,
                message:
                    "`acquireBlocking` parks a thread of the cooperative pool inside async code; the holder it waits for may need that thread.",
                fixIt: "use `try await acquire(as:timeout:)` or `withLease(as:)`")
        case "runBlocking", "pollUntil":
            if base.referencedName == "Stoic" { checkFreeFunction(name, call) }
        case "sync":
            guard call.arguments.allSatisfy({ ["execute", "flags", nil].contains($0.label?.text) }),
                call.hasClosure || call.argument(labeled: "execute") != nil,
                base.trimmedDescription.lowercased().contains("queue")
            else { return }
            reporter.report(
                .blockingInAsync, at: call,
                message:
                    "`DispatchQueue.sync` blocks a thread of the cooperative pool until the queue gets to the work, and deadlocks if the queue is waiting on this task.",
                fixIt: "make the work `async` and `await` it, or hop with an actor or `@MainActor`")
        default:
            return
        }
    }

    private static func hasWaitArguments(_ call: FunctionCallExprSyntax) -> Bool {
        guard let first = call.arguments.first else { return true }
        return call.arguments.count == 1 && ["timeout", "wallTimeout"].contains(first.label?.text)
    }

    private static func looksLikeBlockingWaiter(_ base: ExprSyntax) -> Bool {
        guard let name = base.trailingName?.lowercased() else { return false }
        return name.contains("semaphore") || name.contains("sema") || name == "sem" || name.hasSuffix("sem")
            || name.contains("group")
    }
}

#endif
