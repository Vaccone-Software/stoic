enum Suggestions {
    static let limit = 3

    static func normalized(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "_", "-", " ": continue
            case "A"..."Z": out.append(Unicode.Scalar(UInt8(truncatingIfNeeded: scalar.value) | 0x20))
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    static func threshold(forLength length: Int) -> Int {
        min(2, length / 3)
    }

    static func nearest(to input: String, among candidates: [String]) -> [String] {
        SuggestionIndex(candidates).nearest(to: input)
    }

    static func damerauLevenshtein(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        distance(a, b, within: a.count + b.count) ?? a.count + b.count
    }

    static func bagDistance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        var (i, j, onlyA, onlyB) = (0, 0, 0, 0)
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                i += 1
                j += 1
            } else if a[i] < b[j] {
                onlyA += 1
                i += 1
            } else {
                onlyB += 1
                j += 1
            }
        }
        return max(onlyA + a.count - i, onlyB + b.count - j)
    }

    static func distance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar], within limit: Int) -> Int? {
        let n = a.count
        let m = b.count
        guard abs(n - m) <= limit else { return nil }
        if n == 0 || m == 0 { return max(n, m) }
        let cap = limit + 1
        let width = m + 2
        var d = [Int](repeating: cap, count: (n + 2) * width)
        for i in 0...n { d[(i + 1) * width + 1] = min(i, cap) }
        for j in 0...m { d[width + j + 1] = min(j, cap) }
        for i in 1...n {
            var lastMatchingColumn = 0
            let low = max(1, i - limit)
            let high = min(m, i + limit)
            for j in max(1, low - limit - 1)...high {
                let matches = a[i - 1] == b[j - 1]
                if j >= low {
                    var k = 0
                    var row = i - 1
                    while row >= max(1, i - limit - 1) {
                        if a[row - 1] == b[j - 1] {
                            k = row
                            break
                        }
                        row -= 1
                    }
                    let l = lastMatchingColumn
                    let value = min(
                        d[i * width + j] + (matches ? 0 : 1),
                        d[(i + 1) * width + j] + 1,
                        d[i * width + j + 1] + 1,
                        d[k * width + l] + (i - k - 1) + 1 + (j - l - 1)
                    )
                    d[(i + 1) * width + j + 1] = min(value, cap)
                }
                if matches { lastMatchingColumn = j }
            }
        }
        let result = d[(n + 1) * width + m + 1]
        return result <= limit ? result : nil
    }
}

struct SuggestionIndex: Sendable {
    private let names: [String]
    private let spellings: [[Unicode.Scalar]]
    private let letters: [[Unicode.Scalar]]

    init(_ names: [String]) {
        self.names = names
        spellings = names.map { Array(Suggestions.normalized($0).unicodeScalars) }
        letters = spellings.map { $0.sorted() }
    }

    func nearest(to input: String) -> [String] {
        let wanted = Array(Suggestions.normalized(input).unicodeScalars)
        guard wanted.count <= 128 else { return [] }
        let allowed = Suggestions.threshold(forLength: wanted.count)
        let wantedLetters = wanted.sorted()
        var scored: [(distance: Int, order: Int, name: String)] = []
        var seen: Set<String> = []
        for (order, name) in names.enumerated() {
            guard abs(spellings[order].count - wanted.count) <= allowed,
                Suggestions.bagDistance(wantedLetters, letters[order]) <= allowed,
                let distance = Suggestions.distance(wanted, spellings[order], within: allowed),
                seen.insert(name).inserted
            else { continue }
            scored.append((distance, order, name))
        }
        scored.sort { ($0.distance, $0.order) < ($1.distance, $1.order) }
        return scored.prefix(Suggestions.limit).map(\.name)
    }
}
