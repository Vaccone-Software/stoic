struct Field: Sendable {
    let unitStart: Int
    let unitCount: Int
    let originStart: Int
    let mask: UInt64
}

struct Storage: Sendable {
    var units: [UInt32] = []
    var starts: [Bool] = []
    var origins: [Int] = []
    var fields: [Field] = []
    var texts: [String] = []
    var fieldStarts: [Int] = [0]
    var masks: [UInt64] = []
    var interned: [[UInt32]: UInt32] = [:]

    var candidateCount: Int { masks.count }

    func fieldRange(of candidate: Int) -> Range<Int> {
        fieldStarts[candidate]..<fieldStarts[candidate + 1]
    }

    mutating func append(candidate texts: [String]) {
        var mask: UInt64 = 0
        for text in texts {
            let field = append(field: text)
            mask |= field.mask
        }
        masks.append(mask)
        fieldStarts.append(fields.count)
    }

    private mutating func append(field text: String) -> Field {
        let unitStart = units.count
        let field: Field
        if let ascii = Self.asciiPrefix(of: text) {
            let kinds = ascii.map(Kind.init(ascii:))
            for byte in ascii {
                units.append(Kind(ascii: byte) == .space ? Folding.space : Folding.fold(UInt32(byte)))
            }
            starts.append(contentsOf: Kind.wordStarts(kinds))
            field = Field(
                unitStart: unitStart, unitCount: ascii.count, originStart: -1,
                mask: Folding.mask(of: units[unitStart...]))
        } else {
            let originStart = origins.count
            var kinds: [Kind] = []
            var offset = 0
            for character in text.prefix(Folding.fieldLimit) {
                kinds.append(Kind(character))
                units.append(unit(for: Folding.scalars(of: character)))
                origins.append(offset)
                offset += character.utf8.count
            }
            origins.append(offset)
            starts.append(contentsOf: Kind.wordStarts(kinds))
            field = Field(
                unitStart: unitStart, unitCount: kinds.count, originStart: originStart,
                mask: Folding.mask(of: units[unitStart...]))
        }
        fields.append(field)
        self.texts.append(text)
        return field
    }

    private mutating func unit(for scalars: [UInt32]) -> UInt32 {
        if scalars.count == 1 { return scalars[0] }
        if let known = interned[scalars] { return known }
        let unit = 0x110000 + UInt32(interned.count)
        interned[scalars] = unit
        return unit
    }

    func unit(forQuery scalars: [UInt32]) -> UInt32? {
        scalars.count == 1 ? scalars[0] : interned[scalars]
    }

    private static func asciiPrefix(of text: String) -> [UInt8]? {
        var bytes: [UInt8] = []
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if byte >= 0x80 || (previous == 0x0D && byte == 0x0A) { return nil }
            if bytes.count < Folding.fieldLimit { bytes.append(byte) }
            previous = byte
        }
        return bytes
    }

    func utf8Offset(field: Field, unit index: Int) -> Int {
        field.originStart < 0 ? index : origins[field.originStart + index]
    }
}
