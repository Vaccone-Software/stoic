#if STOIC_LINT
import Foundation
import SwiftParser
import SwiftSyntax

enum Repository {
    static let root = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let dataKinds: Set<String> = ["bin", "json", "md", "png"]
    static let codeDirectories = ["Benchmarks", "Examples", "Plugins", "Sources", "Tests", "scripts"]

    struct Problem: Error, CustomStringConvertible {
        var description: String
    }

    static func files() throws -> [String] {
        let git = Process()
        git.executableURL = URL(filePath: "/usr/bin/env")
        git.arguments = ["git", "-C", root.path(percentEncoded: false), "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
        let output = Pipe()
        git.standardOutput = output
        try git.run()
        let listing = try output.fileHandleForReading.readToEnd() ?? Data()
        git.waitUntilExit()
        guard git.terminationStatus == 0 else { throw Problem(description: "git ls-files failed") }
        return Set(String(decoding: listing, as: UTF8.self).split(separator: "\0").map(String.init))
            .filter { FileManager.default.fileExists(atPath: root.appending(path: $0).path(percentEncoded: false)) }
            .sorted()
    }

    static func text(_ path: String) throws -> String {
        try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }

    static func libraryTargets(inManifest manifest: String) -> Set<String> {
        let collector = LibraryCollector(viewMode: .sourceAccurate)
        collector.walk(Parser.parse(source: manifest))
        return collector.targets
    }

    static func strayComments() async throws -> [String] {
        let files = try files()
        let libraries = libraryTargets(inManifest: try text("Package.swift"))
        guard libraries.contains("Stoic") else { throw Problem(description: "no library products found in Package.swift") }

        var problems: [String] = []
        var swiftPaths: [String] = []
        for path in files {
            let kind = URL(filePath: path).pathExtension
            switch kind {
            case "swift", "strings": swiftPaths.append(path)
            case "sh":
                problems += try report(path) { try ShellScript.comments(in: $0) }
            case "yml", "yaml":
                problems += try report(path) { try YAMLFile.comments(in: $0) }
            default:
                if !dataKinds.contains(kind), codeDirectories.contains(where: { path.hasPrefix($0 + "/") }) {
                    problems.append("\(path): the check cannot read this kind of file; teach it to")
                }
            }
        }

        let swiftFiles = try await concurrently(swiftPaths) { path -> SwiftFile? in
            let source = try text(path)
            let parts = path.split(separator: "/")
            let isExported = parts.count > 2 && parts[0] == "Sources" && libraries.contains(String(parts[1]))
            guard isExported || source.contains("//") || source.contains("/*") else { return nil }
            return SwiftFile(path: path, isExported: isExported, source: source)
        }.compactMap(\.self)
        let types = try await concurrently(swiftFiles.filter(\.isExported)) { $0.declaredTypes() }
        let visible = types.reduce(into: Set<String>()) { $0.formUnion($1.visible) }
        let hidden = types.reduce(into: Set<String>()) { $0.formUnion($1.hidden) }.subtracting(visible)
        let stray = try await concurrently(swiftFiles) { file in
            file.strayComments(hiddenTypes: hidden).map { "\(file.path):\($0.line): \($0.text)" }
        }
        return problems + stray.flatMap(\.self)
    }

    private static func report(_ path: String, _ read: (String) throws -> [Comment]) throws -> [String] {
        do {
            return try read(text(path)).map { "\(path):\($0.line): \($0.text)" }
        } catch let error as ShellScript.Unreadable {
            return ["\(path): cannot be read: \(error)"]
        }
    }

    private static func concurrently<Input: Sendable, Output: Sendable>(
        _ inputs: [Input], _ work: @escaping @Sendable (Input) throws -> Output
    ) async throws -> [Output] {
        try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            for (index, input) in inputs.enumerated() {
                group.addTask { (index, try work(input)) }
            }
            var outputs: [(Int, Output)] = []
            for try await output in group { outputs.append(output) }
            return outputs.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}

private final class LibraryCollector: SyntaxVisitor {
    var targets: Set<String> = []

    override func visit(_ call: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text == "library",
            let list = call.arguments.first(where: { $0.label?.text == "targets" })?.expression.as(ArrayExprSyntax.self)
        else { return .visitChildren }
        for element in list.elements {
            if let name = element.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue { targets.insert(name) }
        }
        return .skipChildren
    }
}
#endif
