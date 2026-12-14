internal import StoicJSON

struct ExactDecimal: Sendable, Hashable {
    var isNegative: Bool
    var coefficient: UInt128
    var exponent: Int

    init?(_ number: JSONNumber) {
        var negative = false
        var digits: [UInt8] = []
        var scale = 0
        var exponentValue = 0
        var exponentNegative = false
        var exponentDigits = 0
        for element in NumberLexemeScanner(number.lexeme) {
            switch element {
            case .minus(in: .exponent):
                exponentNegative = true
            case .minus:
                negative = true
            case .digit(let digit, in: .integer):
                digits.append(digit)
            case .digit(let digit, in: .fraction):
                scale += 1
                digits.append(digit)
            case .digit(let digit, in: .exponent):
                exponentDigits += 1
                guard exponentDigits <= 6 else { return nil }
                exponentValue = exponentValue * 10 + Int(digit)
            }
        }
        var start = 0
        while start < digits.count, digits[start] == 0 { start += 1 }
        var end = digits.count
        var trailing = 0
        while end > start, digits[end - 1] == 0 {
            end -= 1
            trailing += 1
        }
        let significant = digits[start..<end]
        guard significant.count <= 38 else { return nil }
        var value: UInt128 = 0
        for digit in significant { value = value * 10 + UInt128(digit) }
        if value == 0 {
            isNegative = false
            coefficient = 0
            exponent = 0
            return
        }
        isNegative = negative
        coefficient = value
        exponent = (exponentNegative ? -exponentValue : exponentValue) - scale + trailing
    }
}
