struct Alignment {
    static let unreachable = Int32.max / 2

    let units: [UInt32]
    let starts: [Bool]
    let base: Int
    let count: Int

    init(storage: Storage, field: Field) {
        units = storage.units
        starts = storage.starts
        base = field.unitStart
        count = field.unitCount
    }

    func contains(inOrder term: [UInt32]) -> Bool {
        var next = 0
        for index in 0..<count where units[base + index] == term[next] {
            next += 1
            if next == term.count { return true }
        }
        return false
    }

    func fewestRuns(_ term: [UInt32], fromWordStarts: Bool, previous: inout [Int32], current: inout [Int32]) -> Int32 {
        guard term.count <= count else { return Self.unreachable }
        if previous.count < count {
            previous = Array(repeating: 0, count: count)
            current = Array(repeating: 0, count: count)
        }
        for index in 0..<count {
            let allowed = units[base + index] == term[0] && (!fromWordStarts || starts[base + index])
            previous[index] = allowed ? 1 : Self.unreachable
        }
        for position in 1..<max(term.count, 1) {
            step(term[position], fromWordStarts: fromWordStarts, from: previous, into: &current)
            swap(&previous, &current)
        }
        return previous[0..<count].min() ?? Self.unreachable
    }

    private func step(_ letter: UInt32, fromWordStarts: Bool, from previous: [Int32], into current: inout [Int32]) {
        var before = Self.unreachable
        for index in 0..<count {
            if index >= 2 { before = min(before, previous[index - 2]) }
            guard units[base + index] == letter else {
                current[index] = Self.unreachable
                continue
            }
            var best = index >= 1 ? previous[index - 1] : Self.unreachable
            if (!fromWordStarts || starts[base + index]) && before < Self.unreachable {
                best = min(best, before + 1)
            }
            current[index] = best
        }
    }

    func appendPositions(of term: [UInt32], fromWordStarts: Bool, table: inout [Int32], to result: inout [Int]) {
        guard term.count <= count else { return }
        table.removeAll(keepingCapacity: true)
        table.append(contentsOf: repeatElement(Self.unreachable, count: term.count * count))
        for index in 0..<count where units[base + index] == term[0] && (!fromWordStarts || starts[base + index]) {
            table[index] = 1
        }
        for position in 1..<max(term.count, 1) {
            var before = Self.unreachable
            let row = position * count
            let above = row - count
            for index in 0..<count {
                if index >= 2 { before = min(before, table[above + index - 2]) }
                guard units[base + index] == term[position] else { continue }
                var best = index >= 1 ? table[above + index - 1] : Self.unreachable
                if (!fromWordStarts || starts[base + index]) && before < Self.unreachable {
                    best = min(best, before + 1)
                }
                table[row + index] = best
            }
        }
        let last = (term.count - 1) * count
        let fewest = table[last..<last + count].min() ?? Self.unreachable
        guard fewest < Self.unreachable, var index = table[last..<last + count].firstIndex(of: fewest) else { return }
        index -= last
        result.append(index)
        var position = term.count - 1
        while position > 0 {
            let value = table[position * count + index]
            let above = (position - 1) * count
            if index >= 1 && table[above + index - 1] == value {
                index -= 1
            } else {
                index = stride(from: index - 2, through: 0, by: -1).first { table[above + $0] == value - 1 } ?? 0
            }
            result.append(index)
            position -= 1
        }
    }

    func exactWords(_ terms: [[UInt32]]) -> Bool {
        var index = 0
        for term in terms {
            while index < count && units[base + index] == Folding.space { index += 1 }
            guard index + term.count <= count else { return false }
            for (offset, unit) in term.enumerated() where units[base + index + offset] != unit { return false }
            index += term.count
            if index < count && units[base + index] != Folding.space { return false }
        }
        while index < count && units[base + index] == Folding.space { index += 1 }
        return index == count
    }

    func appendWords(to result: inout [Int]) {
        for index in 0..<count where units[base + index] != Folding.space { result.append(index) }
    }
}
