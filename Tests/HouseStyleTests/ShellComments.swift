#if STOIC_LINT
struct ShellScript {
    private let bytes: [UInt8]
    private var index = 0
    private var line: Int
    private var heredocs: [(delimiter: String, isIndented: Bool)] = []
    private var found: [Comment] = []

    struct Unreadable: Error, CustomStringConvertible {
        var description: String
    }

    static func comments(in source: String, firstLine: Int = 1) throws -> [Comment] {
        var script = ShellScript(source, firstLine: firstLine)
        if source.hasPrefix("#!") { script.skipLine() }
        try script.readCode(until: nil)
        return script.found
    }

    private init(_ source: String, firstLine: Int) {
        bytes = Array(source.utf8)
        line = firstLine
    }

    private func peek(_ offset: Int = 0) -> UInt8? {
        index + offset < bytes.count ? bytes[index + offset] : nil
    }

    private func isAt(_ text: StaticString) -> Bool {
        bytes[index...].starts(with: String(describing: text).utf8)
    }

    private mutating func advance(_ count: Int = 1) {
        for _ in 0..<count where index < bytes.count {
            if bytes[index] == UInt8(ascii: "\n") { line += 1 }
            index += 1
        }
    }

    @discardableResult
    private mutating func skipLine() -> String {
        let start = index
        while let byte = peek(), byte != UInt8(ascii: "\n") { index += 1 }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private var isAtWordStart: Bool {
        index == 0 || " \t\n;&|()`".utf8.contains(bytes[index - 1])
    }

    private mutating func readCode(until close: UInt8?) throws {
        let start = line
        var openParentheses = 0
        while let byte = peek() {
            if byte == close, openParentheses == 0 {
                advance()
                return
            }
            switch byte {
            case UInt8(ascii: "\\"): advance(2)
            case UInt8(ascii: "'"): try readSingleQuoted()
            case UInt8(ascii: "\""): try readDoubleQuoted()
            case UInt8(ascii: "#") where isAtWordStart:
                let line = line
                found.append(Comment(line: line, text: skipLine()))
            case UInt8(ascii: "$") where try readExpansion(): break
            case UInt8(ascii: "<") where isAt("<<<"): advance(3)
            case UInt8(ascii: "<") where isAt("<<"): readHeredocStart()
            case UInt8(ascii: "\n"):
                advance()
                try skipHeredocs()
            default:
                if byte == UInt8(ascii: "(") { openParentheses += 1 }
                if byte == UInt8(ascii: ")"), openParentheses > 0 { openParentheses -= 1 }
                advance()
            }
        }
        if close != nil { throw Unreadable(description: "line \(start): an expansion never closes") }
    }

    private mutating func readExpansion() throws -> Bool {
        if isAt("$((") {
            advance(3)
            while peek() != nil, !isAt("))") { advance() }
            advance(2)
        } else if isAt("$(") {
            advance(2)
            try readCode(until: UInt8(ascii: ")"))
        } else if isAt("${") {
            advance(2)
            try readQuotable(until: UInt8(ascii: "}"), allowsSingleQuotes: true)
        } else {
            return false
        }
        return true
    }

    private mutating func readDoubleQuoted() throws {
        advance()
        try readQuotable(until: UInt8(ascii: "\""), allowsSingleQuotes: false)
    }

    private mutating func readQuotable(until close: UInt8, allowsSingleQuotes: Bool) throws {
        let start = line
        while let byte = peek() {
            if byte == close {
                advance()
                return
            }
            switch byte {
            case UInt8(ascii: "\\"): advance(2)
            case UInt8(ascii: "$") where try readExpansion(): break
            case UInt8(ascii: "\""): try readDoubleQuoted()
            case UInt8(ascii: "'") where allowsSingleQuotes: try readSingleQuoted()
            default: advance()
            }
        }
        throw Unreadable(description: "line \(start): a quote or expansion never closes")
    }

    private mutating func readSingleQuoted() throws {
        let start = line
        advance()
        while let byte = peek() {
            advance()
            if byte == UInt8(ascii: "'") { return }
        }
        throw Unreadable(description: "line \(start): a quote never closes")
    }

    private mutating func readHeredocStart() {
        advance(2)
        let isIndented = peek() == UInt8(ascii: "-")
        if isIndented { advance() }
        while peek() == UInt8(ascii: " ") { advance() }
        let start = index
        while let byte = peek(), !" \t\n;&|)>".utf8.contains(byte) { advance() }
        let delimiter = String(decoding: bytes[start..<index], as: UTF8.self).filter { !"'\"\\".contains($0) }
        heredocs.append((delimiter, isIndented))
    }

    private mutating func skipHeredocs() throws {
        for heredoc in heredocs {
            let start = line
            while true {
                guard peek() != nil else {
                    throw Unreadable(description: "line \(start): the heredoc \(heredoc.delimiter) never closes")
                }
                let text = skipLine()
                advance()
                if (heredoc.isIndented ? String(text.drop { $0 == "\t" }) : text) == heredoc.delimiter { break }
            }
        }
        heredocs = []
    }
}
#endif
