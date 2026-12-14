internal import StoicJSON

struct DecodeState {
    let options: DecodeOptions
    let document: JSONDocument?

    var path = JSONPath()
    var inputPath = JSONPath()

    private(set) var issues: [Issue] = []
    private var offsets: [Range<Int>?] = []
    var errorCount = 0
    private var truncated = false

    var migratedRegion: JSONPath?

    var relocations: [(base: JSONPath, move: Relocation)] = []

    var secretDepth = 0

    var checker = ConstraintChecker()

    init(options: DecodeOptions, document: JSONDocument? = nil) {
        self.options = options
        self.document = document
    }

    var isLenient: Bool { options.mode == .lenient }

    mutating func push(key: String, spelledAs input: String? = nil) {
        path.components.append(.key(key))
        inputPath.components.append(.key(input ?? key))
    }

    mutating func push(index: Int) {
        path.components.append(.index(index))
        inputPath.components.append(.index(index))
    }

    mutating func pop() {
        path.components.removeLast()
        inputPath.components.removeLast()
    }

    enum Target {
        case value
        case key
    }

    mutating func report(
        _ code: IssueCode,
        severity: Issue.Severity = .error,
        path explicitPath: JSONPath? = nil,
        sourcePath explicitSourcePath: JSONPath? = nil,
        target: Target = .value,
        parameters: JSONObject = JSONObject(),
        expected: String? = nil,
        actual: String? = nil,
        suggestions: @autoclosure () -> [String] = [],
        suggestionsAreFromInput: Bool = true
    ) {
        if severity == .error { errorCount += 1 }
        if issues.count >= options.maxIssues {
            if !truncated {
                truncated = true
                issues.append(
                    Issue(
                        severity: .warning, code: .tooManyIssues,
                        parameters: ["limit": .number(JSONNumber(options.maxIssues))]))
                offsets.append(nil)
            }
            return
        }
        let redacted = secretDepth > 0
        issues.append(
            Issue(
                severity: severity,
                path: explicitPath ?? path,
                code: code,
                parameters: parameters,
                expected: expected,
                actual: redacted ? nil : actual,
                suggestions: redacted && suggestionsAreFromInput ? [] : suggestions()))
        offsets.append(offsets(at: explicitSourcePath ?? inputPath, target: target))
    }

    func resolvedIssues() -> [Issue] {
        guard let document else { return issues }
        var positioned: [Int] = []
        var ranges: [Range<Int>] = []
        for (index, offsets) in offsets.enumerated() {
            guard let offsets else { continue }
            positioned.append(index)
            ranges.append(offsets)
        }
        var resolved = issues
        for (index, range) in zip(positioned, document.ranges(ofOffsets: ranges)) {
            resolved[index].source = range
        }
        return resolved
    }

    mutating func apply(_ constraints: [Constraint], to value: JSONValue) -> Bool {
        guard !constraints.isEmpty else { return true }
        let violations = checker.violations(of: constraints, in: value)
        for violation in violations {
            report(
                violation.code,
                path: JSONPath(path.components + violation.relativePath.components),
                sourcePath: JSONPath(inputPath.components + violation.relativePath.components),
                parameters: violation.parameters, expected: violation.expected, actual: violation.actual,
                suggestions: violation.suggestions)
        }
        return violations.isEmpty
    }

    mutating func received(_ received: JSONValue, from input: JSONValue, keeps constraints: [Constraint]) -> Bool {
        guard !constraints.isEmpty, received != input else { return true }
        guard let broken = checker.violations(of: constraints, in: received).first else { return true }
        var parameters: JSONObject = ["constraint": .string(broken.expected)]
        if secretDepth == 0 { parameters["received"] = received }
        report(.precisionLoss, parameters: parameters, expected: broken.expected, actual: input.briefDescription)
        return false
    }

    private func offsets(at path: JSONPath, target: Target) -> Range<Int>? {
        guard let document else { return nil }
        if let region = migratedRegion { return document.offsets(of: region) }
        var current = original(of: path)
        if target == .key, let range = document.keyOffsets(of: current) { return range }
        while true {
            if let range = document.offsets(of: current) { return range }
            guard let parent = current.parent else { return nil }
            current = parent
        }
    }

    private func original(of path: JSONPath) -> JSONPath {
        var current = path
        for (base, move) in relocations.reversed() {
            let target = base.components + move.to.map { JSONPath.Component.key($0) }
            guard current.components.starts(with: target) else { continue }
            let rest = current.components.dropFirst(target.count)
            current = JSONPath(base.components + move.from.map { .key($0) } + rest)
        }
        return current
    }

    mutating func typeMismatch(expected: String, found json: JSONValue, hints: [String] = []) {
        let actual: String?
        switch json {
        case .string, .number, .bool: actual = json.briefDescription
        case .null, .array, .object: actual = nil
        }
        report(
            .typeMismatch, parameters: ["found": .string(json.kindName)], expected: expected, actual: actual,
            suggestions: hints)
    }

    mutating func repair(since mark: Int, errorsBefore: Int, using replacement: String?) {
        var index = mark
        while index < issues.count {
            if issues[index].severity == .error {
                issues[index].severity = .repaired
                if let replacement {
                    issues[index].parameters["repair"] = .string("used the default \(replacement)")
                } else {
                    issues[index].parameters["repair"] = .string("used the default")
                }
            }
            index += 1
        }
        errorCount = errorsBefore
    }
}

extension DecodeState {
    mutating func dropElement(at index: Int, since mark: Int, errorsBefore: Int) {
        let reason = issues[mark...].first { $0.severity == .error }?.message
        issues.removeSubrange(mark...)
        offsets.removeSubrange(mark...)
        errorCount = errorsBefore
        var parameters: JSONObject = ["index": .number(JSONNumber(index))]
        if let reason { parameters["reason"] = .string(reason) }
        report(.droppedElement, severity: .warning, parameters: parameters)
    }
}

extension DecodeState {
    mutating func dropEntry(key: String, since mark: Int, errorsBefore: Int) {
        let reason = issues[mark...].first { $0.severity == .error }?.message
        issues.removeSubrange(mark...)
        offsets.removeSubrange(mark...)
        errorCount = errorsBefore
        var parameters: JSONObject = ["key": .string(key)]
        if let reason { parameters["reason"] = .string(reason) }
        report(.droppedEntry, severity: .warning, parameters: parameters)
    }
}

struct EncodeState {
    var style: EncodeStyle
    var path = JSONPath()
    var problems: [Issue] = []

    init(style: EncodeStyle) {
        self.style = style
    }

    mutating func push(key: String) { path.components.append(.key(key)) }
    mutating func push(index: Int) { path.components.append(.index(index)) }
    mutating func pop() { path.components.removeLast() }

    mutating func notFinite(_ value: Double) {
        problems.append(
            Issue(
                path: path, code: .notFinite, expected: "a finite number",
                actual: value.isNaN ? "NaN" : (value < 0 ? "-infinity" : "infinity")))
    }
}
