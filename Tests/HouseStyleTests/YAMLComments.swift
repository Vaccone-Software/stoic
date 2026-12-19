#if STOIC_LINT
struct YAMLFile {
    private let lines: [Substring]
    private var quote: Character?
    private var flowDepth = 0

    static func comments(in source: String) throws -> [Comment] {
        var file = YAMLFile(lines: source.split(separator: "\n", omittingEmptySubsequences: false))
        return try file.read()
    }

    private init(lines: [Substring]) { self.lines = lines }

    private mutating func read() throws -> [Comment] {
        var found: [Comment] = []
        var index = 0
        while index < lines.count {
            let (code, comment) = splitComment(lines[index])
            if let comment { found.append(Comment(line: index + 1, text: comment)) }
            index += 1
            guard quote == nil, opensBlock(code) else { continue }
            let block = blockLines(from: index, parentIndent: indent(of: code))
            if isRunKey(code) {
                found += try ShellScript.comments(in: block.joined(separator: "\n"), firstLine: index + 1)
            }
            index += block.count
        }
        return found
    }

    private mutating func splitComment(_ line: Substring) -> (code: Substring, comment: String?) {
        var position = line.startIndex
        var previous: Character = " "
        var canStartQuote = true
        while position < line.endIndex {
            let character = line[position]
            let next = line.index(after: position)
            if let open = quote {
                if open == "\"", character == "\\", next < line.endIndex {
                    position = line.index(after: next)
                    continue
                }
                if character == open {
                    if open == "'", next < line.endIndex, line[next] == "'" {
                        position = line.index(after: next)
                        continue
                    }
                    quote = nil
                }
            } else if character == "#", previous.isWhitespace {
                return (line[..<position], String(line[position...]))
            } else if canStartQuote, character == "\"" || character == "'" {
                quote = character
                canStartQuote = false
            } else if character.isWhitespace {
                canStartQuote = canStartQuote || previous == ":"
            } else if "[{".contains(character), canStartQuote || flowDepth > 0 {
                flowDepth += 1
                canStartQuote = true
            } else if "]}".contains(character), flowDepth > 0 {
                flowDepth -= 1
                canStartQuote = false
            } else {
                let separatesFlowItems = character == "," && flowDepth > 0
                let startsListItem = character == "-" && canStartQuote && next < line.endIndex && line[next].isWhitespace
                canStartQuote = separatesFlowItems || startsListItem
            }
            previous = character
            position = next
        }
        return (line, nil)
    }

    private func opensBlock(_ code: Substring) -> Bool {
        code.contains(/(^|[:\-]) +([!&]\S+ +)*[|>][-+0-9]*\s*$/)
    }

    private func isRunKey(_ code: Substring) -> Bool {
        code.contains(/^[ \-]*["']?run["']?\s*:/)
    }

    private func indent(of line: Substring) -> Int { line.prefix { $0 == " " }.count }

    private func blockLines(from start: Int, parentIndent: Int) -> [String] {
        let body = lines[start...].prefix { line in
            line.allSatisfy(\.isWhitespace) || indent(of: line) > parentIndent
        }
        let first = body.first { !$0.allSatisfy(\.isWhitespace) }
        let blockIndent = first.map { indent(of: $0) } ?? 0
        let block = body.prefix { $0.allSatisfy(\.isWhitespace) || indent(of: $0) >= blockIndent }
        return block.map { String($0.dropFirst(blockIndent)) }
    }
}
#endif
