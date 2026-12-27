struct Highlight: Sendable {
    let field: Int
    let range: Range<String.Index>
}

struct Highlighter {
    private struct Run {
        let field: Int
        let units: Range<Int>
    }

    private let storage: Storage
    private var table: [Int32] = []
    private var units: [Int] = []
    private var runs: [Run] = []

    init(storage: Storage) {
        self.storage = storage
    }

    mutating func highlights(of found: Found) -> [Highlight] {
        let fields = storage.fieldRange(of: found.offset)
        runs.removeAll(keepingCapacity: true)
        for position in 0..<fields.count {
            units.removeAll(keepingCapacity: true)
            collectUnits(of: found, at: position, in: storage.fields[fields.lowerBound + position])
            units.sort()
            appendRuns(at: position)
        }
        return runs.map { run in
            let fieldIndex = fields.lowerBound + run.field
            return Highlight(field: run.field, range: textRange(of: run.units, fieldIndex: fieldIndex))
        }
    }

    private mutating func collectUnits(of found: Found, at position: Int, in field: Field) {
        if found.place.level == .exact && found.place.field == position {
            Alignment(storage: storage, field: field).appendWords(to: &units)
        }
        for term in found.terms where term.place.field == position {
            Alignment(storage: storage, field: field)
                .appendPositions(of: term.units, fromWordStarts: term.fromWordStarts, table: &table, to: &units)
        }
    }

    private mutating func appendRuns(at position: Int) {
        guard var run = units.first.map({ $0..<$0 + 1 }) else { return }
        for unit in units.dropFirst() where unit >= run.upperBound {
            if unit > run.upperBound {
                runs.append(Run(field: position, units: run))
                run = unit..<unit + 1
            } else {
                run = run.lowerBound..<unit + 1
            }
        }
        runs.append(Run(field: position, units: run))
    }

    private func textRange(of units: Range<Int>, fieldIndex: Int) -> Range<String.Index> {
        let field = storage.fields[fieldIndex]
        let utf8 = storage.texts[fieldIndex].utf8
        let lower = utf8.index(utf8.startIndex, offsetBy: storage.utf8Offset(field: field, unit: units.lowerBound))
        let upper = utf8.index(utf8.startIndex, offsetBy: storage.utf8Offset(field: field, unit: units.upperBound))
        return lower..<upper
    }
}
