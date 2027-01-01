import Foundation
import Testing
@testable import SheafCore

@Test func passageRangesPreserveOriginalUnicodeAndPhraseSemantics() throws {
    let text = "🐈 cafe\u{301} — Leica M\nLeica M café"
    let terms = PassageSearch.terms("type:pdf #camera \"leica m\" cafe")
    #expect(terms == ["cafe", "leica m"])
    let first = try #require(try PassageSearch.range(in: text, terms: terms))
    #expect((text as NSString).substring(with: first) == "cafe\u{301}")
    let second = try #require(try PassageSearch.range(in: text, terms: terms, after: first))
    #expect((text as NSString).substring(with: second) == "Leica M")
    let third = try #require(try PassageSearch.range(in: text, terms: terms, after: second))
    #expect((text as NSString).substring(with: third) == "Leica M")
    #expect(try PassageSearch.range(in: text, terms: terms, after: third, direction: .backward) == second)
    #expect(try PassageSearch.range(in: text, terms: ["m leica"]) == nil)
    #expect(try PassageSearch.range(in: text, terms: ["m\nleica"]) != nil)
    #expect(PassageSearch.terms("#leica type:pdf").isEmpty)
}

@Test func parsedPhrasesKeepOriginalWhitespaceAndOffsets() throws {
    let query = "type:pdf \"machine learning\""
    let terms = PassageSearch.terms(query)
    let wrapped = "Machine \r\n\tlearn-\ning"
    let text = "🐈 \(wrapped), machine learning. Machine assisted learning."
    let first = try #require(try PassageSearch.range(in: text, terms: terms, matchingPhraseWhitespace: true))
    #expect((text as NSString).substring(with: first) == wrapped)
    let second = try #require(try PassageSearch.range(in: text, terms: terms, after: first, matchingPhraseWhitespace: true))
    #expect((text as NSString).substring(with: second) == "machine learning")
    #expect(try PassageSearch.range(in: text, terms: terms, after: second, direction: .backward,
                                    matchingPhraseWhitespace: true) == first)
    #expect(try PassageSearch.count(in: text, terms: terms, through: first, matchingPhraseWhitespace: true) == 1)
    #expect(try PassageSearch.count(in: text, terms: terms, matchingPhraseWhitespace: true) == 2)
    #expect(try PassageSearch.count(in: text, terms: terms) == 1)
    #expect(SearchHighlight.ranges(in: text, query: query).map { String(text[$0]) } == [wrapped, "machine learning"])
}

@Test func phraseWhitespaceComposesWithLigaturesAndAccents() {
    let phrase = "\u{FEFB}\u{A0}\t cafe\u{301}"
    let text = "🐈 \(phrase)!"
    let ranges = SearchHighlight.ranges(in: text, query: "\"لا cafe\"")
    #expect(ranges.map { String(text[$0]) } == [phrase])
    let trailing = SearchHighlight.ranges(in: "cat  \n dog", query: "\"cat \"")
    #expect(trailing.map { String("cat  \n dog"[$0]) } == ["cat  \n "])
}

@Test func ignoredMarksDoNotDividePhraseWhitespace() throws {
    let query = "\"cat dog\""
    for mark in ["\u{064E}", "\u{05B0}", "\u{301}"] {
        for separator in [" ", "\n"] {
            let text = "cat \(mark)\(separator)dog"
            #expect(SearchEngine.normalize(text) == "cat dog")
            let ranges = SearchHighlight.ranges(in: text, query: query)
            #expect(ranges.map { String(text[$0]) } == [text])
            #expect(try PassageSearch.count(in: text, terms: PassageSearch.terms(query), matchingPhraseWhitespace: true) == 1)
        }
    }
}

@Test func backwardPassagesDoNotRescanAbsentTerms() throws {
    let text = String(repeating: "Leica M ", count: 5_000)
    var counts: [String: Int] = [:]
    let result = try PassageSearch.range(in: text, terms: ["leica m", "m", "absent metadata term"],
        after: NSRange(location: text.utf16.count - 8, length: 7), direction: .backward) {
            counts[$0, default: 0] += 1
        }
    #expect(result == NSRange(location: text.utf16.count - 16, length: 7))
    #expect(counts["absent metadata term"] == 1)
    #expect((counts["leica m"] ?? 0) <= 5_000)
    #expect((counts["m"] ?? 0) <= 5_000)
}

@Test func passageRangesCoalesceSameStartAndSkipOverlap() throws {
    let text = "Leica M Leica M"
    let terms = PassageSearch.terms("leica \"leica m\" leica m")
    let first = try #require(try PassageSearch.range(in: text, terms: terms))
    #expect(first == NSRange(location: 0, length: 7))
    let second = try #require(try PassageSearch.range(in: text, terms: terms, after: first))
    #expect(second == NSRange(location: 8, length: 7))
    #expect(try PassageSearch.range(in: text, terms: terms, after: second) == nil)
    #expect(try PassageSearch.range(in: text, terms: terms, after: second, direction: .backward) == first)
    #expect(try PassageSearch.range(in: text, terms: terms, after: first, direction: .backward) == nil)
}

@Test func passageRangesFoldWidthLikeSearchTerms() throws {
    // Query terms are width-folded like indexed text, so a passage must fold width
    // too, or Find reports no match for full-width text that is on the page.
    let text = "報告 ２０２４年度 ＬＥＩＣＡ"
    let digits = try #require(try PassageSearch.range(in: text, terms: PassageSearch.terms("２０２４")))
    #expect((text as NSString).substring(with: digits) == "２０２４")
    let plain = try #require(try PassageSearch.range(in: text, terms: PassageSearch.terms("leica")))
    #expect((text as NSString).substring(with: plain) == "ＬＥＩＣＡ")
    let manual = "A Leica M manual"
    let wide = try #require(try PassageSearch.range(in: manual, terms: PassageSearch.terms("ＬＥＩＣＡ")))
    #expect((manual as NSString).substring(with: wide) == "Leica")
}

@Test func passageRangesFoldCurlyQuotesLikeSearchTerms() throws {
    // Typeset PDFs use U+2019; the folding is one UTF-16 unit for one, so ranges stay on the original text.
    let typeset = "🐈 We don\u{2019}t stop. \u{201C}Machine learning\u{201D} wins."
    let straight = try #require(try PassageSearch.range(in: typeset, terms: PassageSearch.terms("don't")))
    #expect((typeset as NSString).substring(with: straight) == "don\u{2019}t")
    let phrase = try #require(try PassageSearch.range(in: typeset, terms: PassageSearch.terms("\u{201C}machine learning\u{201D}")))
    #expect((typeset as NSString).substring(with: phrase) == "Machine learning")
    let typed = "We don't stop."
    let curly = try #require(try PassageSearch.range(in: typed, terms: PassageSearch.terms("don\u{2019}t")))
    #expect((typed as NSString).substring(with: curly) == "don't")
    // A straight-quoted phrase keeps the page's own curly quotes inside it, so Find selects the whole phrase.
    let quoted = "Critics describe the so-called \u{201C}dark pattern\u{201D} problem in detail."
    let nestedTerms = PassageSearch.terms("\"the so-called \u{201C}dark pattern\u{201D} problem\"")
    let nested = try #require(try PassageSearch.range(in: quoted, terms: nestedTerms))
    #expect((quoted as NSString).substring(with: nested) == "the so-called \u{201C}dark pattern\u{201D} problem")
}

@Test func findMatchesAWordHyphenatedAtALineEnd() throws {
    // The library search joins a word the page hyphenates at a line end and opens its page; Find
    // selects that occurrence in the page as written, hyphen and line break included.
    let text = "Recent advances in machine learn-\ning have improved retrieval."
    let terms = PassageSearch.terms("learning")
    let range = try #require(try PassageSearch.range(in: text, terms: terms))
    #expect((text as NSString).substring(with: range) == "learn-\ning")
    #expect(try PassageSearch.range(in: text, terms: terms, after: range) == nil)

    // An earlier hyphenated occurrence is not skipped for a later plain one, in either direction.
    let both = "machine learn-\ning, then learning again"
    let first = try #require(try PassageSearch.range(in: both, terms: terms))
    #expect(first == NSRange(location: 8, length: 10))
    let second = try #require(try PassageSearch.range(in: both, terms: terms, after: first))
    #expect(second == NSRange(location: 25, length: 8))
    #expect(try PassageSearch.range(in: both, terms: terms, after: second) == nil)
    #expect(try PassageSearch.range(in: both, terms: terms, direction: .backward) == second)
    #expect(try PassageSearch.range(in: both, terms: terms, after: second, direction: .backward) == first)
    #expect(try PassageSearch.range(in: both, terms: terms, after: first, direction: .backward) == nil)

    // A phrase is still not matched across a plain line break.
    #expect(try PassageSearch.range(in: "Leica M\nLeica M", terms: ["m leica"]) == nil)
}

@Test func findSelectsEveryLineEndFormTheLibrarySearchJoins() throws {
    // The forms `hyphenatedLineEndMatches` requires the library search to find: a hyphen (typed or
    // U+2010) before a line break, and a soft hyphen with or without one. Each range is in the page
    // as written, here after a character that takes two UTF-16 units.
    let word = PassageSearch.terms("learning")
    let phrase = PassageSearch.terms("\"machine learning works\"")
    #expect(phrase == ["machine learning works"])
    for broken in ["learn-\ning", "learn\u{AD}\ning", "learn\u{AD}ing", "learn-\r\n  ing", "learn\u{2010}\ning", "Learn-\ning"] {
        let text = "🐈 Machine \(broken) works well"
        let range = try #require(try PassageSearch.range(in: text, terms: word), "\(text.debugDescription)")
        #expect((text as NSString).substring(with: range) == broken, "\(text.debugDescription)")
        #expect(range.location == 11, "\(text.debugDescription)")
        let wider = try #require(try PassageSearch.range(in: text, terms: phrase), "\(text.debugDescription)")
        #expect((text as NSString).substring(with: wider) == "Machine \(broken) works", "\(text.debugDescription)")
    }
    // An accent written as a combining mark before the hyphen stays inside the range.
    let accented = "the cafe\u{301}-\nteria menu"
    let cafeteria = try #require(try PassageSearch.range(in: accented, terms: PassageSearch.terms("cafeteria")))
    #expect((accented as NSString).substring(with: cafeteria) == "cafe\u{301}-\nteria")

    // What the library search leaves apart, Find leaves apart: a capital after the break, digits,
    // a hyphen with a space and no line break, and a page that ends at the hyphen.
    #expect(try PassageSearch.range(in: "North-\nEast", terms: PassageSearch.terms("northeast")) == nil)
    #expect(try PassageSearch.range(in: "1990-\n2000", terms: PassageSearch.terms("19902000")) == nil)
    #expect(try PassageSearch.range(in: "machine learn- ing", terms: word) == nil)
    #expect(try PassageSearch.range(in: "machine learn-\n", terms: word) == nil)

    // The page as written is still searched: a compound broken at a line end is found by its
    // joined form in the joined copy and by its hyphenated half in the page itself.
    let compound = "a well-\nknown result"
    let joined = try #require(try PassageSearch.range(in: compound, terms: PassageSearch.terms("wellknown")))
    #expect((compound as NSString).substring(with: joined) == "well-\nknown")
    #expect(try PassageSearch.range(in: compound, terms: ["well-"]) == NSRange(location: 2, length: 5))
    #expect(try PassageSearch.range(in: compound, terms: ["known"]) == NSRange(location: 8, length: 5))

    // Several terms keep one order through the page, and the longest match wins at one place.
    let mixed = "deep learn-\ning beats shallow learning"
    let terms = ["learning", "shallow"]
    let first = try #require(try PassageSearch.range(in: mixed, terms: terms))
    #expect(first == NSRange(location: 5, length: 10))
    let second = try #require(try PassageSearch.range(in: mixed, terms: terms, after: first))
    #expect(second == NSRange(location: 22, length: 7))
    let third = try #require(try PassageSearch.range(in: mixed, terms: terms, after: second))
    #expect(third == NSRange(location: 30, length: 8))
    #expect(try PassageSearch.range(in: mixed, terms: terms, after: third) == nil)
    #expect(try PassageSearch.range(in: mixed, terms: terms, after: third, direction: .backward) == second)
    #expect(try PassageSearch.range(in: mixed, terms: terms, after: second, direction: .backward) == first)
    #expect(try PassageSearch.range(in: mixed, terms: ["learn", "learning"]) == NSRange(location: 5, length: 10))
    #expect(try PassageSearch.range(in: mixed, terms: ["learn", "learning"], after: first) == NSRange(location: 30, length: 8))

    // Going backward, a term that is nowhere on the page is searched once in each copy, not once per match.
    let long = String(repeating: "machine learn-\ning ", count: 500)
    var counts: [String: Int] = [:]
    let last = try PassageSearch.range(in: long, terms: ["learning", "absent term"], direction: .backward) {
        counts[$0, default: 0] += 1
    }
    #expect(last == NSRange(location: long.utf16.count - 11, length: 10))
    #expect(counts["absent term"] == 2)
    #expect((counts["learning"] ?? 0) <= 502)
}

@Test func joinedCopyOffsetsPointBackIntoThePage() throws {
    for text in ["machine learn-\ning works well", "learn\u{AD}\ning", "learn\u{AD}ing", "learn-\r\n  ing",
                 "learn\u{2010}\ning", "🐈 cafe\u{301}-\nteria 🐈 well-\nknown", "a\u{AD}-\nb", "end\u{AD}"] {
        let copy = try #require(SearchEngine.joiningLineEndHyphensWithOffsets(text), "\(text.debugDescription)")
        #expect(copy.joined == SearchEngine.joiningLineEndHyphens(text), "\(text.debugDescription)")
        let page = Array(text.utf16)
        let units = Array(copy.joined.utf16)
        // One offset for each UTF-16 unit of the copy, rising, each at the same unit in the page.
        #expect(copy.offsets.count == units.count, "\(text.debugDescription)")
        #expect(units.count < page.count, "\(text.debugDescription)")
        #expect(zip(copy.offsets, copy.offsets.dropFirst()).allSatisfy { $0 < $1 }, "\(text.debugDescription)")
        #expect(copy.offsets.enumerated().allSatisfy {
            units.indices.contains($0.offset) && page.indices.contains($0.element) && page[$0.element] == units[$0.offset]
        }, "\(text.debugDescription)")
    }
    let offsets = SearchEngine.joiningLineEndHyphensWithOffsets("🐈 learn-\ning")?.offsets
    #expect(offsets == [0, 1, 2, 3, 4, 5, 6, 7, 10, 11, 12])
    // Nothing joined: no copy, so Find searches the page once.
    for text in ["", "no hyphen here", "well-known", "North-\nEast", "learn- ing", "learn-\n", "1990-\n2000", "apples -\noranges"] {
        #expect(SearchEngine.joiningLineEndHyphensWithOffsets(text)?.joined == nil, "\(text.debugDescription)")
        #expect(SearchEngine.joiningLineEndHyphens(text) == text, "\(text.debugDescription)")
    }
}

@Test func findSaysHowManyPagesWereSearched() {
    #expect(PassageSearch.noMatchMessage(pagesSearched: 12, coverage: .complete) == "No matches in this PDF.")
    #expect(PassageSearch.noMatchMessage(pagesSearched: 2, coverage: .reading) == "No matches in the 2 pages read so far.")
    #expect(PassageSearch.noMatchMessage(pagesSearched: 2, coverage: .incomplete) == "No matches in the searchable text.")
    #expect(PassageSearch.Coverage.complete.matchLabel(index: 1, total: 2) == "Match 1 of 2")
    #expect(PassageSearch.Coverage.reading.matchLabel(index: 1, total: 2) == "Match 1 of 2 so far")
    #expect(PassageSearch.Coverage.incomplete.matchLabel(index: 1, total: 2) == "Match 1 of 2 in searchable text")
    #expect(PassageSearch.noMatchMessage(pagesSearched: 12, readingFinished: true) == "No matches in this PDF.")
    #expect(PassageSearch.noMatchMessage(pagesSearched: 2, readingFinished: false) == "No matches in the 2 pages read so far.")
    #expect(PassageSearch.noMatchMessage(pagesSearched: 1, readingFinished: false) == "No matches in the 1 page read so far.")
}

@Test func matchesOnAPageAreCountedAsFindStepsThroughThem() throws {
    let text = "Learning by doing. Machine learn-\ning, and LEARNING again; nothing more."
    let terms = PassageSearch.terms("learning")
    #expect(try PassageSearch.count(in: text, terms: terms) == 3)
    #expect(try PassageSearch.count(in: "none here", terms: terms) == 0)
    #expect(try PassageSearch.count(in: text, terms: []) == 0)
    // Each match's place is how many steps of Next reach it.
    var cursor: NSRange?
    var place = 0
    while let match = try PassageSearch.range(in: text, terms: terms, after: cursor) {
        place += 1
        #expect(try PassageSearch.count(in: text, terms: terms, through: match) == place)
        cursor = match
    }
    #expect(place == 3)
    // Two terms: overlapping occurrences are one step, as in `range`.
    let both = PassageSearch.terms("machine learning")
    #expect(try PassageSearch.count(in: "machine learning machine", terms: both) == 3)
}

@Test func countingDensePagesReusesPreparedTextAndExhaustedTerms() throws {
    let text = String(repeating: "🐈 learn-\ning ", count: 1_000)
    let terms = ["absent term", "learn", "learning"]
    let unit = "🐈 learn-\ning ".utf16.count
    for place in [1, 503, 1_000, nil] as [Int?] {
        var preparations = 0, absentSearches = 0
        let cursor = place.map { NSRange(location: ($0 - 1) * unit + 3, length: 10) }
        let hits = try PassageSearch.count(in: text, terms: terms, through: cursor,
            didPrepare: { preparations += 1 },
            didSearch: { if $0 == "absent term" { absentSearches += 1 } })
        #expect(hits == (place ?? 1_000))
        #expect(preparations == 1)
        #expect(absentSearches == 2)
    }
    let mixed = "🐈 cafe\u{301} learn-\ning learning LEARN café"
    let words = terms + ["cafe"]
    var previous: NSRange?, visits = 0
    while let next = try PassageSearch.range(in: mixed, terms: words, after: previous) {
        visits += 1
        #expect(try PassageSearch.count(in: mixed, terms: words, through: next) == visits)
        #expect(try PassageSearch.range(in: mixed, terms: words, after: next, direction: .backward) == previous)
        previous = next
    }
    #expect(visits == 5)
    #expect(try PassageSearch.count(in: mixed, terms: words) == visits)
}

@Test func cancellingACountStopsDuringTraversal() async throws {
    let work = Task {
        try PassageSearch.count(in: String(repeating: "match ", count: 1_000), terms: ["match"],
            didPrepare: {}, didSearch: { _ in withUnsafeCurrentTask { $0?.cancel() } })
    }
    do {
        _ = try await work.value
        Issue.record("A cancelled count completed")
    } catch is CancellationError {}
}

@Test func matchedWordsInAPassageAreFoundForMarking() {
    let text = "Machine learning improves retrieval. Machine learn-\ning again."
    let marked = SearchHighlight.ranges(in: text, query: "machine learning").map { String(text[$0]) }
    #expect(marked == ["Machine learning", "Machine", "learn-\ning"] || marked == ["Machine", "learning", "Machine", "learn-\ning"])
    // In order and without overlap.
    let ranges = SearchHighlight.ranges(in: text, query: "machine learning")
    #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound })
    #expect(SearchHighlight.ranges(in: text, query: "zucchini").isEmpty)
    #expect(SearchHighlight.ranges(in: text, query: "").isEmpty)
    #expect(SearchHighlight.ranges(in: "", query: "machine").isEmpty)
    #expect(SearchHighlight.ranges(in: text, query: "machine", limit: 1).count == 1)
    // A filter is not a word of the passage.
    #expect(SearchHighlight.ranges(in: "tagged reading list", query: "#reading").isEmpty)
    #expect(SearchHighlight.ranges(in: "Émile's CAFÉ", query: "emile cafe").map { String("Émile's CAFÉ"[$0]) } == ["Émile", "CAFÉ"])
}
