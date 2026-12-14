enum Folding {
    static let space: UInt32 = 0x20
    static let fieldLimit = 1024

    static func fold(_ scalar: UInt32) -> UInt32 {
        if scalar < 0x80 {
            return scalar >= 0x41 && scalar <= 0x5A ? scalar + 0x20 : scalar
        }
        var low = 0
        var high = FoldTable.keys.count
        while low < high {
            let middle = (low + high) / 2
            let key = FoldTable.keys[middle]
            if key == scalar { return FoldTable.values[middle] }
            if key < scalar { low = middle + 1 } else { high = middle }
        }
        return scalar
    }

    static func scalars(of character: Character) -> [UInt32] {
        if character.isWhitespace { return [space] }
        var folded: [UInt32] = []
        for scalar in character.unicodeScalars {
            if !folded.isEmpty && scalar.properties.generalCategory == .nonspacingMark { continue }
            folded.append(fold(scalar.value))
        }
        return folded
    }

    static func mask(of unit: UInt32) -> UInt64 {
        switch unit {
        case space: 0
        case 0x61...0x7A: 1 << UInt64(unit - 0x61)
        case 0x30...0x39: 1 << UInt64(26 + unit - 0x30)
        default: 1 << UInt64(36 + unit % 28)
        }
    }

    static func mask(of units: some Sequence<UInt32>) -> UInt64 {
        units.reduce(0) { $0 | mask(of: $1) }
    }
}

enum Kind: UInt8 {
    case space, upper, lower, letter, digit, other

    var isLetter: Bool { self == .upper || self == .lower || self == .letter }
    var isLetterOrDigit: Bool { isLetter || self == .digit }

    init(ascii byte: UInt8) {
        switch byte {
        case 0x09...0x0D, 0x20: self = .space
        case 0x41...0x5A: self = .upper
        case 0x61...0x7A: self = .lower
        case 0x30...0x39: self = .digit
        default: self = .other
        }
    }

    init(_ character: Character) {
        if character.isWhitespace {
            self = .space
            return
        }
        guard let first = character.unicodeScalars.first else {
            self = .other
            return
        }
        switch first.properties.generalCategory {
        case .uppercaseLetter, .titlecaseLetter: self = .upper
        case .lowercaseLetter: self = .lower
        case .modifierLetter, .otherLetter: self = .letter
        case .decimalNumber, .letterNumber, .otherNumber: self = .digit
        default: self = .other
        }
    }

    static func wordStarts(_ kinds: [Kind]) -> [Bool] {
        kinds.indices.map { index in
            let kind = kinds[index]
            if kind == .space { return false }
            if index == 0 { return true }
            let previous = kinds[index - 1]
            if previous == .space { return true }
            guard kind.isLetterOrDigit else { return false }
            if !previous.isLetterOrDigit { return true }
            if kind == .upper && previous == .lower { return true }
            if kind == .upper && previous == .upper && index + 1 < kinds.count && kinds[index + 1] == .lower { return true }
            if kind.isLetter && previous == .digit { return true }
            return kind == .digit && previous.isLetter
        }
    }
}
