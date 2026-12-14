internal import StoicJSON
internal import StoicSchema

enum CanonicalLayout {
    static func arranged(_ value: JSONValue, as node: SchemaNode?, order: KeyOrder = KeyOrder()) -> JSONValue {
        arranged(value, as: node, order: order, at: [])
    }

    private static func arranged(_ value: JSONValue, as node: SchemaNode?, order: KeyOrder, at path: [String]) -> JSONValue {
        switch value {
        case .number(let number):
            return .number(JSONNumber(lexeme: number.canonicalLexeme) ?? number)
        case .array(let elements):
            guard case .array(let element, _)? = resolved(node) else {
                return .array(elements.map { arranged($0, as: nil, order: order, at: path) })
            }
            return .array(elements.map { arranged($0, as: element, order: order, at: path) })
        case .object(let object):
            return .object(arranged(object, as: node, order: order, at: path))
        case .null, .bool, .string:
            return value
        }
    }

    private static func arranged(_ object: JSONObject, as node: SchemaNode?, order: KeyOrder, at path: [String]) -> JSONObject {
        switch resolved(node) {
        case .object(let described)?:
            var keys: [(key: String, node: SchemaNode?)] = []
            if let versioning = described.versioning { keys.append((versioning.key, nil)) }
            let leading = keys.count
            keys += described.fields.map { ($0.key, $0.node) }
            return arranged(object, declared: keys, leading: leading, others: nil, order: order, at: path)
        case .dictionary(let valueNode, _)?:
            return arranged(object, declared: [], leading: 0, others: valueNode, order: order, at: path)
        case .union(let union)?:
            var keys: [(key: String, node: SchemaNode?)] = [(union.discriminator, nil)]
            if let tag = object[union.discriminator]?.string, let chosen = union.cases.first(where: { $0.tag == tag }) {
                if !chosen.isFlat {
                    keys.append((union.valueKey, chosen.node))
                } else if case .object(let payload)? = resolved(chosen.node) {
                    keys += payload.fields.map { ($0.key, $0.node) }
                }
            }
            return arranged(object, declared: keys, leading: 1, others: nil, order: order, at: path)
        default:
            return arranged(object, declared: [], leading: 0, others: nil, order: order, at: path)
        }
    }

    private static func arranged(
        _ object: JSONObject, declared: [(key: String, node: SchemaNode?)], leading: Int, others: SchemaNode?,
        order: KeyOrder, at path: [String]
    ) -> JSONObject {
        let listed = order.keys(at: path)
        var sequence: [(key: String, node: SchemaNode?)] = Array(declared[..<leading]).filter { !listed.contains($0.key) }
        for key in listed {
            sequence.append((key, declared.first { $0.key == key }?.node ?? others))
        }
        sequence += declared[leading...]
        var result = JSONObject()
        for (key, node) in sequence where !result.contains(key: key) {
            guard let value = object[key] else { continue }
            result[key] = arranged(value, as: node, order: order, at: path + [key])
        }
        let rest = object.keys.filter { !result.contains(key: $0) }
            .sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
        for key in rest {
            if let value = object[key] { result[key] = arranged(value, as: others, order: order, at: path + [key]) }
        }
        return result
    }

    private static func resolved(_ node: SchemaNode?) -> SchemaNode? {
        switch node {
        case .optional(let wrapped, _)?: resolved(wrapped)
        case .transformed(let transform)?: resolved(transform.base)
        case .lazy(_, let resolve)?: resolved(resolve())
        default: node
        }
    }
}
