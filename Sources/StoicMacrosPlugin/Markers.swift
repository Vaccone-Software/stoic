#if STOIC_MACROS
import SwiftDiagnostics
import SwiftSyntax

enum MarkerKind: String, CaseIterable {
    case key = "Key"
    case secret = "Secret"
    case unit = "Unit"
    case aliases = "Aliases"
    case deprecated = "Deprecated"
    case nullable = "Nullable"
    case ignored = "Ignored"
    case unknownCase = "UnknownCase"
    case lossy = "Lossy"
    case codable = "Codable"
    case preserveUnknownKeys = "PreserveUnknownKeys"
    case dateFormat = "DateFormat"
    case urlFormat = "URLFormat"
    case dataFormat = "DataFormat"
    case range = "Range"
    case greaterThan = "GreaterThan"
    case lessThan = "LessThan"
    case multipleOf = "MultipleOf"
    case length = "Length"
    case pattern = "Pattern"
    case count = "Count"
    case unique = "Unique"
    case finite = "Finite"

    var isConstraint: Bool {
        switch self {
        case .range, .greaterThan, .lessThan, .multipleOf, .length, .pattern, .count, .unique, .finite: true
        default: false
        }
    }

    var isFormat: Bool {
        switch self {
        case .dateFormat, .urlFormat, .dataFormat: true
        default: false
        }
    }

    var formatSubject: String {
        switch self {
        case .dateFormat: "Date"
        case .urlFormat: "URL"
        default: "Data"
        }
    }

    var constrainsNumbers: Bool {
        switch self {
        case .range, .greaterThan, .lessThan, .multipleOf, .finite: true
        default: false
        }
    }

    var constrainsStrings: Bool {
        self == .length || self == .pattern
    }

    var constrainsCollections: Bool {
        self == .count || self == .unique
    }

    var spelling: String { "@" + rawValue }
}

struct Marker {
    var kind: MarkerKind
    var node: Syntax
    var arguments: [LabeledExprSyntax]
    var name: String

    var removalFixIts: [FixIt] {
        node.is(AttributeSyntax.self) ? [.removing(node, "remove \(name)")] : []
    }

    var constraintCode: String {
        precondition(kind.isConstraint)
        let method = kind.rawValue.lowercasingFirst
        guard !arguments.isEmpty else { return "." + method }
        let text = arguments.map { argument in
            (argument.label.map { $0.text + ": " } ?? "") + argument.expression.trimmedDescription
        }.joined(separator: ", ")
        return ".\(method)(\(text))"
    }
}

func markers(in attributes: AttributeListSyntax) -> [Marker] {
    attributes.compactMap { element in
        guard case .attribute(let attribute) = element else { return nil }
        let name: String?
        if let identifier = attribute.attributeName.as(IdentifierTypeSyntax.self) {
            name = identifier.name.text
        } else if let member = attribute.attributeName.as(MemberTypeSyntax.self) {
            name = member.name.text
        } else {
            name = nil
        }
        guard let name, let kind = MarkerKind(rawValue: name) else { return nil }
        var arguments: [LabeledExprSyntax] = []
        if case .argumentList(let list)? = attribute.arguments { arguments = Array(list) }
        return Marker(kind: kind, node: Syntax(attribute), arguments: arguments, name: kind.spelling)
    }
}

func plainStringLiteral(_ expression: ExprSyntax) -> (value: String, source: String)? {
    guard let literal = expression.as(StringLiteralExprSyntax.self),
        literal.segments.allSatisfy({ $0.is(StringSegmentSyntax.self) })
    else { return nil }
    let raw = literal.segments.compactMap { $0.as(StringSegmentSyntax.self)?.content.text }.joined()
    return (unescape(raw), expression.trimmedDescription)
}

private func unescape(_ raw: String) -> String {
    guard raw.contains("\\") else { return raw }
    var out = ""
    var iterator = raw.makeIterator()
    while let character = iterator.next() {
        guard character == "\\", let next = iterator.next() else {
            out.append(character)
            continue
        }
        switch next {
        case "n": out.append("\n")
        case "t": out.append("\t")
        case "r": out.append("\r")
        case "0": out.append("\0")
        default: out.append(next)
        }
    }
    return out
}
#endif
