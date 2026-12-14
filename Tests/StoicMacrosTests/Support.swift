#if STOIC_MACROS
import Darwin
import SwiftDiagnostics
import SwiftSyntaxBuilder
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import Testing

@testable import StoicMacrosPlugin

let allMacros: [String: MacroSpec] = [
    "Schema": MacroSpec(type: SchemaMacro.self, conformances: ["Schematic", "CaseIterable"]),
    "Refined": MacroSpec(type: RefinedMacro.self, conformances: ["Refinement", "ClampableRefinement"]),
    "Key": MacroSpec(type: KeyMacro.self),
    "Secret": MacroSpec(type: SecretMacro.self),
    "Unit": MacroSpec(type: UnitMacro.self),
    "Aliases": MacroSpec(type: AliasesMacro.self),
    "Deprecated": MacroSpec(type: DeprecatedMacro.self),
    "Nullable": MacroSpec(type: NullableMacro.self),
    "Ignored": MacroSpec(type: IgnoredMacro.self),
    "UnknownCase": MacroSpec(type: UnknownCaseMacro.self),
    "Lossy": MacroSpec(type: LossyMacro.self),
    "Codable": MacroSpec(type: CodableMacro.self),
    "PreserveUnknownKeys": MacroSpec(type: PreserveUnknownKeysMacro.self),
    "DateFormat": MacroSpec(type: DateFormatMacro.self),
    "URLFormat": MacroSpec(type: URLFormatMacro.self),
    "DataFormat": MacroSpec(type: DataFormatMacro.self),
    "Range": MacroSpec(type: RangeMacro.self),
    "GreaterThan": MacroSpec(type: GreaterThanMacro.self),
    "LessThan": MacroSpec(type: LessThanMacro.self),
    "MultipleOf": MacroSpec(type: MultipleOfMacro.self),
    "Length": MacroSpec(type: LengthMacro.self),
    "Pattern": MacroSpec(type: PatternMacro.self),
    "Count": MacroSpec(type: CountMacro.self),
    "Unique": MacroSpec(type: UniqueMacro.self),
]

func problem(
    _ message: String, _ line: Int, _ column: Int, _ severity: DiagnosticSeverity = .error,
    fixIts: [String] = []
) -> DiagnosticSpec {
    DiagnosticSpec(
        message: message, line: line, column: column, severity: severity, fixIts: fixIts.map { FixItSpec(message: $0) })
}

let recording = unsafe getenv("STOIC_RECORD") != nil

func expand(
    _ source: String,
    diagnostics: [DiagnosticSpec] = [],
    to expanded: String,
    macros: [String: MacroSpec] = allMacros,
    fixIts: [String]? = nil,
    fixed: String? = nil,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column
) {
    let sourceLocation = SourceLocation(
        fileID: "\(fileID)", filePath: "\(filePath)", line: Int(line), column: Int(column))
    assertMacroExpansion(
        source, expandedSource: expanded, diagnostics: diagnostics, macroSpecs: macros,
        applyFixIts: fixIts, fixedSource: fixed,
        failureHandler: { failure in
            if expanded.isEmpty, diagnostics.isEmpty, failure.message.hasPrefix("Expected 0 diagnostics") {
                print("RECORDDIAG \(filePath):\(line)\n\(failure.message)\nENDRECORD")
            }
            if expanded.isEmpty || recording, let range = failure.message.firstRange(of: "Actual expanded source:\n") {
                print("RECORD \(filePath):\(line)\n\(failure.message[range.upperBound...])\nENDRECORD")
            }
            Issue.record(Comment(rawValue: failure.message), sourceLocation: sourceLocation)
        },
        fileID: fileID, filePath: filePath, line: line, column: column)
}
#endif
