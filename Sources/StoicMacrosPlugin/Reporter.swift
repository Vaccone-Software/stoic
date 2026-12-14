#if STOIC_MACROS
import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

struct Problem {
    var id: String
    var message: String
}

struct Message: DiagnosticMessage {
    var problem: Problem
    var severity: DiagnosticSeverity
    var message: String { problem.message }
    var diagnosticID: MessageID { MessageID(domain: "StoicMacros", id: problem.id) }
}

struct Fix: FixItMessage {
    var message: String
    var fixItID: MessageID { MessageID(domain: "StoicMacros", id: "fix") }
}

final class Reporter {
    let context: any MacroExpansionContext
    private(set) var errorCount = 0
    let isSilent: Bool

    init(_ context: any MacroExpansionContext, silent: Bool = false) {
        self.context = context
        isSilent = silent
    }

    var hasErrors: Bool { errorCount > 0 }

    func error(
        _ node: some SyntaxProtocol, _ problem: Problem, fixIts: [FixIt] = []
    ) {
        errorCount += 1
        if isSilent { return }
        context.diagnose(Diagnostic(node: Syntax(node), message: Message(problem: problem, severity: .error), fixIts: fixIts))
    }

    func warning(
        _ node: some SyntaxProtocol, _ problem: Problem, fixIts: [FixIt] = []
    ) {
        if isSilent { return }
        context.diagnose(Diagnostic(node: Syntax(node), message: Message(problem: problem, severity: .warning), fixIts: fixIts))
    }
}

extension FixIt {
    static func replacing(_ node: some SyntaxProtocol, with text: String, _ message: String) -> FixIt {
        FixIt(
            message: Fix(message: message),
            changes: [.replace(oldNode: Syntax(node), newNode: Syntax(fromProtocol: TokenSyntax.identifier(text).with(\.leadingTrivia, node.leadingTrivia).with(\.trailingTrivia, node.trailingTrivia)))])
    }

    static func inserting(_ text: String, after node: some SyntaxProtocol, _ message: String) -> FixIt {
        FixIt(
            message: Fix(message: message),
            changes: [.replaceText(range: node.endPositionBeforeTrailingTrivia..<node.endPositionBeforeTrailingTrivia, with: text, in: Syntax(node))])
    }

    static func inserting(_ text: String, before node: some SyntaxProtocol, _ message: String) -> FixIt {
        let start = node.positionAfterSkippingLeadingTrivia
        return FixIt(
            message: Fix(message: message),
            changes: [.replaceText(range: start..<start, with: text, in: Syntax(node))])
    }

    static func removing(_ node: some SyntaxProtocol, _ message: String) -> FixIt {
        let empty = TokenSyntax.identifier("").with(\.leadingTrivia, node.leadingTrivia)
        return FixIt(
            message: Fix(message: message),
            changes: [.replace(oldNode: Syntax(node), newNode: Syntax(fromProtocol: empty))])
    }
}
#endif
