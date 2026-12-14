import Foundation

func single(_ text: String) -> Unicode.Scalar? {
    let scalars = text.unicodeScalars
    return scalars.count == 1 ? scalars.first : nil
}

func base(of scalar: Unicode.Scalar) -> Unicode.Scalar {
    let decomposed = String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars
    guard let first = decomposed.first, first.properties.generalCategory != .nonspacingMark else { return scalar }
    let marksOnly = decomposed.dropFirst().allSatisfy { $0.properties.generalCategory == .nonspacingMark }
    return marksOnly ? first : scalar
}

func fold(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
    let stripped = base(of: scalar)
    if let upper = single(stripped.properties.uppercaseMapping), let lower = single(upper.properties.lowercaseMapping) {
        return lower
    }
    return single(stripped.properties.lowercaseMapping) ?? stripped
}

var keys: [UInt32] = []
var values: [UInt32] = []
for value in UInt32(0x80)...0x10FFFF {
    guard let scalar = Unicode.Scalar(value) else { continue }
    let folded = fold(scalar)
    if folded != scalar {
        keys.append(value)
        values.append(folded.value)
    }
}

func rows(_ numbers: [UInt32]) -> String {
    stride(from: 0, to: numbers.count, by: 12).map { start in
        "        " + numbers[start..<min(start + 12, numbers.count)].map { "0x" + String($0, radix: 16, uppercase: true) }
            .joined(separator: ", ") + ","
    }.joined(separator: "\n")
}

let source = """
enum FoldTable {
    static let keys: [UInt32] = [
\(rows(keys))
    ]

    static let values: [UInt32] = [
\(rows(values))
    ]
}

"""

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Sources/StoicFuzzy/FoldTable.swift")
try source.write(to: output, atomically: true, encoding: .utf8)
print("\(keys.count) folds written to \(output.path)")
