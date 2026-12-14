import StoicJSON
import StoicSchema
import Testing

typealias SchemaIssue = StoicSchema.Issue

struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func json(_ text: String) -> JSONValue {
    do throws(JSONParseError) {
        return try JSONValue(parsing: text)
    } catch {
        Testing.Issue.record("test JSON does not parse: \(error)")
        return .null
    }
}

extension Collection where Element == SchemaIssue {
    var locations: [String] {
        map { "\($0.path) \($0.code)" }
    }

    var errorCount: Int { filter { $0.severity == .error }.count }
}

func at(_ keys: String...) -> JSONPath {
    JSONPath(keys.map { .key($0) })
}

func fail(_ message: String, sourceLocation: Testing.SourceLocation = #_sourceLocation) {
    Testing.Issue.record(Comment(rawValue: message), sourceLocation: sourceLocation)
}
