#if STOIC_LINT
public import Foundation

public struct Baseline: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Hashable, Comparable {
        public var file: String
        public var rule: String
        public var hash: String

        public init(file: String, rule: String, hash: String) {
            self.file = file
            self.rule = rule
            self.hash = hash
        }

        public static func < (lhs: Entry, rhs: Entry) -> Bool {
            (lhs.file, lhs.rule, lhs.hash) < (rhs.file, rhs.rule, rhs.hash)
        }
    }

    public var version: Int
    public var entries: [Entry]
    public var suppressions: [Entry]?

    public init(entries: [Entry] = [], suppressions: [Entry]? = nil) {
        self.version = 1
        self.entries = entries.sorted()
        self.suppressions = suppressions?.sorted()
    }

    public init(recording findings: [Finding], suppressed: [Finding] = [], relativeTo root: String) {
        self.init(
            entries: findings.map { Self.entry(for: $0, relativeTo: root) },
            suppressions: suppressed.map { Self.entry(for: $0, relativeTo: root) })
    }

    public func partition(
        _ findings: [Finding], relativeTo root: String
    ) -> (new: [Finding], accepted: [Finding], stale: [Entry]) {
        Self.match(findings, against: entries, relativeTo: root)
    }

    public func partitionSuppressions(
        _ suppressed: [Finding], relativeTo root: String
    ) -> (new: [Finding], stale: [Entry])? {
        guard let suppressions else { return nil }
        let split = Self.match(suppressed, against: suppressions, relativeTo: root)
        return (split.new, split.stale)
    }

    private static func match(
        _ findings: [Finding], against entries: [Entry], relativeTo root: String
    ) -> (new: [Finding], accepted: [Finding], stale: [Entry]) {
        var remaining: [Entry: Int] = [:]
        for entry in entries { remaining[entry, default: 0] += 1 }
        var new: [Finding] = []
        var accepted: [Finding] = []
        for finding in findings {
            let entry = Self.entry(for: finding, relativeTo: root)
            if let count = remaining[entry], count > 0 {
                remaining[entry] = count - 1
                accepted.append(finding)
            } else {
                new.append(finding)
            }
        }
        let stale = remaining.flatMap { entry, count in Array(repeating: entry, count: count) }.sorted()
        return (new, accepted, stale)
    }

    static func entry(for finding: Finding, relativeTo root: String) -> Entry {
        Entry(
            file: Self.relativePath(finding.file, to: root),
            rule: finding.rule.rawValue,
            hash: Self.hash(ofLine: finding.sourceLine)
        )
    }

    public static func relativePath(_ path: String, to root: String) -> String {
        var prefix = root
        while prefix.count > 1, prefix.hasSuffix("/") { prefix.removeLast() }
        if prefix.isEmpty { return path }
        if prefix == "/" { return String(path.dropFirst()) }
        return path.hasPrefix(prefix + "/") ? String(path.dropFirst(prefix.count + 1)) : path
    }

    public static func hash(ofLine line: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in line.trimmingSpaces().utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01b3
        }
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data("\n".utf8)
    }

    public static func decode(_ data: Data) throws -> Baseline {
        let baseline = try JSONDecoder().decode(Baseline.self, from: data)
        guard baseline.version == 1 else { throw BaselineError.unsupportedVersion(baseline.version) }
        return baseline
    }
}

public enum BaselineError: Error, CustomStringConvertible, Equatable {
    case unsupportedVersion(Int)

    public var description: String {
        switch self {
        case .unsupportedVersion(let version):
            return "baseline version \(version) is not supported by this stoic-lint (it reads version 1)"
        }
    }
}

#endif
