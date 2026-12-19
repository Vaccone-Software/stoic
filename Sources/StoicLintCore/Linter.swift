#if STOIC_LINT
import SwiftParser
import SwiftSyntax

public struct Linter: Sendable {
    public init() {}

    public func lint(source: String, path: String) -> [Finding] {
        analyze(source: source, path: path).findings
    }

    public func analyze(source: String, path: String) -> FileReport {
        let tree = Parser.parse(source: source)
        let converter = SourceLocationConverter(fileName: path, tree: tree)
        let lines = converter.sourceLines

        let collector = AllowCollector(converter: converter, lines: lines)
        collector.walk(tree)
        let reporter = Reporter(path: path, converter: converter, lines: lines, allows: collector.table)

        for makeRule in Self.rules {
            makeRule(reporter).walk(tree)
        }
        reporter.reportAllowsWithoutReason()

        let order: (Finding, Finding) -> Bool = {
            ($0.line, $0.column, $0.rule.rawValue) < ($1.line, $1.column, $1.rule.rawValue)
        }
        return FileReport(findings: reporter.findings.sorted(by: order), suppressed: reporter.suppressed.sorted(by: order))
    }

    public static func isTestPath(_ path: String) -> Bool {
        if path.contains("/Tests/") { return true }
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return name.hasSuffix("Tests.swift")
    }

    static let rules: [@Sendable (Reporter) -> RuleVisitor] = [
        { UncheckedSendableRule(reporter: $0) },
        { NonisolatedUnsafeRule(reporter: $0) },
        { TaskDetachedRule(reporter: $0) },
        { SleepForTimeoutRule(reporter: $0) },
        { UnboundedStreamRule(reporter: $0) },
        { BlockingInAsyncRule(reporter: $0) },
        { DiscardedTryRule(reporter: $0) },
        { ForceTryRule(reporter: $0) },
        { PreconcurrencyRule(reporter: $0) },
        { SwallowedCancellationRule(reporter: $0) },
        { SwallowedErrorRule(reporter: $0) },
        { BareTaskSleepRule(reporter: $0) },
        { KeyInsideRetryRule(reporter: $0) },
        { HandRolledRetryRule(reporter: $0) },
        { KeepAliveLoopRule(reporter: $0) },
        { UnboundedTaskGroupRule(reporter: $0) },
        { UnsafeContinuationRule(reporter: $0) },
        { WallClockReadRule(reporter: $0) },
        { UnverifiedClaimRule(reporter: $0) },
        { EvidenceMintAccessRule(reporter: $0) },
        { DerivationIgnoresInputRule(reporter: $0) },
        { ErrorTextShownRule(reporter: $0) },
    ]
}

public struct FileReport: Sendable {
    public var findings: [Finding]
    public var suppressed: [Finding]
}

class RuleVisitor: SyntaxVisitor {
    let reporter: Reporter

    init(reporter: Reporter) {
        self.reporter = reporter
        super.init(viewMode: .sourceAccurate)
    }
}

final class Reporter {
    let path: String
    let isTestFile: Bool
    private let converter: SourceLocationConverter
    private let lines: [String]
    private let allows: AllowTable
    private(set) var findings: [Finding] = []
    private(set) var suppressed: [Finding] = []

    init(path: String, converter: SourceLocationConverter, lines: [String], allows: AllowTable) {
        self.path = path
        self.isTestFile = Linter.isTestPath(path)
        self.converter = converter
        self.lines = lines
        self.allows = allows
    }

    func report(_ rule: RuleID, at node: some SyntaxProtocol, message: String, fixIt: String? = nil) {
        let location = converter.location(for: node.positionAfterSkippingLeadingTrivia)
        var anchors = [location.line]
        if let statement = enclosingStatement(of: Syntax(node)) {
            let line = converter.location(for: statement.positionAfterSkippingLeadingTrivia).line
            if line != location.line { anchors.append(line) }
        }
        let finding = Finding(
            rule: rule,
            file: path,
            line: location.line,
            column: location.column,
            message: message,
            fixIt: fixIt,
            sourceLine: sourceLine(location.line)
        )
        if allows.permits(rule, anchoredAt: anchors) {
            suppressed.append(finding)
        } else {
            findings.append(finding)
        }
    }

    func reportAllowsWithoutReason() {
        for allow in allows.all where !allow.hasReason {
            let named = allow.rules.isEmpty ? "<rule>" : allow.rules.joined(separator: ", ")
            findings.append(
                Finding(
                    rule: .allowWithoutReason,
                    file: path,
                    line: allow.line,
                    column: allow.column,
                    message:
                        "`stoic:allow(\(named))` gives no reason, so it suppresses nothing. Say why this is safe.",
                    fixIt: "write `// stoic:allow(\(named)): <why this is safe here>`",
                    sourceLine: sourceLine(allow.line)
                )
            )
        }
    }

    private func sourceLine(_ line: Int) -> String {
        guard lines.indices.contains(line - 1) else { return "" }
        let text = lines[line - 1].trimmingSpaces()
        return text.hasSuffix("\n") ? text : text + "\n"
    }

    private func enclosingStatement(of node: Syntax) -> Syntax? {
        var current: Syntax? = node
        while let candidate = current {
            if candidate.is(CodeBlockItemSyntax.self) || candidate.is(MemberBlockItemSyntax.self) {
                return candidate
            }
            current = candidate.parent
        }
        return nil
    }
}

#endif
