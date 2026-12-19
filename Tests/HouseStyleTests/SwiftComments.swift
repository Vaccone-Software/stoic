#if STOIC_LINT
import SwiftParser
import SwiftSyntax

struct Comment: Equatable {
    var line: Int
    var text: String
}

struct SwiftFile {
    var path: String
    var isExported: Bool
    var tree: SourceFileSyntax

    init(path: String, isExported: Bool, source: String) {
        self.path = path
        self.isExported = isExported
        tree = Parser.parse(source: source)
    }

    func strayComments(hiddenTypes: Set<String> = []) -> [Comment] {
        let converter = SourceLocationConverter(fileName: path, tree: tree)
        var stray: [Comment] = []
        for token in tree.tokens(viewMode: .sourceAccurate)
        where token.leadingTriviaLength.utf8Length + token.trailingTriviaLength.utf8Length > 1 {
            func collect(_ trivia: Trivia, from start: AbsolutePosition, documentsPublicAPI: Bool) {
                var position = start
                for piece in trivia {
                    defer { position += piece.sourceLength }
                    guard let text = piece.commentText else { continue }
                    let line = converter.location(for: position).line
                    if documentsPublicAPI, piece.isDocumentation { continue }
                    if isReadByATool(text, line: line) { continue }
                    stray.append(Comment(line: line, text: text))
                }
            }
            collect(
                token.leadingTrivia, from: token.position,
                documentsPublicAPI: token.leadingTrivia.contains(where: \.isDocumentation)
                    && token.declarationsItStarts.contains {
                        (isExported && $0.isVisibleToUsers(hiddenTypes: hiddenTypes)) || $0.isReadBySchemaMacro
                    })
            collect(token.trailingTrivia, from: token.endPositionBeforeTrailingTrivia, documentsPublicAPI: false)
        }
        return stray
    }

    private func isReadByATool(_ text: String, line: Int) -> Bool {
        if text.hasPrefix("// swift-tools-version:") { return line == 1 && path.split(separator: "/").last == "Package.swift" }
        if text.hasPrefix("// expect-error: ") { return line == 1 && path.hasPrefix("scripts/compile-fail/") }
        return text.prefixMatch(of: /\/\/ stoic:allow\([a-z, -]+\): \S/) != nil
    }

    func declaredTypes() -> (visible: Set<String>, hidden: Set<String>) {
        let collector = TypeCollector(viewMode: .sourceAccurate)
        collector.walk(tree)
        return (collector.visible, collector.hidden)
    }
}

extension TriviaPiece {
    var commentText: String? {
        switch self {
        case .lineComment(let text), .blockComment(let text), .docLineComment(let text), .docBlockComment(let text): text
        default: nil
        }
    }

    var isDocumentation: Bool {
        switch self {
        case .docLineComment, .docBlockComment: true
        default: false
        }
    }
}

extension TokenSyntax {
    var declarationsItStarts: [DeclSyntax] {
        var declarations: [DeclSyntax] = []
        var node = parent
        while let current = node, current.firstToken(viewMode: .sourceAccurate) == self {
            if let declaration = current.as(DeclSyntax.self) { declarations.append(declaration) }
            node = current.parent
        }
        return declarations
    }
}

private enum WrittenAccess { case visible, hidden, unwritten }

extension DeclSyntax {
    private var writtenAccess: WrittenAccess {
        guard let modified = asProtocol((any WithModifiersSyntax).self) else { return .unwritten }
        for modifier in modified.modifiers where modifier.detail == nil {
            switch modifier.name.tokenKind {
            case .keyword(.public), .keyword(.open): return hasAttribute("_spi") ? .hidden : .visible
            case .keyword(.package), .keyword(.internal), .keyword(.fileprivate), .keyword(.private): return .hidden
            default: continue
            }
        }
        return .unwritten
    }

    private var enclosing: (declaration: DeclSyntax?, isInsideCode: Bool) {
        var node = parent
        while let current = node {
            if current.is(CodeBlockSyntax.self) || current.is(ClosureExprSyntax.self) || current.is(AccessorBlockSyntax.self) {
                return (nil, true)
            }
            if let declaration = current.as(DeclSyntax.self), !current.is(IfConfigDeclSyntax.self) { return (declaration, false) }
            node = current.parent
        }
        return (nil, false)
    }

    func isVisibleToUsers(hiddenTypes: Set<String>) -> Bool {
        let (container, isInsideCode) = enclosing
        if isInsideCode { return false }
        if let container, !container.lendsVisibility(hiddenTypes: hiddenTypes) { return false }
        switch writtenAccess {
        case .visible: return extends(noneOf: hiddenTypes)
        case .hidden: return false
        case .unwritten: break
        }
        if self.is(OperatorDeclSyntax.self) || self.is(PrecedenceGroupDeclSyntax.self) { return true }
        guard let container else { return false }
        if container.is(ProtocolDeclSyntax.self) { return true }
        if container.is(EnumDeclSyntax.self) { return self.is(EnumCaseDeclSyntax.self) }
        return container.is(ExtensionDeclSyntax.self) && container.writtenAccess == .visible
    }

    private func lendsVisibility(hiddenTypes: Set<String>) -> Bool {
        self.is(ExtensionDeclSyntax.self)
            ? writtenAccess != .hidden && extends(noneOf: hiddenTypes)
            : isVisibleToUsers(hiddenTypes: hiddenTypes)
    }

    private func extends(noneOf hiddenTypes: Set<String>) -> Bool {
        guard let extended = self.as(ExtensionDeclSyntax.self)?.extendedType.trimmedDescription else { return true }
        var prefix: [Substring] = []
        for part in extended.split(separator: ".") {
            prefix.append(part)
            if hiddenTypes.contains(prefix.joined(separator: ".")) { return false }
        }
        return true
    }

    private func hasAttribute(_ name: String) -> Bool {
        asProtocol((any WithAttributesSyntax).self)?.attributes.contains {
            $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == name
        } ?? false
    }

    var isReadBySchemaMacro: Bool {
        if isSchemaWithDocumentation { return true }
        guard let container = enclosing.declaration, container.isSchemaWithDocumentation else { return false }
        if self.is(EnumCaseDeclSyntax.self) { return true }
        guard let variable = self.as(VariableDeclSyntax.self) else { return false }
        return variable.bindings.allSatisfy { $0.accessorBlock == nil }
            && !variable.modifiers.contains { $0.name.tokenKind == .keyword(.static) }
    }

    private var isSchemaWithDocumentation: Bool {
        guard hasAttribute("Schema") else { return false }
        guard let enumeration = self.as(EnumDeclSyntax.self) else { return self.is(StructDeclSyntax.self) }
        return enumeration.memberBlock.members.contains { member in
            member.decl.as(EnumCaseDeclSyntax.self)?.elements.contains { $0.parameterClause != nil } ?? false
        }
    }

    var qualifiedTypeName: String? {
        guard let own = asProtocol((any NamedDeclSyntax).self)?.name.text else {
            return self.as(ExtensionDeclSyntax.self)?.extendedType.trimmedDescription
        }
        let (container, isInsideCode) = enclosing
        if isInsideCode { return nil }
        guard let container else { return own }
        return container.qualifiedTypeName.map { "\($0).\(own)" }
    }
}

private final class TypeCollector: SyntaxAnyVisitor {
    var visible: Set<String> = []
    var hidden: Set<String> = []

    override func visitAny(_ node: Syntax) -> SyntaxVisitorContinueKind {
        guard node.asProtocol((any DeclGroupSyntax).self) != nil || node.is(TypeAliasDeclSyntax.self),
            !node.is(ExtensionDeclSyntax.self), let declaration = node.as(DeclSyntax.self),
            let name = declaration.qualifiedTypeName
        else { return .visitChildren }
        if declaration.isVisibleToUsers(hiddenTypes: []) { visible.insert(name) } else { hidden.insert(name) }
        return .visitChildren
    }
}
#endif
