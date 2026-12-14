package struct NumberLexemeScanner: Sequence, IteratorProtocol {
    package enum Section: Sendable {
        case integer
        case fraction
        case exponent
    }

    package enum Element: Sendable {
        case minus(in: Section)
        case digit(UInt8, in: Section)
    }

    private var bytes: String.UTF8View.Iterator
    private var section = Section.integer

    package init(_ lexeme: String) {
        bytes = lexeme.utf8.makeIterator()
    }

    package mutating func next() -> Element? {
        while let byte = bytes.next() {
            switch byte {
            case UInt8(ascii: "-"):
                return .minus(in: section)
            case UInt8(ascii: "+"):
                continue
            case UInt8(ascii: "."):
                section = .fraction
            case UInt8(ascii: "e"), UInt8(ascii: "E"):
                section = .exponent
            default:
                return .digit(byte &- 0x30, in: section)
            }
        }
        return nil
    }
}
