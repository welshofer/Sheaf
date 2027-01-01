import Foundation

fileprivate struct SearchQueryToken {
    let value: String
    let range: Range<String.Index>
    let isQuoted: Bool
    var isQuotedTag = false

    var isTagFilter: Bool { (isQuotedTag || !isQuoted) && value.hasPrefix("#") }
    var isTypeFilter: Bool { !isQuoted && value.hasPrefix("type:") }

    var isDateFilter: Bool {
        !isQuoted && (value.hasPrefix("after:") || value.hasPrefix("before:"))
    }
}

/// Capture dates use Gregorian local calendar days. `after:` includes that day's
/// midnight; `before:` excludes that day's midnight. Inject the zone for replay/tests.
public struct SearchQuery: Sendable {
    public let tags: [String]
    public let types: [String]
    public let terms: [String]
    public let capturedFrom: Date?
    public let capturedBefore: Date?
    public let validationMessage: String?

    public init(_ query: String, timeZone: TimeZone = .current) {
        let tokens = SearchEngine.queryTokens(query)
        tags = tokens.filter(\.isTagFilter).map { String($0.value.dropFirst()) }
        types = tokens.filter(\.isTypeFilter).map { String($0.value.dropFirst(5)) }
        // A token made only of soft hyphens normalizes to an empty string. Nothing matches an empty
        // term, so one left in would turn a query pasted with a soft hyphen in it into no results.
        terms = tokens.filter { !$0.isTagFilter && !$0.isTypeFilter && !$0.isDateFilter }.map(\.value).filter { !$0.isEmpty }
        var lower: Date?, upper: Date?, problem: String?
        for token in tokens where token.isDateFilter {
            let isLower = token.value.hasPrefix("after:")
            let value = String(token.value.dropFirst(isLower ? 6 : 7))
            guard let date = Self.day(value, timeZone: timeZone) else {
                problem = "Use after:YYYY-MM-DD or before:YYYY-MM-DD with a valid date."
                continue
            }
            if isLower { lower = max(lower ?? date, date) }
            else { upper = min(upper ?? date, date) }
        }
        if let lower, let upper, lower >= upper {
            problem = "The start date must be earlier than the Before date."
        }
        capturedFrom = lower; capturedBefore = upper; validationMessage = problem
    }

    public func matchesMetadata(_ document: SearchDocument) -> Bool {
        guard matchesKindAndDate(document) else { return false }
        guard !tags.isEmpty else { return true }
        let (personal, automatic) = filterTags(in: document)
        return matchesTags(personal, automatic)
    }

    // Filter-only comparisons need just the winning source for a single tag.
    // Personal tags take priority. Page evidence is still read from the full document.
    fileprivate func filterTags(in document: SearchDocument) -> ([String], [String]) {
        guard let tag = tags.first else { return ([], []) }
        if tags.count == 1 {
            if document.tags.contains(where: { SearchEngine.normalize($0) == tag }) { return ([tag], []) }
            if document.automaticTags.contains(where: { SearchEngine.normalize($0) == tag }) { return ([], [tag]) }
            return ([], [])
        }
        return (document.tags.map(SearchEngine.normalize), document.automaticTags.map(SearchEngine.normalize))
    }

    fileprivate func matchesKindAndDate(_ document: SearchDocument) -> Bool {
        validationMessage == nil &&
            (capturedFrom.map { document.capturedAt >= $0 } ?? true) &&
            (capturedBefore.map { document.capturedAt < $0 } ?? true) &&
            (types.isEmpty || types.contains(document.kind.rawValue) || types.contains(SearchEngine.normalize(document.kind.label)))
    }

    fileprivate func matchesTags(_ personal: [String], _ automatic: [String]) -> Bool {
        tags.allSatisfy { personal.contains($0) || automatic.contains($0) }
    }

    public static func dateToken(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1, parts.month ?? 1, parts.day ?? 1)
    }

    public static func removingDateFilters(_ query: String) -> String {
        var result = ""
        var start = query.startIndex
        // Keep original slices so quoted text, spelling, and unrelated filters survive.
        for token in SearchEngine.queryTokens(query) where token.isDateFilter {
            result += query[start..<token.range.lowerBound]
            start = token.range.upperBound
        }
        result += query[start...]
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func day(_ text: String, timeZone: TimeZone) -> Date? {
        let bytes = Array(text.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45,
              bytes.enumerated().allSatisfy({ [4, 7].contains($0.offset) || (48...57).contains($0.element) }) else { return nil }
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (1...9999).contains(parts[0]) else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              dateToken(date, timeZone: timeZone) == text else { return nil }
        return calendar.startOfDay(for: date)
    }
}

public struct SearchHit: Identifiable, Sendable {
    public let id: UUID
    /// A PDF can keep its id after its contents and page evidence change.
    public let originalSHA256: String?
    public let score: Int
    public let reason: String
    /// `reason` in the words Sheaf shows: notes, file name, suggested keywords and text.
    public let sheafReason: String
    public let excerpt: String
    public let pageNumber: Int?
}

/// Deterministic lexical search for the first milestone. This is not semantic search.
extension SearchQuery {
    /// The search text that finds the PDFs with one tag: `#taxes`, or `#"to read"` for a
    /// tag with a space in it. The quotes are a pair the tag does not hold itself. Nil for
    /// a tag no filter can name: an empty one, or one that holds every kind of quote.
    public static func tagFilter(for tag: String) -> String? {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let quotes: [(open: Character, close: Character)] = [("\"", "\""), ("\u{201C}", "\u{201D}"), ("\u{00AB}", "\u{00BB}")]
        if !trimmed.contains(where: { $0.isWhitespace || SearchEngine.phraseQuotes.contains($0) }) { return "#" + trimmed }
        for pair in quotes where !trimmed.contains(pair.open) && !trimmed.contains(pair.close) {
            let filter = "#\(pair.open)\(trimmed)\(pair.close)"
            // Asked of the parser itself, so the text is never one it would read differently.
            let parsed = SearchQuery(filter)
            if parsed.tags == [SearchEngine.normalize(trimmed)], parsed.terms.isEmpty { return filter }
        }
        return nil
    }
}

/// What the search field offers while a #tag is being typed.
public enum SearchSuggestions {
    public struct TagCompletion: Equatable, Sendable, Identifiable {
        /// The tag as its PDFs spell it.
        public let tag: String
        /// The whole search text once this tag is chosen: what was typed before the #word, the tag's filter, and a space.
        public let completion: String
        public var id: String { completion }
    }

    /// Every tag of a library and how many times it is used, worked out once and then asked of for
    /// each #word typed. Each tag is kept as the first PDF that has it spells it.
    public struct TagCounts: Sendable {
        fileprivate struct Use: Sendable {
            /// The tag as a search reads it.
            let key: String
            let tag: String
            var count: Int
        }
        /// In suggestion order, shared by all prefixes for this library revision.
        fileprivate let uses: [Use]

        /// `tags` is every tag of every PDF, repeats included; they are how use is counted.
        public init(_ tags: [String]) {
            var places: [String: Int] = [:]
            var firstSpellings: [String: Int] = [:]
            var uses: [Use] = []
            for tag in tags {
                // Repeated labels across PDFs need no further folding. Canonically
                // equivalent spellings can share a Swift key, so compare bytes too.
                if let place = firstSpellings[tag], uses[place].tag.utf8.elementsEqual(tag.utf8) {
                    uses[place].count += 1
                    continue
                }
                let key = SearchEngine.normalize(tag)
                guard !key.isEmpty else { continue }
                if let place = places[key] {
                    uses[place].count += 1
                } else {
                    places[key] = uses.count
                    firstSpellings[tag] = uses.count
                    uses.append(Use(key: key, tag: tag, count: 1))
                }
            }
            self.uses = uses.sorted {
                $0.count != $1.count ? $0.count > $1.count : $0.tag.localizedStandardCompare($1.tag) == .orderedAscending
            }
        }
    }

    /// The tags that begin with the #word the text ends in, most used first and then by name.
    /// `tags` is every tag of every PDF, repeats included; they are how use is counted.
    /// Tags already filtering the query do not take up a slot.
    /// Nothing is offered when the text does not end in a #word, when that word is quoted,
    /// or when it already names a tag in full and no longer tag begins with it.
    public static func tagCompletions(for query: String, tags: [String], limit: Int = 8) -> [TagCompletion] {
        tagCompletions(for: query, limit: limit) { TagCounts(tags) }
    }

    /// What `tagCompletions(for:tags:limit:)` offers, from tags counted once, for a caller that asks
    /// again for each letter typed. `counts` is asked for only when the text ends in a #word that is
    /// not quoted, so no tag needs to be read for any other text.
    public static func tagCompletions(for query: String, limit: Int = 8, counts: () -> TagCounts) -> [TagCompletion] {
        guard limit > 0, let last = query.last, !last.isWhitespace else { return [] }
        let wordStart = query.lastIndex(where: \.isWhitespace).map(query.index(after:)) ?? query.startIndex
        let word = query[wordStart...]
        guard word.first == "#", !word.contains(where: SearchEngine.phraseQuotes.contains) else { return [] }
        let head = String(query[..<wordStart])
        // The final space can be inside a phrase or a quoted tag still being
        // typed. Only the parser knows which kind of quote closes it.
        var active = Set<String>()
        if !head.isEmpty {
            let tokens = SearchEngine.queryTokens(query)
            guard let token = tokens.last, !token.isQuoted,
                  token.isTagFilter, token.range == wordStart..<query.endIndex else { return [] }
            for earlier in tokens.dropLast() where earlier.isTagFilter {
                active.insert(String(earlier.value.dropFirst()))
            }
        }
        let prefix = SearchEngine.normalize(String(word.dropFirst()))
        var result: [TagCompletion] = []
        for use in counts().uses where use.key != prefix && use.key.hasPrefix(prefix) {
            guard !active.contains(use.key), let filter = SearchQuery.tagFilter(for: use.tag) else { continue }
            result.append(TagCompletion(tag: use.tag, completion: head + filter + " "))
            if result.count == limit { break }
        }
        return result
    }
}

/// Quoted phrases stay intact; #tags and type:pdf are exact filters.
public enum SearchEngine {
    public static func needsDocumentText(_ query: String) -> Bool {
        let parsed = SearchQuery(query)
        return parsed.validationMessage == nil && !parsed.terms.isEmpty
    }

    public static func search(_ query: String, in documents: [SearchDocument], timeZone: TimeZone = .current) -> [SearchHit] {
        guard !Task.isCancelled else { return [] }
        let parsed = SearchQuery(query, timeZone: timeZone)
        let distinct = Set(parsed.terms)
        return search(parsed, in: documents, firstPages: { document in
            var remaining = distinct
            var matches: [String: (number: Int, source: String)] = [:]
            // Do not decode encoded pages for a metadata-only query. Hold at most
            // one normalized page at a time, stopping as soon as all terms match.
            guard !remaining.isEmpty else { return matches }
            for page in document.pages {
                guard !Task.isCancelled else { break }
                let normalized = normalize(page.text)
                for term in remaining where normalized.contains(term) {
                    matches[term] = (page.number, page.text)
                    remaining.remove(term)
                }
                if remaining.isEmpty { break }
            }
            return matches
        }, pageText: { $0 })
    }

    /// Each normalized term maps to its first verified whole-letter match.
    /// An index can keep only references until a hit needs its original excerpt.
    public static func search<Source: Sendable>(
        _ parsed: SearchQuery, in documents: [SearchDocument],
        firstPages: (SearchDocument) -> [String: (number: Int, source: Source)],
        pageText: (Source) throws -> String
    ) rethrows -> [SearchHit] {
        guard parsed.validationMessage == nil else { return [] }
        let tags = parsed.tags, terms = parsed.terms

        let ranked: [(SearchHit, Date)] = try documents.compactMap { document in
            guard !Task.isCancelled, parsed.matchesKindAndDate(document) else { return nil }
            let (normalizedTags, automaticTags) = terms.isEmpty
                ? parsed.filterTags(in: document)
                : (document.tags.map(normalize), document.automaticTags.map(normalize))
            guard parsed.matchesTags(normalizedTags, automaticTags) else { return nil }

            // Browsing and tag/type filters must never decode or normalize document bodies.
            let title = terms.isEmpty ? "" : normalize(document.title)
            let context = terms.isEmpty ? "" : normalize(document.context)
            let filename = terms.isEmpty ? "" : normalize(document.originalFilename)
            let sourceURL = terms.isEmpty ? "" : normalize(document.sourceURL?.removingPercentEncoding ?? document.sourceURL ?? "")
            let pages = terms.isEmpty ? [:] : firstPages(document)
            var score = 0
            var reasons = Set<String>()
            var matchingPage: Int?
            var pageExcerpt: (source: Source, term: String)?
            var noteTerm: String?
            // The notes and a suggested keyword's passage are cut to 220 characters where they are
            // taken. An excerpt cut around a match already ends with a whole word and its ellipsis,
            // which a second cut would take off.
            // Most candidates are rejected or show evidence from another field.
            lazy var excerpt = String(document.context.prefix(220))

            for term in terms {
                guard !Task.isCancelled else { return nil }
                var found = false
                if title.contains(term) {
                    score += 12
                    reasons.insert("title")
                    found = true
                }
                if context.contains(term) {
                    score += 9
                    reasons.insert("your context")
                    noteTerm = term
                    found = true
                }
                if filename.contains(term) {
                    score += 6
                    reasons.insert("original filename")
                    found = true
                }
                if sourceURL.contains(term) {
                    score += 4
                    reasons.insert("saved URL")
                    found = true
                    if excerpt.isEmpty { excerpt = snippet(document.sourceURL ?? "", around: term) }
                }
                if normalizedTags.contains(where: { $0.contains(term) }) {
                    score += 7
                    reasons.insert("tags")
                    found = true
                }
                if automaticTags.contains(where: { $0.contains(term) }) {
                    score += 5
                    reasons.insert("automatic tags")
                    if matchingPage == nil, let evidence = document.automaticTagEvidence.first(where: {
                        normalize($0.term).contains(term) || normalize($0.label).contains(term)
                    }) {
                        matchingPage = evidence.pageNumber
                        if noteTerm == nil { excerpt = String(evidence.snippet.prefix(220)) }
                    }
                    found = true
                }
                if let page = pages[term] {
                    score += 3
                    reasons.insert("document text")
                    if matchingPage == nil {
                        matchingPage = page.number
                        pageExcerpt = (page.source, term)
                    }
                    found = true
                }
                // All meaningful query tokens must match somewhere on the item.
                guard found else { return nil }
            }

            // A note on any term wins over page text. Wait until every term
            // matched before loading a page or constructing either snippet.
            if let noteTerm {
                excerpt = snippet(document.context, around: noteTerm)
            } else if let pageExcerpt {
                excerpt = snippet(try pageText(pageExcerpt.source), around: pageExcerpt.term)
            }
            if tags.contains(where: { normalizedTags.contains($0) }) { reasons.insert("tags") }
            if tags.contains(where: { automaticTags.contains($0) && !normalizedTags.contains($0) }) { reasons.insert("automatic tags") }
            if !tags.isEmpty, matchingPage == nil, let evidence = document.automaticTagEvidence.first(where: {
                tags.contains(normalize($0.term)) || tags.contains(normalize($0.label))
            }) { matchingPage = evidence.pageNumber; if excerpt.isEmpty { excerpt = String(evidence.snippet.prefix(220)) } }
            let reason = reasons.isEmpty ? document.kind.label : "Matched " + reasons.sorted().joined(separator: ", ")
            let sheafReason = reasons.isEmpty ? reason : "Matched " + reasons.map(sheafWord).sorted().joined(separator: ", ")
            return (SearchHit(
                id: document.id, originalSHA256: document.originalSHA256,
                score: score, reason: reason, sheafReason: sheafReason,
                excerpt: excerpt, pageNumber: matchingPage
            ), document.capturedAt)
        }

        guard !Task.isCancelled else { return [] }
        return ranked.sorted {
            if $0.0.score != $1.0.score { return $0.0.score > $1.0.score }
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0.id.uuidString < $1.0.id.uuidString
        }.map(\.0)
    }

    /// The word Sheaf shows for a matched field that `reason` names in Gather's word; a field
    /// both call the same, such as the title and the tags, keeps its word.
    private static func sheafWord(_ field: String) -> String {
        switch field {
        case "your context": "notes"
        case "original filename": "file name"
        case "automatic tags": "suggested keywords"
        case "document text": "text"
        default: field
        }
    }

    /// Shared by every folding/normalization hot path so a Locale is not
    /// allocated per token during indexing and per page during search.
    public static let posixLocale = Locale(identifier: "en_US_POSIX")

    // A phrase is closed only by a quote of its opener's kind: straight, curly (U+201C, U+201D,
    // U+201E) or angle (U+00AB, U+00BB). A quote of another kind inside it, such as one copied
    // from the page, stays in the phrase. A phrase that no quote of its kind follows runs to the
    // end of the query, so a phrase being typed is searched before its closing quote is typed.
    // Groups 2 to 4 hold the phrase, one group for each kind.
    private static let queryTokenRegex: NSRegularExpression? =
        try? NSRegularExpression(pattern: #"(#?)(?:"([^"]+)(?:"|\z)|[\u201C\u201D\u201E]([^\u201C\u201D\u201E]+)(?:[\u201C\u201D]|\z)|[\u00AB\u00BB]([^\u00AB\u00BB]+)(?:[\u00AB\u00BB]|\z))|(\S+)"#)

    /// The quotes that open and close a phrase, as `queryTokenRegex` reads them.
    fileprivate static let phraseQuotes: Set<Character> = ["\"", "\u{201C}", "\u{201D}", "\u{201E}", "\u{00AB}", "\u{00BB}"]

    /// Typeset text uses curly apostrophes and quotes where a keyboard types straight ones, and
    /// a hyphen (U+2010), non-breaking hyphen (U+2011), figure dash (U+2012), en dash (U+2013) or
    /// minus sign (U+2212) where a keyboard types "-". Each folds to one ASCII character, one
    /// UTF-16 unit for one, so an offset found in folded text is the same offset in the original,
    /// for snippets and highlighting. The em dash separates clauses, not words, and is left alone.
    /// A pointed Hebrew letter that is one character (U+FB1D to U+FB4E) folds to its base letter
    /// the same way, one unit for one: PDFKit reads shin with its dot and vav with holam back as
    /// one character each, where a keyboard types the letter alone.
    /// An Arabic presentation form that stands for one letter folds to that letter, and Farsi yeh
    /// and heh doachashmee fold to yeh and heh, again one unit for one: PDFKit reads Arabic set in
    /// Times New Roman, Arial, Tahoma or Courier New back that way. A ligature, which stands for
    /// two or more letters, is left as it is here: `normalize` expands it, and so does the copy of
    /// the page that Find searches beside the page itself (`joiningLineEndHyphensWithOffsets`).
    private static func foldedQuoteOrDash(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch scalar.value {
        case 0x2018, 0x2019: "'"
        case 0x201C, 0x201D, 0x201E, 0x00AB, 0x00BB: "\""
        case 0x2010, 0x2011, 0x2012, 0x2013, 0x2212: "-"
        case 0x06BE, 0x06CC: foldedYehOrHeh(scalar)
        case 0xFB1D...0xFB4E: hebrewBaseLetters[Int(scalar.value - 0xFB1D)]
        case 0xFB50...0xFDFF, 0xFE70...0xFEFF: arabicSingleLetters[Int(scalar.value - 0xFB50)]
        default: scalar
        }
    }

    /// In those fonts PDFKit reads yeh at the start and in the middle of a word as Farsi yeh
    /// (U+06CC), and heh there as heh doachashmee (U+06BE): the same shapes. Each folds to the
    /// letter a keyboard types, yeh (U+064A) and heh (U+0647); a query typed with Farsi yeh folds too.
    private static func foldedYehOrHeh(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch scalar.value {
        case 0x06CC: "\u{64A}"
        case 0x06BE: "\u{647}"
        default: scalar
        }
    }

    /// The Arabic presentation forms, U+FB50 to U+FDFF and U+FE70 to U+FEFF: the shape a letter
    /// takes alone, first, in the middle or last in a joined group, and the ligatures. Between the
    /// two ranges (U+FE00 to U+FE6F) are variation selectors and other scripts' forms, not Arabic.
    private static func isArabicPresentationForm(_ scalar: Unicode.Scalar) -> Bool {
        (0xFB50...0xFDFF).contains(scalar.value) || (0xFE70...0xFEFF).contains(scalar.value)
    }

    /// What each scalar from U+FB50 to U+FEFF stands for, in order. For an Arabic presentation form
    /// it is the letters of its composed compatibility mapping: lam and alef for the lam-alef
    /// ligature (U+FEFB), alef, lam, lam and heh for the Allah ligature (U+FDF2), and the one letter
    /// waw with hamza (U+0624) for that letter's final form (U+FE86). A form with no such mapping,
    /// and every scalar between the two ranges, is its own entry. Built once, because `normalize`
    /// reads it for every such form of every page.
    private static let arabicPresentationLetters: [[Unicode.Scalar]] = (UInt32(0xFB50)...0xFEFF).compactMap { Unicode.Scalar($0) }.map { form in
        guard isArabicPresentationForm(form) else { return [form] }
        let letters = Array(String(form).precomposedStringWithCompatibilityMapping.unicodeScalars)
        return letters.isEmpty ? [form] : letters
    }

    /// What each scalar from U+FB50 to U+FEFF folds to, in order, one UTF-16 unit for one: for a
    /// form that stands for exactly one letter, that letter, with yeh and heh folded as above.
    /// A ligature, like every other scalar there, is its own entry.
    private static let arabicSingleLetters: [Unicode.Scalar] = (UInt32(0xFB50)...0xFEFF).compactMap { Unicode.Scalar($0) }.map { form in
        let letters = arabicPresentationLetters[Int(form.value - 0xFB50)]
        guard letters.count == 1, UTF16.width(letters[0]) == 1 else { return form }
        return foldedYehOrHeh(letters[0])
    }

    /// `text` with each Arabic presentation form replaced by the letters it stands for, so a page
    /// PDFKit reads as contextual shapes and ligatures is searched as the letters a keyboard types.
    /// A ligature becomes two or more letters, so the result can be longer than `text`: offsets
    /// found in it are not offsets in the original. `normalize` uses it, and `snippet` for an
    /// excerpt around a word the page draws with a ligature.
    private static func expandingArabicPresentationForms(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isArabicPresentationForm) else { return text }
        let table = arabicPresentationLetters
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isArabicPresentationForm(scalar) {
                for letter in table[Int(scalar.value - 0xFB50)] { scalars.append(letter) }
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// An Arabic presentation form that stands for two or more scalars, such as lam-alef (U+FEFB)
    /// and Allah (U+FDF2). `foldedQuoteOrDash` leaves these as they are: one UTF-16 unit cannot
    /// hold their letters.
    private static func isArabicLigature(_ scalar: Unicode.Scalar) -> Bool {
        isArabicPresentationForm(scalar) && arabicPresentationLetters[Int(scalar.value - 0xFB50)].count > 1
    }

    /// `text` with each Arabic ligature replaced by the letters it stands for, as `normalize`
    /// replaces it, and for each UTF-16 unit of the result the offset of its place in the page.
    /// `offsets` holds that offset for each unit of `text`; nil means `text` is the page, so a unit
    /// is at its own offset. Every letter of a ligature takes the ligature's offset, so the offsets
    /// rise or stay, and a match that begins or ends inside a ligature covers the whole character.
    /// nil when `text` holds no ligature: the result would be `text` itself.
    private static func expandingArabicLigatures(_ text: String, offsets: [Int]?) -> (joined: String, offsets: [Int])? {
        guard text.unicodeScalars.contains(where: isArabicLigature) else { return nil }
        let table = arabicPresentationLetters
        var scalars = String.UnicodeScalarView()
        var expanded: [Int] = []
        // The UTF-16 offset in `text` of the scalar being read.
        var unit = 0
        for scalar in text.unicodeScalars {
            let width = UTF16.width(scalar)
            if isArabicLigature(scalar) {
                let place = offsets?[unit] ?? unit
                for letter in table[Int(scalar.value - 0xFB50)] {
                    scalars.append(letter)
                    for _ in 0..<UTF16.width(letter) { expanded.append(place) }
                }
            } else {
                scalars.append(scalar)
                for part in unit..<unit + width { expanded.append(offsets?[part] ?? part) }
            }
            unit += width
        }
        return (String(scalars), expanded)
    }

    /// What each scalar from U+FB1D to U+FB4E folds to, in order: the first scalar of its canonical
    /// decomposition, so shin (U+05E9) for shin with its dot (U+FB2A) and for shin with dagesh and
    /// its dot (U+FB2C). A scalar there with no such decomposition, such as the wide letters, is
    /// its own entry. Built once, because `normalize` folds every scalar of every page.
    private static let hebrewBaseLetters: [Unicode.Scalar] = (UInt32(0xFB1D)...0xFB4E).compactMap { Unicode.Scalar($0) }.map { pointed in
        let base = String(pointed).decomposedStringWithCanonicalMapping.unicodeScalars.first ?? pointed
        return UTF16.width(base) == 1 ? base : pointed
    }

    /// Arabic and Hebrew are typed without their vowel marks, and a PDF can print them: harakat,
    /// shadda, tanween and the superscript alef, Hebrew points and cantillation marks. These are
    /// the nonspacing marks from U+0590 to U+06FF, and `normalize` drops them, so a word is found
    /// whether or not the page prints them. Madda and hamza written as separate marks (U+0653 to
    /// U+0655) are part of the letter and stay. The marks of other scripts are left alone.
    private static func isArabicOrHebrewMark(_ scalar: Unicode.Scalar) -> Bool {
        (0x0590...0x06FF).contains(scalar.value) && !(0x0653...0x0655).contains(scalar.value)
            && scalar.properties.generalCategory == .nonspacingMark
    }

    /// `text` with only its curly quotes, typeset dashes, one-character pointed Hebrew letters and
    /// one-letter Arabic presentation forms folded; every other character, and every UTF-16 offset, unchanged.
    static func foldingQuotesAndDashes(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { foldedQuoteOrDash($0) != $0 }) else { return text }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.lazy.map(foldedQuoteOrDash))
        return String(scalars)
    }

    private static func isHyphen(_ scalar: Unicode.Scalar) -> Bool { scalar == "-" || scalar == "\u{2010}" }

    /// The index just past a run of whitespace that starts at `start` and holds a line break, or nil.
    private static func lineBreakRunEnd(in scalars: [Unicode.Scalar], from start: Int) -> Int? {
        var index = start
        var sawBreak = false
        while index < scalars.count, scalars[index].properties.isWhitespace {
            if Character(scalars[index]).isNewline { sawBreak = true }
            index += 1
        }
        return sawBreak ? index : nil
    }

    /// PDF text keeps a word hyphenated at a line end as "learn-\ning", and can hold a soft
    /// hyphen (U+00AD) with or without a break after it. This joins a lowercase letter, a hyphen,
    /// a line break and a lowercase letter into one word, and drops every soft hyphen together
    /// with a line break after it. A compound broken at a line end ("well-\nknown") is then found
    /// by its joined form or by its separate words, not by its hyphenated form.
    /// The result can be shorter than `text`: an offset found in it is an offset in the original
    /// only through `joiningLineEndHyphensWithOffsets`.
    static func joiningLineEndHyphens(_ text: String) -> String {
        joinLineEndHyphens(text, recordingOffsets: false)?.joined ?? text
    }

    /// `joiningLineEndHyphens(text)` together with, for each UTF-16 unit of that joined copy, the
    /// unit's offset in `text`: the offsets rise, and step over each hyphen and line break dropped.
    /// A match found in the copy from unit `a` up to, not including, unit `b` is
    /// `offsets[a] ..< offsets[b - 1] + 1` in `text`, so "learning" found in the copy covers
    /// "learn-\ning" on the page.
    /// The copy also holds each Arabic ligature as its letters, every letter at the ligature's
    /// offset, so there the offsets rise or stay. A query is searched as letters (`normalize`),
    /// whether it was typed or copied from the page with the ligature in it, and a match found
    /// in the copy covers the ligature on the page.
    /// nil when nothing is joined and the page holds no ligature: the copy would be `text` itself.
    static func joiningLineEndHyphensWithOffsets(_ text: String) -> (joined: String, offsets: [Int])? {
        let joined = joinLineEndHyphens(text, recordingOffsets: true)
        return expandingArabicLigatures(joined?.joined ?? text, offsets: joined?.offsets) ?? joined
    }

    /// The one joining rule behind both functions above. nil when it drops nothing; `offsets` is
    /// filled only with `recordingOffsets`, so indexing and the library search do not pay for it.
    private static func joinLineEndHyphens(_ text: String, recordingOffsets: Bool) -> (joined: String, offsets: [Int])? {
        // Keep ordinary compounds and part numbers out of the full-page copy and offset map.
        var afterHyphen = false
        let mayDrop = text.unicodeScalars.contains { scalar in
            if scalar == "\u{AD}" { return true }
            if afterHyphen && scalar.properties.isWhitespace { return Character(scalar).isNewline }
            afterHyphen = isHyphen(scalar)
            return false
        }
        guard mayDrop else { return nil }
        let input = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        var offsets: [Int] = []
        // The UTF-16 offset in `text` of `input[index]`, kept only while recording.
        var offset = 0
        var droppedAny = false
        var index = 0
        while index < input.count {
            let scalar = input[index]
            // Set when the scalar at `index` is dropped: where reading goes on, past a line break dropped with it.
            var resume: Int?
            if scalar == "\u{AD}" {
                resume = lineBreakRunEnd(in: input, from: index + 1) ?? index + 1
            } else if isHyphen(scalar),
               output.reversed().first(where: { $0.properties.generalCategory != .nonspacingMark })?.properties.isLowercase == true,
               let next = lineBreakRunEnd(in: input, from: index + 1), next < input.count, input[next].properties.isLowercase {
                resume = next
            }
            if let resume {
                if recordingOffsets { for dropped in input[index..<resume] { offset += UTF16.width(dropped) } }
                droppedAny = true
                index = resume
                continue
            }
            output.append(scalar)
            if recordingOffsets {
                for _ in 0..<UTF16.width(scalar) {
                    offsets.append(offset)
                    offset += 1
                }
            }
            index += 1
        }
        return droppedAny ? (String(output), offsets) : nil
    }

    /// Folds case, diacritics, width, curly quotes and typeset dashes, joins words hyphenated at a line end,
    /// and collapses every run of whitespace, line breaks included, to one space, so a phrase
    /// that a PDF wraps across lines still matches its quoted form. Arabic and Hebrew vowel marks
    /// are dropped and a pointed Hebrew letter becomes its base letter, so a word typed without
    /// its marks matches the word a PDF prints with them. An Arabic presentation form becomes the
    /// letter or letters it stands for, so a typed word matches a page PDFKit reads as shapes and ligatures.
    public static func normalize(_ text: String) -> String {
        // Plain titles, filenames and tags often need only a change of case.
        if hasSimpleSpacingAndASCII(text) { return text.lowercased() }
        let folded = expandingArabicPresentationForms(joiningLineEndHyphens(text))
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: posixLocale)
            .lowercased()
        var scalars = String.UnicodeScalarView()
        var previousWasSpace = false
        // A mark that is dropped changes nothing: whitespace on both sides of it stays one run.
        for scalar in folded.unicodeScalars where !isArabicOrHebrewMark(scalar) {
            if scalar.properties.isWhitespace {
                if !previousWasSpace { scalars.append(" ") }
                previousWasSpace = true
            } else {
                scalars.append(foldedQuoteOrDash(scalar))
                previousWasSpace = false
            }
        }
        return String(scalars)
    }

    private static func hasSimpleSpacingAndASCII(_ text: String) -> Bool {
        var space = false
        for byte in text.utf8 {
            guard (32...126).contains(byte), !(space && byte == 32) else { return false }
            space = byte == 32
        }
        return true
    }

    public static func tokenize(_ query: String) -> [String] {
        queryTokens(query).map(\.value)
    }

    fileprivate static func queryTokens(_ query: String) -> [SearchQueryToken] {
        guard let regex = queryTokenRegex else { return [] }
        return regex.matches(in: query, range: NSRange(query.startIndex..., in: query)).compactMap { match in
            guard let range = Range(match.range, in: query) else { return nil }
            if let phrase = (2...4).lazy.compactMap({ Range(match.range(at: $0), in: query) }).first,
               let prefix = Range(match.range(at: 1), in: query) {
                return SearchQueryToken(value: normalize(String(query[prefix]) + String(query[phrase])), range: range,
                                        isQuoted: true, isQuotedTag: !query[prefix].isEmpty)
            }
            // A word made only of quote marks holds nothing to search for: the opening quote of a
            // phrase whose first letter is not typed yet, or a pair with nothing between.
            guard !query[range].allSatisfy(phraseQuotes.contains) else { return nil }
            return SearchQueryToken(value: normalize(String(query[range])), range: range, isQuoted: false)
        }
    }

    /// `text` with every run of whitespace, line breaks included, turned into one space; case and
    /// every other character unchanged.
    static func collapsingWhitespace(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var previousWasSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                if !previousWasSpace { scalars.append(" ") }
                previousWasSpace = true
            } else {
                scalars.append(scalar)
                previousWasSpace = false
            }
        }
        return String(scalars)
    }

    private static func snippet(_ text: String, around term: String) -> String {
        // Search the original string, with only its quotes and dashes folded one unit for one, so
        // neither diacritic folding nor quote and dash folding can invalidate indices: UTF-16 offsets carry over.
        if let match = range(of: term, in: text) { return excerpt(of: text, around: match) }
        // A match that crosses a line end, a word hyphenated there or a phrase the page wraps, is
        // found only once the lines are joined as `normalize` joins them: cut the excerpt from that copy.
        let unwrapped = collapsingWhitespace(joiningLineEndHyphens(text))
        if let match = range(of: term, in: unwrapped) { return excerpt(of: unwrapped, around: match) }
        // A word the page draws with an Arabic ligature is found only once the ligature is written
        // as its letters, as `normalize` writes it: cut the excerpt from that copy.
        let lettered = expandingArabicPresentationForms(unwrapped)
        if let match = range(of: term, in: lettered) { return excerpt(of: lettered, around: match) }
        return String(text.prefix(220))
    }

    private static func range(of term: String, in text: String) -> Range<String.Index>? {
        let folded = foldingQuotesAndDashes(text)
        guard let found = folded.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) else {
            return nil
        }
        return Range(NSRange(found, in: folded), in: text)
    }

    private static func excerpt(of text: String, around match: Range<String.Index>) -> String {
        let limit = 220
        var start = text.index(match.lowerBound, offsetBy: -55, limitedBy: text.startIndex) ?? text.startIndex
        var end = text.index(start, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
        // Give up just enough leading context to keep a fitting phrase highlightable.
        if end < match.upperBound,
           let shifted = text.index(match.upperBound, offsetBy: -limit, limitedBy: text.startIndex),
           shifted <= match.lowerBound {
            start = shifted
            end = match.upperBound
        }
        let words = wholeWords(of: text, in: start..<end, around: match)
        return (words.lowerBound == text.startIndex ? "" : "…") + String(text[words])
            .replacingOccurrences(of: "\n", with: " ") + (words.upperBound == text.endIndex ? "" : "…")
    }

    /// The part of `window` that begins and ends with a whole word, for an excerpt cut from `text`
    /// around `match`: its start moves forward to the start of a word and its end back to the end
    /// of one, never past the match. Words are separated by whitespace, line breaks included.
    /// Chinese and Japanese are written without spaces, and their lines break anywhere, so a cut
    /// between two of their characters stays where it is. So does an end of `text`, and a cut with
    /// no word boundary between it and the match, such as one inside a long web address.
    public static func wholeWords(of text: String, in window: Range<String.Index>,
                                  around match: Range<String.Index>) -> Range<String.Index> {
        var start = window.lowerBound
        if start > text.startIndex {
            var index = start
            while index <= match.lowerBound, index < text.endIndex {
                if !text[index].isWhitespace, separatesWords(text[text.index(before: index)], text[index]) {
                    start = index
                    break
                }
                index = text.index(after: index)
            }
        }
        var end = window.upperBound
        if end < text.endIndex {
            var index = end
            while index >= match.upperBound, index > text.startIndex {
                let previous = text[text.index(before: index)]
                if !previous.isWhitespace, separatesWords(previous, text[index]) {
                    end = index
                    break
                }
                index = text.index(before: index)
            }
        }
        return start..<max(start, end)
    }

    /// Whether an excerpt may begin or end between `before` and `after`: there is a space or line
    /// break, or a Chinese or Japanese character, on either side.
    private static func separatesWords(_ before: Character, _ after: Character) -> Bool {
        before.isWhitespace || after.isWhitespace || isWrittenWithoutSpaces(before) || isWrittenWithoutSpaces(after)
    }

    /// A Chinese or Japanese character: an ideograph, kana (full or half width), or their punctuation.
    private static func isWrittenWithoutSpaces(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return scalar.properties.isIdeographic || (0x3000...0x30FF).contains(scalar.value)
            || (0x31F0...0x31FF).contains(scalar.value) || (0xFF61...0xFF9F).contains(scalar.value)
    }
}
