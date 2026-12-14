# 36 · Fuzzy matching

A list a person types into (projects, threads, commands, apps, models) is
filtered and ranked by what they typed. By hand, that is a greedy
letters-in-order check and the list's own order: "ldo" never finds
Lodestar, an accented name never matches its plain spelling, the letters a
row shows in bold are not the ones that matched, and every app writes its
own. `FuzzyIndex` is the matcher on its own: one defined meaning, no
settings, the app's order kept wherever the match does not decide.

## The ideal scenario

> Woodsmoke's project menu holds forty projects, open ones first. "ldo"
> puts Lodestar on top, its first three letters in bold. "wsm" finds
> Woodsmoke Settings Manager by its initials. "cafe" finds "Café Notes".
> With nothing typed, the menu is the app's order, untouched.

```swift
let results = FuzzyIndex(store.projectsForStarting) { [$0.name, $0.folder] }.search(query)
ForEach(results) { match in Text(match.item.name, bold: match.ranges(in: 0)) }
```

## Origin

- **Woodsmoke**: a greedy subsequence filter in nine palettes, no ranking;
  the slash menu sorted prefixes first by hand.
- **Lodestar**: a subsequence scorer with a length penalty that helped app
  names and hurt long text, added to a usage boost in other units.

## API

```swift
public struct FuzzyIndex<Item> {                                     // Sendable where Item: Sendable
    public init(_ items: some Sequence<Item>, fields: (Item) -> [String])
    public var count: Int { get }
    public func search(_ query: String, limit: Int = .max) -> FuzzyResults<Item>
    @concurrent public func search(_ query: String, limit: Int = .max) async throws(CancellationError)
        -> FuzzyResults<Item>                                           // where Item: Sendable
}

public struct FuzzyResults<Item>: RandomAccessCollection {           // of FuzzyMatch<Item>
    public let query: String
}

public struct FuzzyMatch<Item> {                                     // Identifiable where Item: Identifiable
    public let item: Item
    public let offset: Int                                              // position in the index's input
    public func ranges(in field: Int) -> [Range<String.Index>]
}
```

The synchronous `search` runs on the caller's thread and is what a list
rebuilt on every render calls. The async `search` runs off the caller's actor, for an index too
big to search between frames; its results carry the query they answer, so
a list never acts on a row from an older one.

## Semantics

**Text.** Each field is read grapheme by grapheme. Whitespace folds to one
space. Otherwise nonspacing marks after the first scalar are dropped, and
each scalar is folded by a table in the source (`FoldTable`, written by
`scripts/fold-table.swift`): a letter whose canonical decomposition is a
base and marks becomes its base, and a cased letter becomes the lowercase
of its uppercase (so ς and σ, ſ and s, K and the Kelvin sign meet). The
table is the same on every platform; no locale is consulted. What is not
folded: compatibility forms (ﬁ, Ａ), letters with no decomposition (ø, ł,
æ, đ), ß (its uppercase is two letters), Hangul syllables. A grapheme that
folds to several scalars (an emoji sequence, a flag) is one unit, equal
only to the same sequence. A field is searched up to its first 1024
graphemes; ranges never point past them.

**Word starts** are read from the original graphemes, by the general
category of each one's first scalar (letters L*, digits N*, capitals Lu and
Lt, lowercase Ll). A grapheme that is not whitespace is a word start if it
is the field's first or follows whitespace; a letter or digit is one after
anything that is not a letter or digit (so the t of "don't"), at a
lowercase-to-capital change (the P of "jsonParser"), at the last capital
before a lowercase letter (the P of "XMLParser"), and where letters and
digits meet. A script without case and without spaces is one word.

**Query.** Folded the same way and split on whitespace into terms. A query
with no terms is empty. Every term must match, in any field, in any order.
A query grapheme that folds to several scalars and appears in no field of
the index matches nothing.

**Levels**, best first. A term reaches a level in a field when an
alignment of its letters in the field's letters satisfies it:

1. *Exact*: the query's terms are the field's words (whole query, whole
   field, whitespace collapsed).
2. *Prefix*: the term is one contiguous run starting at a word start.
3. *Word starts*: the term is several runs, each starting at a word start
   ("wsm" in "Woodsmoke Settings Manager").
4. *Word starts, one swap*: a term of three or more letters, with two
   neighbouring letters swapped, reaches level 2 or 3 ("ldo" for
   "Lodestar"). Never combined with scattered.
5. *Scattered*: the term's letters appear in order.

A term's place in a candidate is its best level, and at that level its
earliest field. A candidate's place is its weakest term's place; exact
applies to the whole query at once, in the earliest field that is exact.

**Order** is the candidate's level, then its field, then its offset: the
app's input order decides everything the match does not. An empty query
returns every item in input order with no ranges. The results for
`limit: k` are always the first `k` of the results for any larger limit.

**Ranges** are the alignment that placed each term: the fewest runs, then
the one ending earliest, each run as close to the next as it can be. An
exact candidate's ranges are the words of its exact field. A field no term
was placed in has no ranges, nor does a field past the last. Ranges are
`String.Index` ranges of the field string as it was given, cover whole
graphemes, and are merged where they touch or overlap.

**Cost.** A candidate whose letters lack any of the query's is rejected on
a 64-bit mask. For a term of `t` letters in a field of `n`, a level costs
O(n·t) with one dynamic-programming pass; a swap tries at most `t - 1`
variants, each first checked in O(n), so a term's worst case is O(n·t²),
with `n` at most 1024. A term longer than a field is not tried in it. A
field is not tried for a level its term or the results so far already
beat, and a candidate that cannot reach the first `limit` results is
dropped as soon as one of its terms shows it. Ranges are computed only for
the results returned. The async `search` checks for cancellation as it starts
and, between candidates, once 65,536 units of work have passed since the
last check.

## Failure modes

| What happens if…                                   | Behaviour                                                                 |
| -------------------------------------------------- | ------------------------------------------------------------------------- |
| the query is empty or only whitespace              | Every item, in input order, with no ranges                                |
| the limit is zero or negative                      | No results                                                                |
| the limit is smaller than the number of matches    | The first `limit` of the full order                                       |
| a term has two neighbouring letters swapped        | Found at level 4, below every word-start match, above every scattered one |
| two items match at the same level and field        | Input order                                                               |
| a field has accents the query does not             | Matched; ranges cover the accented graphemes of the original              |
| a field is decomposed (e + combining acute)        | Folds as its precomposed form does                                        |
| a field and the query differ only in case          | Matched, final sigma and long s included, whatever the locale             |
| a field is longer than 1024 graphemes              | Searched up to its 1024th grapheme                                        |
| a term is longer than every field                  | That term matches nothing                                                 |
| a query grapheme appears in no field of the index  | That term matches nothing                                                 |
| an item has no fields                              | Never matched by a query; listed for an empty one                         |
| ranges are asked of a field with no placed term    | No ranges                                                                 |
| the search is cancelled                            | The async `search` throws `CancellationError`; no partial results         |

## Testing

Invariants, never app names: exact beats prefix beats word starts beats a
swap beats scattered; an earlier field beats a later one at one level;
input order decides the rest; folding; word starts; ranges in the original
string; `limit` prefixes; cancellation.
