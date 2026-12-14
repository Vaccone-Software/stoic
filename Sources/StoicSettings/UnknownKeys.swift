internal import StoicJSON
internal import StoicSchema

enum UnknownKeys {
    static func carrying(_ loaded: JSONValue, into encoded: JSONValue, node: SchemaNode) -> JSONValue {
        var result = encoded
        merge(loaded, into: &result, node: node)
        return result
    }

    private static func merge(_ loaded: JSONValue, into encoded: inout JSONValue, node: SchemaNode) {
        switch node {
        case .optional(let wrapped, _):
            merge(loaded, into: &encoded, node: wrapped)
        case .object(let object):
            guard case .object(let loadedObject) = loaded, case .object(var out) = encoded else { return }
            var declared: Set<String> = []
            for field in object.fields {
                declared.insert(field.key)
                declared.formUnion(field.aliases)
            }
            if let versioning = object.versioning { declared.insert(versioning.key) }

            for member in loadedObject where !declared.contains(member.key) && out[member.key] == nil {
                out[member.key] = member.value
            }
            for field in object.fields {
                guard let loadedChild = loadedObject[field.key], holdsObject(field.node) else { continue }
                var child = out[field.key] ?? .object(JSONObject())
                merge(loadedChild, into: &child, node: field.node)
                if out[field.key] != nil || child.object?.isEmpty == false { out[field.key] = child }
            }
            encoded = .object(out)
        default:
            return
        }
    }

    private static func holdsObject(_ node: SchemaNode) -> Bool {
        switch node {
        case .object: true
        case .optional(let wrapped, _): holdsObject(wrapped)
        default: false
        }
    }
}

struct RepairedField: Sendable, Equatable {
    let path: JSONPath
    let original: JSONValue
    let repairedTo: JSONValue?
    let table: Table?

    struct Table: Sendable, Equatable {
        let path: JSONPath
        let loaded: JSONValue?
        let preceding: [String]
    }

    init(path: JSONPath, original: JSONValue, repairedTo: JSONValue?, table: Table? = nil) {
        self.path = path
        self.original = original
        self.repairedTo = repairedTo
        self.table = table
    }

    static func found(in issues: [Issue], document: JSONValue?, repaired: JSONValue) -> [RepairedField] {
        guard let document else { return [] }
        return issues.compactMap { issue in
            guard issue.severity == .repaired || issue.code == .droppedEntry,
                  issue.path.components.allSatisfy({ if case .key = $0 { true } else { false } }),
                  let original = document.value(at: issue.path) else { return nil }
            guard issue.code == .droppedEntry else {
                return RepairedField(path: issue.path, original: original, repairedTo: repaired.value(at: issue.path))
            }
            guard let table = issue.path.parent, case .key(let key)? = issue.path.components.last else { return nil }
            var preceding: [String] = []
            if case .object(let members)? = document.value(at: table) {
                preceding = members.keys.prefix { $0 != key }.reversed()
            }
            return RepairedField(
                path: issue.path, original: original, repairedTo: nil,
                table: Table(path: table, loaded: repaired.value(at: table), preceding: preceding))
        }
    }

    static func restoring(_ fields: [RepairedField], into encoded: JSONValue, full: JSONValue) -> (JSONValue, [RepairedField]) {
        var result = encoded
        var carried: [RepairedField] = []
        for field in fields where full.value(at: field.path) == field.repairedTo {
            if let table = field.table {
                guard !table.isEmptied(in: full), let restored = table.restoring(field, into: result) else { continue }
                result = restored
                carried.append(field)
            } else if let restored = result.setting(field.original, at: field.path) {
                result = restored
                carried.append(field)
            }
        }
        return (result, carried)
    }
}

extension RepairedField.Table {
    func isEmptied(in full: JSONValue) -> Bool {
        guard case .object(let before)? = loaded, !before.isEmpty else { return false }
        guard let now = full.value(at: path) else { return true }
        return now.object?.isEmpty ?? false
    }

    func restoring(_ field: RepairedField, into encoded: JSONValue) -> JSONValue? {
        guard case .key(let key)? = field.path.components.last else { return nil }
        let members: JSONObject
        switch encoded.value(at: path) {
        case .object(let existing)?: members = existing
        case nil: members = JSONObject()
        default: return nil
        }
        guard members[key] == nil else { return encoded }
        let entry = JSONObject.Member(key: key, value: field.original)
        var ordered = Array(members)
        let after = preceding.lazy.compactMap { name in ordered.firstIndex { $0.key == name } }.first
        ordered.insert(entry, at: after.map { $0 + 1 } ?? 0)
        return encoded.setting(.object(JSONObject(ordered)), at: path)
    }
}

extension JSONValue {
    func value(at path: JSONPath) -> JSONValue? {
        var node = self
        for component in path.components {
            switch component {
            case .key(let key):
                guard let next = node.object?[key] else { return nil }
                node = next
            case .index(let index):
                guard case .array(let elements) = node, elements.indices.contains(index) else { return nil }
                node = elements[index]
            }
        }
        return node
    }

    func setting(_ value: JSONValue, at path: JSONPath) -> JSONValue? {
        guard let first = path.components.first else { return value }
        guard case .key(let key) = first, case .object(var object) = self else { return nil }
        let rest = JSONPath(Array(path.components.dropFirst()))
        guard let child = (object[key] ?? .object(JSONObject())).setting(value, at: rest) else { return nil }
        object[key] = child
        return .object(object)
    }
}
