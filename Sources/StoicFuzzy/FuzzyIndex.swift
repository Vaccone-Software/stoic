/// A list a person types into, filtered and ranked by what they typed.
///
/// Build it from the items in the app's own order, most preferred first,
/// with the text of each item to match. A search ranks matches by how well
/// the text matched (exact, prefix, initials, one swapped pair of letters,
/// letters in order), then by the field that matched, then by that input
/// order. There are no settings: the input order is how an app says what it
/// prefers. See design/36 for the full rules.
///
/// ```swift
/// let index = FuzzyIndex(projects) { [$0.name, $0.folder] }
/// let results = index.search("ldo", limit: 20)
/// ```
public struct FuzzyIndex<Item> {
    let items: [Item]
    let storage: Storage

    /// Indexes items for searching.
    ///
    /// - Parameters:
    ///   - items: The items, in the order the app prefers them.
    ///   - fields: The text to match for an item, most important first. Each
    ///     field is searched up to its first 1024 graphemes.
    public init(_ items: some Sequence<Item>, fields: (Item) -> [String]) {
        var storage = Storage()
        var kept: [Item] = []
        for item in items {
            storage.append(candidate: fields(item))
            kept.append(item)
        }
        self.items = kept
        self.storage = storage
    }

    /// The number of items indexed.
    public var count: Int { items.count }

    /// Searches on the caller's thread, for a list rebuilt on every render.
    ///
    /// - Parameters:
    ///   - query: What the person typed. Whitespace separates terms, and
    ///     every term must match. An empty query returns every item in
    ///     input order.
    ///   - limit: The most results to return. The results for a limit are
    ///     always the first of the results for any larger one.
    /// - Returns: The matches, best first.
    public func search(_ query: String, limit: Int = .max) -> FuzzyResults<Item> {
        run(query, limit: limit) { false } ?? FuzzyResults(query: query, matches: [])
    }

    func run(_ query: String, limit: Int, stop: () -> Bool) -> FuzzyResults<Item>? {
        if stop() { return nil }
        guard limit > 0 else { return FuzzyResults(query: query, matches: []) }
        guard let terms = Term.parse(query, in: storage) else { return FuzzyResults(query: query, matches: []) }
        if terms.isEmpty {
            var matches: [FuzzyMatch<Item>] = []
            matches.reserveCapacity(min(limit, items.count))
            for offset in 0..<min(limit, items.count) {
                matches.append(FuzzyMatch(item: items[offset], offset: offset, ranges: [:]))
            }
            return FuzzyResults(query: query, matches: matches)
        }
        var search = Search(storage: storage, terms: terms, limit: limit)
        guard let found = search.run(stop: stop) else { return nil }
        return FuzzyResults(query: query, matches: found.map(match))
    }

    private func match(_ found: Found) -> FuzzyMatch<Item> {
        let fields = Array(storage.fieldRange(of: found.offset))
        var positions: [Int: Set<Int>] = [:]
        if found.place.level == .exact {
            let field = storage.fields[fields[found.place.field]]
            positions[found.place.field] = Set(Alignment(storage: storage, field: field).words())
        }
        for term in found.terms {
            let field = storage.fields[fields[term.place.field]]
            let alignment = Alignment(storage: storage, field: field)
            if let aligned = alignment.positions(term.units, fromWordStarts: term.fromWordStarts) {
                positions[term.place.field, default: []].formUnion(aligned)
            }
        }
        var ranges: [Int: [Range<String.Index>]] = [:]
        for (position, units) in positions {
            let fieldIndex = fields[position]
            ranges[position] = Self.ranges(of: units.sorted(), in: storage.fields[fieldIndex], text: storage.texts[fieldIndex], storage: storage)
        }
        return FuzzyMatch(item: items[found.offset], offset: found.offset, ranges: ranges)
    }

    private static func ranges(of units: [Int], in field: Field, text: String, storage: Storage) -> [Range<String.Index>] {
        var runs: [Range<Int>] = []
        for unit in units {
            if let last = runs.last, last.upperBound == unit {
                runs[runs.count - 1] = last.lowerBound..<unit + 1
            } else {
                runs.append(unit..<unit + 1)
            }
        }
        let utf8 = text.utf8
        return runs.map { run in
            let lower = utf8.index(utf8.startIndex, offsetBy: storage.utf8Offset(field: field, unit: run.lowerBound))
            let upper = utf8.index(utf8.startIndex, offsetBy: storage.utf8Offset(field: field, unit: run.upperBound))
            return lower..<upper
        }
    }
}

extension FuzzyIndex: Sendable where Item: Sendable {
    /// Searches off the caller's actor, for an index too big to search
    /// between frames.
    ///
    /// Ranks exactly as the synchronous ``search(_:limit:)`` does.
    ///
    /// - Parameters:
    ///   - query: What the person typed.
    ///   - limit: The most results to return.
    /// - Returns: The matches, best first.
    /// - Throws: `CancellationError` when the task is cancelled. A
    ///   cancelled search never returns partial results.
    @concurrent public func search(_ query: String, limit: Int = .max) async throws(CancellationError) -> FuzzyResults<Item> {
        guard let results = run(query, limit: limit, stop: { Task.isCancelled }) else { throw CancellationError() }
        return results
    }
}

/// The matches of one search, best first.
public struct FuzzyResults<Item>: RandomAccessCollection {
    /// The query these results answer. Compare it with the current query
    /// before acting on a row, so a row from an older search is never used.
    public let query: String
    let matches: [FuzzyMatch<Item>]

    public var startIndex: Int { matches.startIndex }
    public var endIndex: Int { matches.endIndex }
    public subscript(position: Int) -> FuzzyMatch<Item> { matches[position] }
}

extension FuzzyResults: Sendable where Item: Sendable {}

/// One item a search matched.
public struct FuzzyMatch<Item> {
    /// The matched item.
    public let item: Item
    /// The item's position in the sequence the index was built from.
    public let offset: Int
    let ranges: [Int: [Range<String.Index>]]

    /// Where the query matched in a field, for highlighting.
    ///
    /// - Parameter field: The field's position in what the index's `fields`
    ///   closure returned.
    /// - Returns: Ranges of that field's string, covering whole graphemes,
    ///   sorted and merged; empty for a field the match was not placed in.
    public func ranges(in field: Int) -> [Range<String.Index>] {
        ranges[field] ?? []
    }
}

extension FuzzyMatch: Sendable where Item: Sendable {}

extension FuzzyMatch: Identifiable where Item: Identifiable {
    public var id: Item.ID { item.id }
}
