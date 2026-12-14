package import StoicJSON

package struct FormatFailure: Error {
    package var message: String?
    package var suggestions: [String] = []

    package init(_ message: String? = nil, suggestions: [String] = []) {
        self.message = message
        self.suggestions = suggestions
    }
}

extension Schema {
    package static func formatted(
        name: String,
        format: String?,
        describe: String,
        keywords: JSONObject = JSONObject(),
        examples: [String],
        counterexamples: [String],
        parse: @escaping @Sendable (String) -> Result<Value, FormatFailure>,
        print: @escaping @Sendable (Value) -> String?
    ) -> Schema<Value> {
        let formatName = format ?? name
        let node = TransformNode(
            base: .string(constraints: []), name: name, description: describe,
            examples: examples.map { .string($0) }, format: format, keywords: keywords,
            counterexamples: counterexamples.map { TransformNode.Counterexample(.string($0), code: .invalidFormat) })
        return Schema(
            node: .transformed(node),
            decoder: { json, state in
                guard case .string(let text) = json else {
                    state.typeMismatch(expected: describe, found: json)
                    return nil
                }
                switch parse(text) {
                case .success(let value):
                    return value
                case .failure(let failure):
                    var parameters: JSONObject = ["format": .string(formatName)]
                    if let message = failure.message, state.secretDepth == 0 {
                        parameters["message"] = .string(message)
                    }
                    state.report(
                        .invalidFormat, parameters: parameters, expected: describe, actual: json.briefDescription,
                        suggestions: failure.suggestions)
                    return nil
                }
            },
            encoder: { value, state in
                guard let text = print(value) else {
                    state.unrepresentable(expected: describe)
                    return .null
                }
                return .string(text)
            })
    }
}

extension EncodeState {
    mutating func unrepresentable(expected: String, actual: String? = nil) {
        problems.append(Issue(path: path, code: .outOfRange, expected: expected, actual: actual))
    }
}
