import StoicFuzzy
import StoicTesting
import Testing

private func offsets(_ items: [String], _ query: String, limit: Int = .max) -> [Int] {
    FuzzyIndex(items) { [$0] }.search(query, limit: limit).map(\.offset)
}

private func synchronous(_ index: FuzzyIndex<String>, _ query: String, limit: Int) -> [Int] {
    index.search(query, limit: limit).map(\.offset)
}

private func highlighted(_ item: String, _ query: String) -> [String] {
    guard let match = FuzzyIndex([item], fields: { [$0] }).search(query).first else { return [] }
    return match.ranges(in: 0).map { String(item[$0]) }
}

@Suite struct FuzzyLevelTests {
    @Test(.failureMode("design/36", "a term has two neighbouring letters swapped"))
    func levelsRankExactThenPrefixThenWordStartsThenSwapThenScattered() {
        let items = ["xaxbxc", "bacon", "ab cat", "abcd", "abc"]
        #expect(offsets(items, "abc") == [4, 3, 2, 1, 0])
    }

    @Test func aSwapFindsWhatLettersInOrderCannot() {
        #expect(offsets(["folder colorizer", "lodge"], "ldo") == [1, 0])
        #expect(highlighted("lodge", "ldo") == ["lod"])
    }

    @Test func aSwapNeedsThreeLetters() {
        #expect(offsets(["ba"], "ab").isEmpty)
    }

    @Test func initialsAreWordStarts() {
        #expect(offsets(["wasm", "woodsmoke settings manager"], "wsm") == [1, 0])
        #expect(highlighted("woodsmoke settings manager", "wsm") == ["w", "s", "m"])
    }

    @Test func theWholeQueryEqualToAFieldIsExact() {
        #expect(offsets(["Visual Studio Code", "Visual  Studio"], "visual studio") == [1, 0])
        #expect(highlighted("Visual  Studio", "visual studio") == ["Visual", "Studio"])
    }

    @Test func anEarlierFieldBeatsALaterOneAtTheSameLevel() {
        let items = [["x", "abc"], ["abc", "x"]]
        #expect(FuzzyIndex(items) { $0 }.search("ab").map(\.offset) == [1, 0])
    }

    @Test func aBetterLevelInALaterFieldBeatsAWorseOneInAnEarlierField() {
        let items = [["axbxc", "zz"], ["zz", "abc"]]
        #expect(FuzzyIndex(items) { $0 }.search("abc").map(\.offset) == [1, 0])
    }

    @Test(.failureMode("design/36", "two items match at the same level and field"))
    func inputOrderDecidesTheRest() {
        #expect(offsets(["abx", "aby", "abz"], "ab") == [0, 1, 2])
        #expect(offsets(["xaby", "xabz"], "ab") == [0, 1])
    }

    @Test func everyTermMustMatchInAnyOrderAndAnyField() {
        let items = [["Fix sidebar", "woodsmoke"], ["Fix scroll", "lodge"], ["Sidebar", "woodsmoke"]]
        let index = FuzzyIndex(items) { $0 }
        #expect(index.search("wood fix").map(\.offset) == [0])
        #expect(index.search("side wood").map(\.offset) == [0, 2])
    }
}

@Suite struct FuzzyWordStartTests {
    @Test func caseChangesStartWords() {
        #expect(offsets(["xjxp", "jsonParser"], "jp") == [1, 0])
        #expect(offsets(["aparser", "XMLParser"], "parser") == [1, 0])
    }

    @Test func lettersAndDigitsMeetingStartWords() {
        #expect(offsets(["abeta", "v2beta"], "beta") == [1, 0])
        #expect(offsets(["ab2", "beta2"], "b2") == [1, 0])
    }

    @Test func punctuationStartsTheWordAfterIt() {
        #expect(offsets(["xproject", "(project)"], "proj") == [1, 0])
        #expect(offsets(["xdev", "~/Developer"], "dev") == [1, 0])
    }

    @Test func theAsciiAndUnicodePathsAgree() {
        let ascii = "jsonParser XMLHttp v2beta"
        let unicode = ascii + " é"
        for query in ["jp", "xh", "beta", "json", "par", "v2b", "ttp"] {
            #expect(highlighted(ascii, query) == highlighted(unicode, query), "\(query)")
        }
    }
}

@Suite struct FuzzyFoldingTests {
    @Test(.failureMode("design/36", "a field has accents the query does not"))
    func accentsFold() {
        #expect(highlighted("Café Notes", "cafe") == ["Café"])
        #expect(offsets(["cafe"], "café") == [0])
        #expect(offsets(["Ångström"], "angstrom") == [0])
    }

    @Test(.failureMode("design/36", "a field is decomposed (e + combining acute)"))
    func decomposedTextFoldsAsPrecomposed() {
        let decomposed = "Cafe\u{301}"
        #expect(highlighted(decomposed, "cafe") == [decomposed])
        #expect(offsets([decomposed], "caf\u{E9}") == [0])
    }

    @Test(.failureMode("design/36", "a field and the query differ only in case"))
    func caseFolds() {
        #expect(offsets(["ΟΔΟΣ"], "οδος") == [0])
        #expect(offsets(["οδος"], "ΟΔΟΣ") == [0])
        #expect(offsets(["ſtar"], "star") == [0])
        #expect(offsets(["\u{212A}elvin"], "kelvin") == [0])
        #expect(offsets(["İstanbul"], "istanbul") == [0])
    }

    @Test func lettersWithoutADecompositionStayThemselves() {
        #expect(offsets(["øl"], "ol").isEmpty)
        #expect(offsets(["Øl"], "øl") == [0])
        #expect(offsets(["straße"], "strasse").isEmpty)
        #expect(offsets(["straße"], "STRAẞE") == [0])
    }

    @Test(.failureMode("design/36", "a query grapheme appears in no field of the index"))
    func aGraphemeOfSeveralScalarsMatchesOnlyItself() {
        #expect(offsets(["ok 👍🏽"], "👍🏽") == [0])
        #expect(offsets(["ok 👍🏽"], "ok 👩‍💻").isEmpty)
    }

    @Test(.failureMode("design/36", "a field is longer than 1024 graphemes"))
    func onlyTheFirst1024GraphemesAreSearched() {
        #expect(offsets([String(repeating: "a", count: 1022) + "zq"], "zq") == [0])
        #expect(offsets([String(repeating: "a", count: 1023) + "zq"], "zq").isEmpty)
        #expect(offsets([String(repeating: "é", count: 1023) + "zq"], "zq").isEmpty)
    }
}

@Suite struct FuzzyEdgeTests {
    @Test(.failureMode("design/36", "the query is empty or only whitespace"))
    func anEmptyQueryListsEverythingInOrder() {
        let index = FuzzyIndex(["b", "a", "c"]) { [$0] }
        for query in ["", "  ", "\t\n"] {
            let results = index.search(query)
            #expect(results.map(\.offset) == [0, 1, 2])
            #expect(results.allSatisfy { $0.ranges(in: 0).isEmpty })
            #expect(results.query == query)
        }
        #expect(index.search("", limit: 2).map(\.offset) == [0, 1])
    }

    @Test(.failureMode("design/36", "the limit is zero or negative"))
    func aLimitBelowOneFindsNothing() {
        #expect(offsets(["a"], "a", limit: 0).isEmpty)
        #expect(offsets(["a"], "", limit: -1).isEmpty)
    }

    @Test(.failureMode("design/36", "the limit is smaller than the number of matches"))
    func aLimitIsAlwaysAPrefixOfTheFullOrder() {
        var seed: UInt64 = 0x5EED
        func next() -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33)
        }
        let letters = Array("abcd e")
        let items = (0..<300).map { _ in String((0..<(3 + next() % 8)).map { _ in letters[next() % letters.count] }) }
        let index = FuzzyIndex(items) { [$0] }
        for query in ["ab", "abc", "bca", "a d", "dcb", "e", "ad ca"] {
            let full = index.search(query).map(\.offset)
            for limit in [1, 2, 3, 5, 8, 13, 50, full.count] {
                #expect(index.search(query, limit: limit).map(\.offset) == Array(full.prefix(limit)), "\(query) \(limit)")
            }
        }
    }

    @Test(.failureMode("design/36", "a term is longer than every field"))
    func aTermLongerThanEveryFieldMatchesNothing() {
        #expect(offsets(["abc", "ab"], "abcd").isEmpty)
    }

    @Test(.failureMode("design/36", "an item has no fields"))
    func anItemWithNoFieldsIsListedOnlyForAnEmptyQuery() {
        let index = FuzzyIndex(["a", "b"]) { $0 == "a" ? [] : [$0] }
        #expect(index.search("a").map(\.offset).isEmpty)
        #expect(index.search("b").map(\.offset) == [1])
        #expect(index.search("").map(\.offset) == [0, 1])
    }

    @Test(.failureMode("design/36", "ranges are asked of a field with no placed term"))
    func ranges() {
        let match = FuzzyIndex([["abc", "abx"]]) { $0 }.search("ab").first
        #expect(match?.ranges(in: 0).count == 1)
        #expect(match?.ranges(in: 1).isEmpty == true)
        #expect(match?.ranges(in: 7).isEmpty == true)
        #expect(highlighted("alpha beta", "al be") == ["al", "be"])
        #expect(highlighted("alpha", "a l") == ["al"])
    }

    @Test func termsPlacedInOneFieldMergeAndInSeveralStayApart() {
        let item = ["fix sidebar", "woodsmoke"]
        let match = FuzzyIndex([item]) { $0 }.search("wood side sid fix").first
        #expect(match?.ranges(in: 0).map { String(item[0][$0]) } == ["fix", "side"])
        #expect(match?.ranges(in: 1).map { String(item[1][$0]) } == ["wood"])
    }

    @Test func aMatchsRangesDoNotDependOnTheMatchesBeforeIt() {
        let items = ["alphabetical beta", "ab", "a long line, then b", "Ábaco", "ab ab"]
        let together = FuzzyIndex(items) { [$0] }.search("ab")
        #expect(together.count == items.count)
        for match in together {
            #expect(match.ranges(in: 0).map { String(match.item[$0]) } == highlighted(match.item, "ab"))
        }
    }

    @Test func matchesAreIdentifiedByTheirItems() {
        struct Named: Identifiable {
            let id: Int
            let name: String
        }
        let results = FuzzyIndex([Named(id: 7, name: "seven")]) { [$0.name] }.search("sev")
        #expect(results.map(\.id) == [7])
    }

    @Test(.failureMode("design/36", "the search is cancelled"))
    func aCancelledSearchThrows() async {
        let index = FuzzyIndex((0..<1000).map { "item \($0)" }) { [$0] }
        let (gate, open) = AsyncStream<Void>.makeStream()
        let task = Task { () async throws -> [Int] in
            for await _ in gate { break }
            return try await index.search("item").map(\.offset)
        }
        task.cancel()
        open.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func theConcurrentSearchMatchesTheSynchronousOne() async throws {
        let index = FuzzyIndex((0..<500).map { "item \($0) of the list" }) { [$0] }
        let results = try await index.search("it 4", limit: 20)
        #expect(results.map(\.offset) == synchronous(index, "it 4", limit: 20))
        #expect(results.query == "it 4")
    }
}
