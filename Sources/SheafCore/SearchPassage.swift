import Foundation

/// Evidence from the result that opened a reader. Filters never become body terms.
public struct ReaderSearchEvidence: Equatable, Sendable {
    public let query: String
    public let pageNumber: Int?
    public let reason: String
    public let excerpt: String

    public init(query: String, hit: SearchHit) {
        self.query = query; pageNumber = hit.pageNumber; reason = hit.reason; excerpt = hit.excerpt
    }

    /// A reader-local query starts from its current page without inventing a
    /// library search hit or changing the document selection.
    public init(query: String, startingPage: Int?) {
        self.query = query; pageNumber = startingPage
        reason = "Find in document"; excerpt = ""
    }

    public var terms: [String] { PassageSearch.terms(query) }
}

public struct PassageCursor: Equatable, Hashable, Sendable {
    public let page: Int
    public let range: NSRange
    public init(page: Int, range: NSRange) { self.page = page; self.range = range }
}

public enum PassageDirection: Sendable { case forward, backward }

public enum PassageSearch {
    public static func terms(_ query: String) -> [String] {
        Array(Set(SearchQuery(query).terms.filter { !$0.isEmpty })).sorted()
    }

    public enum Coverage: Equatable, Sendable {
        case complete, reading, incomplete

        public func matchLabel(index: Int, total: Int) -> String {
            let position = "Match \(index.formatted()) of \(total.formatted())"
            switch self {
            case .complete: return position
            case .reading: return position + " so far"
            case .incomplete: return position + " in searchable text"
            }
        }
    }

    public static func noMatchMessage(pagesSearched: Int, coverage: Coverage) -> String {
        if coverage == .incomplete { return "No matches in the searchable text." }
        return noMatchMessage(pagesSearched: pagesSearched, readingFinished: coverage == .complete)
    }

    /// What Find says when nothing matched. While a PDF is still being read, or its
    /// reading is paused or deferred, the saved text holds only its first pages.
    public static func noMatchMessage(pagesSearched: Int, readingFinished: Bool) -> String {
        if readingFinished { return "No matches in this PDF." }
        return "No matches in the \(pagesSearched) \(pagesSearched == 1 ? "page" : "pages") read so far."
    }

    /// How many matches Find steps through on one page: the occurrences `range` returns one
    /// after another. With `through`, only those that begin at or before the start of that
    /// match are counted, which is that match's place on its page, counted from 1.
    public static func count(in text: String, terms: [String], through: NSRange? = nil,
                             matchingPhraseWhitespace: Bool = false) throws -> Int {
        try count(in: text, terms: terms, through: through, matchingPhraseWhitespace: matchingPhraseWhitespace,
                  didPrepare: {}, didSearch: { _ in })
    }

    static func count(in text: String, terms: [String], through: NSRange? = nil,
                      matchingPhraseWhitespace: Bool = false, didPrepare: () -> Void, didSearch: (String) -> Void) throws -> Int {
        var count = 0
        try walk(in: text, terms: terms, from: 0, matchingPhraseWhitespace: matchingPhraseWhitespace,
                 didPrepare: didPrepare, didSearch: didSearch) { match in
            if let through, match.location > through.location { return false }
            count += 1
            return through?.location != match.location
        }
        return count
    }

    /// Offsets always refer to the original UTF-16 text. One longest occurrence
    /// wins at each position; navigation skips occurrences overlapping the last.
    /// A word the page hyphenates at a line end is matched as the library search matches it,
    /// and its range covers the hyphen and the line break ("learn-\ning" for "learning").
    /// For parsed queries, match a space in a phrase to a run of whitespace. Raw terms stay literal.
    public static func range(in text: String, terms: [String], after: NSRange? = nil,
                             direction: PassageDirection = .forward, matchingPhraseWhitespace: Bool = false,
                             didSearch: (String) -> Void = { _ in }) throws -> NSRange? {
        // Backward navigation replays the same greedy sequence. A backwards
        // string search could select a contained term skipped going forward.
        let start = direction == .forward ? after.map { NSMaxRange($0) } ?? 0 : 0
        var found: NSRange?
        try walk(in: text, terms: terms, from: start, matchingPhraseWhitespace: matchingPhraseWhitespace,
                 didPrepare: {}, didSearch: didSearch) { candidate in
            if direction == .backward, let after, NSMaxRange(candidate) > after.location { return false }
            found = candidate
            return direction == .backward
        }
        return found
    }

    /// Map each UTF-16 unit back through any joined words or expanded ligatures. A collapsed
    /// space spans its entire original run, including when a quoted phrase ends with a space.
    private struct SearchCopy {
        let text: String
        let offsets: [Int]
        var spaceEnds: [Int: Int] = [:]
    }

    private static func searchCopy(_ text: String, collapseWhitespace: Bool) throws -> SearchCopy? {
        let joined = SearchEngine.joiningLineEndHyphensWithOffsets(text)
        let input = joined?.joined ?? text
        var afterSpace = false
        guard collapseWhitespace, input.unicodeScalars.contains(where: { scalar in
            if afterSpace && scalar.properties.generalCategory == .nonspacingMark { return true }
            let space = scalar.properties.isWhitespace
            let changes = space && (afterSpace || scalar != " ")
            afterSpace = space
            return changes
        }) else {
            return joined.map { SearchCopy(text: $0.joined, offsets: $0.offsets) }
        }
        var output = String.UnicodeScalarView()
        var offsets: [Int] = []
        var spaceEnds: [Int: Int] = [:]
        var unit = 0
        var previousWasSpace = false
        for scalar in input.unicodeScalars {
            if unit.isMultiple(of: 4096) { try Task.checkCancellation() }
            let isSpace = scalar.properties.isWhitespace
            // A mark removed by indexing does not divide a whitespace run. Fold it with
            // its space, as a mark in isolation can fold differently from one on a base.
            let ignoredMark = previousWasSpace && scalar.properties.generalCategory == .nonspacingMark
                && SearchEngine.normalize(" " + String(scalar)) == " "
            if previousWasSpace && (isSpace || ignoredMark) {
                spaceEnds[offsets.count - 1] = (joined?.offsets[unit] ?? unit) + 1
            } else {
                output.append(isSpace ? " " : scalar)
                for index in unit..<(unit + UTF16.width(scalar)) {
                    offsets.append(joined?.offsets[index] ?? index)
                }
            }
            previousWasSpace = isSpace || ignoredMark
            unit += UTF16.width(scalar)
        }
        return SearchCopy(text: String(output), offsets: offsets, spaceEnds: spaceEnds)
    }

    /// Prepare the original and joined representations once per traversal.
    /// Carry each term's next candidate forward without collecting all matches.
    private static func walk(in text: String, terms: [String], from first: Int,
                             matchingPhraseWhitespace: Bool, didPrepare: () -> Void,
                             didSearch: (String) -> Void, visit: (NSRange) -> Bool) throws {
        try Task.checkCancellation()
        didPrepare()
        let source = text as NSString
        // Quotes and dashes fold one UTF-16 unit for one, so ranges found here are ranges in `text`.
        let folded = SearchEngine.foldingQuotesAndDashes(text) as NSString
        let joined = try searchCopy(text, collapseWhitespace: matchingPhraseWhitespace && terms.contains { $0.contains(" ") })
        let joinedFolded = joined.map { SearchEngine.foldingQuotesAndDashes($0.text) as NSString }
        let terms = terms.map(SearchEngine.foldingQuotesAndDashes)
        let length = source.length
        let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        // nil = not searched; NSNotFound = exhausted. Keep absent terms exhausted
        // while replaying backwards instead of rescanning the remaining page.
        var candidates = Array<NSRange?>(repeating: nil, count: terms.count)
        // The same for the joined copy; its matches are kept as ranges in `text`.
        var joinedCandidates = candidates
        /// The first match of `term` in the joined copy that begins at or after `start` in `text`,
        /// as the range in `text` from its first unit to its last, whatever was dropped between them.
        func joinedMatch(of term: String, from start: Int) -> NSRange {
            let notFound = NSRange(location: NSNotFound, length: 0)
            guard let offsets = joined?.offsets, let joinedFolded else { return notFound }
            // Offsets rise, so the first joined unit at or after `start` is found by halving.
            var low = 0
            var high = offsets.count
            while low < high {
                let middle = (low + high) / 2
                if offsets[middle] < start { low = middle + 1 } else { high = middle }
            }
            let found = joinedFolded.range(of: term, options: options,
                range: NSRange(location: low, length: joinedFolded.length - low), locale: SearchEngine.posixLocale)
            guard found.location != NSNotFound, found.length > 0 else { return notFound }
            let last = NSMaxRange(found) - 1
            let end = joined?.spaceEnds[last] ?? (offsets[last] + 1)
            return NSRange(location: offsets[found.location], length: end - offsets[found.location])
        }
        func next(start: Int) throws -> NSRange? {
            guard start < length else { return nil }
            var result: NSRange?
            // The match that begins first in `text` wins, the longer one at the same place.
            func offer(_ found: NSRange) {
                guard found.location != NSNotFound, found.length > 0 else { return }
                // Folded matching can omit a decomposed combining mark.
                let candidate = source.rangeOfComposedCharacterSequences(for: found)
                if let previous = result {
                    if candidate.location < previous.location ||
                        (candidate.location == previous.location && candidate.length > previous.length) { result = candidate }
                } else { result = candidate }
            }
            for (index, term) in terms.enumerated() where !term.isEmpty {
                try Task.checkCancellation()
                if candidates[index] == nil || candidates[index]!.location < start {
                    didSearch(term)
                    candidates[index] = folded.range(of: term, options: options,
                        range: NSRange(location: start, length: length - start), locale: SearchEngine.posixLocale)
                }
                offer(candidates[index]!)
                // An earlier hyphenated occurrence is not passed over for a later plain one: both
                // copies offer their next match, and the one that begins first in `text` is kept.
                guard joinedFolded != nil else { continue }
                if joinedCandidates[index] == nil || joinedCandidates[index]!.location < start {
                    didSearch(term)
                    joinedCandidates[index] = joinedMatch(of: term, from: start)
                }
                offer(joinedCandidates[index]!)
            }
            return result
        }
        var start = first
        while let match = try next(start: start), visit(match) {
            let end = NSMaxRange(match)
            guard end > start else { break }
            start = end
        }
    }
}

/// Where the words of a search are in a passage, for showing them marked.
public enum SearchHighlight {
    /// The ranges of `text` that Find would step through for `query`, in order and without
    /// overlap: the same matcher, so a word hyphenated at a line end is found too. No more
    /// than `limit` are returned, and none when the query has no words or nothing matches.
    public static func ranges(in text: String, query: String, limit: Int = 40) -> [Range<String.Index>] {
        let terms = PassageSearch.terms(query)
        guard !terms.isEmpty, !text.isEmpty, limit > 0 else { return [] }
        var found: [Range<String.Index>] = []
        var last: NSRange?
        while found.count < limit,
              let match = try? PassageSearch.range(in: text, terms: terms, after: last, matchingPhraseWhitespace: true),
              match.length > 0, let range = Range(match, in: text) {
            found.append(range)
            last = match
        }
        return found
    }
}
