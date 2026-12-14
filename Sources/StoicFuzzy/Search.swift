struct Term {
    let units: [UInt32]
    let mask: UInt64
    let swaps: [[UInt32]]

    init(_ units: [UInt32]) {
        self.units = units
        mask = Folding.mask(of: units)
        swaps =
            units.count < 3
            ? []
            : (0..<units.count - 1).compactMap { index in
                guard units[index] != units[index + 1] else { return nil }
                var swapped = units
                swapped.swapAt(index, index + 1)
                return swapped
            }
    }

    static func parse(_ text: String, in storage: Storage) -> [Term]? {
        var terms: [Term] = []
        var current: [UInt32] = []
        var matchable = true
        for character in text {
            if character.isWhitespace {
                if !current.isEmpty { terms.append(Term(current)) }
                current = []
                continue
            }
            if let unit = storage.unit(forQuery: Folding.scalars(of: character)) {
                current.append(unit)
            } else {
                matchable = false
            }
        }
        if !current.isEmpty { terms.append(Term(current)) }
        return matchable ? terms : nil
    }
}

enum Level: Int, Comparable {
    case exact = 1, prefix, wordStarts, swapped, scattered

    static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct Place: Comparable {
    let level: Level
    let field: Int

    static func < (lhs: Place, rhs: Place) -> Bool {
        (lhs.level, lhs.field) < (rhs.level, rhs.field)
    }
}

struct TermPlace {
    let place: Place
    let units: [UInt32]
    let fromWordStarts: Bool
}

struct Found {
    let offset: Int
    let place: Place
    let terms: [TermPlace]
}

struct Search {
    let storage: Storage
    let terms: [Term]
    let limit: Int
    private var previous: [Int32] = []
    private var current: [Int32] = []
    private var buckets: [Place: [Found]] = [:]
    private var cutoff: Place?
    private var work = 0

    init(storage: Storage, terms: [Term], limit: Int) {
        self.storage = storage
        self.terms = terms
        self.limit = limit
    }

    mutating func run(stop: () -> Bool) -> [Found]? {
        let queryMask = terms.reduce(0) { $0 | $1.mask }
        let words = terms.map(\.units)
        if stop() { return nil }
        for candidate in 0..<storage.candidateCount where storage.masks[candidate] & queryMask == queryMask {
            if work >= 1 << 16 {
                work = 0
                if stop() { return nil }
            }
            if let found = evaluate(candidate, words: words) { insert(found) }
        }
        let ordered = buckets.keys.sorted().flatMap { buckets[$0] ?? [] }
        return Array(ordered.prefix(limit))
    }

    private mutating func evaluate(_ candidate: Int, words: [[UInt32]]) -> Found? {
        let fields = storage.fieldRange(of: candidate)
        for (position, fieldIndex) in fields.enumerated() {
            let field = storage.fields[fieldIndex]
            work += field.unitCount
            guard Alignment(storage: storage, field: field).exactWords(words) else { continue }
            let place = Place(level: .exact, field: position)
            guard admits(place) else { return nil }
            return Found(offset: candidate, place: place, terms: [])
        }
        var worst = Place(level: .exact, field: 0)
        var placed: [TermPlace] = []
        for term in terms {
            guard let best = bestPlace(of: term, in: fields) else { return nil }
            worst = max(worst, best.place)
            guard admits(worst) else { return nil }
            placed.append(best)
        }
        return Found(offset: candidate, place: worst, terms: placed)
    }

    private mutating func bestPlace(of term: Term, in fields: Range<Int>) -> TermPlace? {
        var best: TermPlace?
        for (position, fieldIndex) in fields.enumerated() {
            let ceiling = worstUseful(at: position, below: best?.place.level)
            guard let ceiling, ceiling >= .prefix else { break }
            let field = storage.fields[fieldIndex]
            guard field.mask & term.mask == term.mask, term.units.count <= field.unitCount else { continue }
            let alignment = Alignment(storage: storage, field: field)
            work += field.unitCount * term.units.count
            if let found = level(of: term, in: alignment, ceiling: ceiling) {
                best = TermPlace(place: Place(level: found.level, field: position), units: found.units, fromWordStarts: found.fromWordStarts)
                if found.level == .prefix { break }
            }
        }
        return best
    }

    private func worstUseful(at field: Int, below best: Level?) -> Level? {
        var ceiling = Level.scattered.rawValue
        if let best { ceiling = min(ceiling, best.rawValue - 1) }
        if let cutoff {
            ceiling = min(ceiling, field < cutoff.field ? cutoff.level.rawValue : cutoff.level.rawValue - 1)
        }
        return Level(rawValue: ceiling)
    }

    private mutating func level(of term: Term, in alignment: Alignment, ceiling: Level)
        -> (level: Level, units: [UInt32], fromWordStarts: Bool)?
    {
        let inOrder = alignment.contains(inOrder: term.units)
        if inOrder {
            let runs = alignment.fewestRuns(term.units, fromWordStarts: true, previous: &previous, current: &current)
            if runs == 1 { return (.prefix, term.units, true) }
            if runs < Alignment.unreachable && ceiling >= .wordStarts { return (.wordStarts, term.units, true) }
        }
        if ceiling >= .swapped {
            for swapped in term.swaps where alignment.contains(inOrder: swapped) {
                work += alignment.count * swapped.count
                let runs = alignment.fewestRuns(swapped, fromWordStarts: true, previous: &previous, current: &current)
                if runs < Alignment.unreachable { return (.swapped, swapped, true) }
            }
        }
        if inOrder && ceiling >= .scattered { return (.scattered, term.units, false) }
        return nil
    }

    private func admits(_ place: Place) -> Bool {
        guard let cutoff else { return true }
        return place < cutoff
    }

    private mutating func insert(_ found: Found) {
        buckets[found.place, default: []].append(found)
        guard limit < storage.candidateCount else { return }
        var total = 0
        for place in buckets.keys.sorted() {
            total += buckets[place]?.count ?? 0
            if total >= limit {
                cutoff = place
                return
            }
        }
    }
}

extension Place: Hashable {}
extension Level: Hashable {}
