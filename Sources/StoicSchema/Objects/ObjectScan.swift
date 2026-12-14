internal import StoicJSON

struct ExactKey: Hashable, Sendable {
    let value: String

    init(_ value: String) { self.value = value }

    static func == (lhs: ExactKey, rhs: ExactKey) -> Bool {
        lhs.value.utf8.elementsEqual(rhs.value.utf8)
    }

    func hash(into hasher: inout Hasher) {
        for byte in value.utf8 { hasher.combine(byte) }
        hasher.combine(0xFF as UInt8)
    }
}

struct DeclaredKey: Sendable {
    var key: String
    var aliases: [String]
}

struct DeclaredKeys: Sendable {
    let declared: [DeclaredKey]
    let spellings: KeySpellings
    let known: Set<ExactKey>
    private let exactOwners: [ExactKey: String]
    private let normalizedOwners: [String: String]
    private let canonical: [String: String]
    private let names: SuggestionIndex

    init(_ declared: [DeclaredKey], spellings: KeySpellings, in name: String) {
        checkDeclaredKeys(declared, in: name)
        self.declared = declared
        self.spellings = spellings
        var exactOwners: [ExactKey: String] = [:]
        var normalizedOwners: [String: String] = [:]
        var canonical: [String: String] = [:]
        var names: [String] = []
        for declaration in declared {
            exactOwners[ExactKey(declaration.key)] = declaration.key
            normalizedOwners[Suggestions.normalized(declaration.key)] = declaration.key
            names.append(declaration.key)
            for alias in declaration.aliases {
                exactOwners[ExactKey(alias)] = declaration.key
                normalizedOwners[Suggestions.normalized(alias)] = declaration.key
                canonical[alias] = declaration.key
                names.append(alias)
            }
        }
        known = Set(exactOwners.keys)
        self.exactOwners = exactOwners
        self.normalizedOwners = normalizedOwners
        self.canonical = canonical
        self.names = SuggestionIndex(names)
    }

    func owner(of key: String) -> String? {
        switch spellings {
        case .exact: exactOwners[ExactKey(key)]
        case .forgiving: normalizedOwners[Suggestions.normalized(key)]
        }
    }

    func suggestions(for key: String) -> [String] {
        var suggestions: [String] = []
        for name in names.nearest(to: key) {
            let field = canonical[name] ?? name
            if !suggestions.contains(field) { suggestions.append(field) }
        }
        return suggestions
    }
}

struct KeyHit {
    var value: JSONValue
    var spelling: String
    var isAlternateSpelling: Bool
}

struct ObjectScan {
    let object: JSONObject
    private let keys: DeclaredKeys
    private var claimed: Set<Int> = []
    private var byNormalizedKey: [String: [Int]]?
    private var hasUndeclaredMember: Bool?

    init(object: JSONObject, keys: DeclaredKeys) {
        self.object = object
        self.keys = keys
    }

    mutating func find(key: String, aliases: [String], state: inout DecodeState) -> KeyHit? {
        if let index = object.index(forKey: key) {
            claimed.insert(index)
            return KeyHit(value: object[index].value, spelling: key, isAlternateSpelling: false)
        }
        for alias in aliases {
            if let index = object.index(forKey: alias) {
                claimed.insert(index)
                return alternate(at: index, field: key, state: &state)
            }
        }
        guard keys.spellings == .forgiving else { return nil }
        if hasUndeclaredMember == nil {
            hasUndeclaredMember = object.contains { !keys.known.contains(ExactKey($0.key)) }
        }
        guard hasUndeclaredMember == true else { return nil }
        if byNormalizedKey == nil {
            var table: [String: [Int]] = [:]
            for index in object.indices {
                table[Suggestions.normalized(object[index].key), default: []].append(index)
            }
            byNormalizedKey = table
        }
        for spelling in [key] + aliases {
            for index in byNormalizedKey?[Suggestions.normalized(spelling)] ?? [] {
                guard !claimed.contains(index), !keys.known.contains(ExactKey(object[index].key)) else { continue }
                claimed.insert(index)
                return alternate(at: index, field: key, state: &state)
            }
        }
        return nil
    }

    private func alternate(at index: Int, field: String, state: inout DecodeState) -> KeyHit {
        let member = object[index]
        state.report(
            .deprecatedKey, severity: .warning,
            path: state.path.appending(key: field),
            sourcePath: state.inputPath.appending(key: member.key),
            target: .key,
            parameters: ["key": .string(member.key), "replacement": .string(field)],
            suggestions: [field], suggestionsAreFromInput: false)
        return KeyHit(value: member.value, spelling: member.key, isAlternateSpelling: true)
    }

    mutating func takePreserved() -> JSONObject {
        var kept = JSONObject()
        for index in object.indices where !claimed.contains(index) {
            let member = object[index]
            guard keys.owner(of: member.key) == nil else { continue }
            claimed.insert(index)
            kept[member.key] = member.value
        }
        return kept
    }

    mutating func finish(policy: UnknownKeyPolicy, state: inout DecodeState) {
        guard claimed.count < object.count else { return }
        for index in object.indices where !claimed.contains(index) {
            let key = object[index].key
            let path = state.path.appending(key: key)
            let sourcePath = state.inputPath.appending(key: key)
            if let owner = keys.owner(of: key) {
                state.report(
                    .duplicateKey, path: path, sourcePath: sourcePath, target: .key,
                    parameters: ["key": .string(key), "other": .string(owner)],
                    suggestions: [], suggestionsAreFromInput: false)
                continue
            }
            switch policy {
            case .ignore, .preserve:
                continue
            case .reject, .warn:
                let severity: Issue.Severity
                var parameters: JSONObject = ["key": .string(key)]
                if policy == .warn {
                    severity = .warning
                } else if state.isLenient {
                    severity = .repaired
                    parameters["repair"] = .string("ignored it")
                } else {
                    severity = .error
                }
                state.report(
                    .unknownKey, severity: severity, path: path, sourcePath: sourcePath, target: .key,
                    parameters: parameters, suggestions: keys.suggestions(for: key), suggestionsAreFromInput: false)
            }
        }
    }
}

struct FieldSpec<V: Sendable> {
    var key: String
    var aliases: [String]
    var schema: Schema<V>
    var isSecret: Bool
    var deprecation: Deprecation?
    var defaultValue: V?
}

func readField<V: Sendable>(
    _ spec: FieldSpec<V>,
    scan: inout ObjectScan,
    state: inout DecodeState
) -> V? {
    guard let hit = scan.find(key: spec.key, aliases: spec.aliases, state: &state) else {
        if let value = spec.defaultValue { return value }
        if let value = spec.schema.absent() { return value }
        state.report(
            .missingKey, path: state.path.appending(key: spec.key), sourcePath: state.inputPath,
            parameters: ["key": .string(spec.key)], expected: spec.schema.node.expectation)
        return nil
    }
    state.push(key: spec.key, spelledAs: hit.spelling)
    defer { state.pop() }
    if let deprecation = spec.deprecation {
        var parameters: JSONObject = ["key": .string(spec.key)]
        if !deprecation.message.isEmpty { parameters["reason"] = .string(deprecation.message) }
        state.report(.deprecatedKey, severity: .warning, target: .key, parameters: parameters)
    }
    if spec.isSecret { state.secretDepth += 1 }
    defer { if spec.isSecret { state.secretDepth -= 1 } }
    let mark = state.issues.count
    let errorsBefore = state.errorCount
    if let value = spec.schema.decoder(hit.value, &state) { return value }
    if state.isLenient, let fallback = spec.defaultValue {
        var scratch = EncodeState(style: .full)
        let shown = spec.isSecret ? nil : spec.schema.encoder(fallback, &scratch).flatMap { encoded -> String? in
            switch encoded {
            case .array, .object: nil
            case .string, .number, .bool, .null: encoded.briefDescription
            }
        }
        state.repair(since: mark, errorsBefore: errorsBefore, using: shown)
        return fallback
    }
    return nil
}
