import Foundation

/// Machine suggestions always retain the passage that produced them; user tags remain separate.
public struct KeywordEvidence: Codable, Equatable, Sendable, Identifiable {
    public var id: String { term }
    public var term: String
    public var label: String
    public var score: Double
    public var pageNumber: Int?
    public var snippet: String
    public var source: String

    public init(term: String, label: String, score: Double, pageNumber: Int?, snippet: String, source: String) {
        self.term = term; self.label = label; self.score = score
        self.pageNumber = pageNumber; self.snippet = snippet; self.source = source
    }
}

public struct DocumentInsights: Codable, Equatable, Sendable {
    public static let currentVersion = 4
    fileprivate static let maximumKeywordBytes = 160
    fileprivate static let maximumSnippetBytes = 2_048
    public var version = currentVersion
    public var originalSHA256: String
    public var keywords: [KeywordEvidence]
    public var sampledPages: Int
    public var totalPages: Int
    public var textWasTruncated: Bool

    public init(originalSHA256: String, keywords: [KeywordEvidence], sampledPages: Int, totalPages: Int,
                textWasTruncated: Bool = false) {
        self.originalSHA256 = originalSHA256; self.keywords = keywords
        self.sampledPages = sampledPages; self.totalPages = totalPages; self.textWasTruncated = textWasTruncated
    }

    public func validate(originalSHA256: String, pages: [ExtractedPage]) throws {
        try validate(originalSHA256: originalSHA256, totalPages: pages.count) { pages[$0 - 1].text }
    }

    public func validate(originalSHA256: String, totalPages: Int, pageText: (Int) throws -> String) throws {
        guard version == Self.currentVersion, self.originalSHA256 == originalSHA256,
              keywords.count <= 40, Set(keywords.map(\.term)).count == keywords.count,
              self.totalPages == totalPages, sampledPages >= 0, sampledPages <= min(totalPages, 64) else {
            throw SyncRecordError.invalidRecord
        }
        for keyword in keywords {
            guard !keyword.term.isEmpty, keyword.term.utf8.count <= Self.maximumKeywordBytes,
                  !keyword.label.isEmpty, keyword.label.utf8.count <= Self.maximumKeywordBytes,
                  keyword.score.isFinite, keyword.score > 0, keyword.score <= 100,
                  !keyword.snippet.isEmpty, keyword.snippet.utf8.count <= Self.maximumSnippetBytes,
                  ["text", "filename"].contains(keyword.source) else { throw SyncRecordError.invalidRecord }
            if let number = keyword.pageNumber {
                guard keyword.source == "text", number > 0, number <= totalPages,
                      try pageText(number).contains(keyword.snippet) else { throw SyncRecordError.invalidRecord }
            } else if keyword.source != "filename" { throw SyncRecordError.invalidRecord }
        }
    }
}

/// Deterministic bounded keyphrase extraction, with no model/network dependency.
/// Text is sampled across the document, not only from its opening pages.
public enum KeywordExtractor {
    private struct Candidate {
        var count = 0
        var pages: Set<Int> = []
        var filename = false
        var evidence: KeywordEvidence?
    }
    private struct Token {
        var raw: String
        var normalized: String
        var range: Range<String.Index>
    }
    /// English rules by default; a PDF written mostly in another language refuses that language's function words.
    private struct WordRules {
        var refused: Set<String> = []
        var englishPlurals = true
    }

    public static func extract(originalSHA256: String, filename: String, pages: [ExtractedPage]) throws -> DocumentInsights {
        try extract(originalSHA256: originalSHA256, filename: filename, totalPages: pages.count,
                    hasText: pages.contains { !$0.text.isEmpty }) { pages[$0] }
    }

    public static func extract(originalSHA256: String, filename: String, totalPages: Int, hasText: Bool,
                               pageAt: (Int) throws -> ExtractedPage) throws -> DocumentInsights {
        var candidates: [String: Candidate] = [:]
        let indices = sampledIndices(count: totalPages)
        var truncated = indices.count < totalPages
        let samples = try indices.map { index in
            try Task.checkCancellation()
            let page = try pageAt(index)
            let sample = page.text.prefix(6_000)
            truncated = truncated || sample.endIndex != page.text.endIndex
            return (page.number, String(sample))
        }
        var repeatedLines: [String: Int] = [:]
        var repeatedEdges: [String: Int] = [:]
        for (_, sample) in samples {
            try Task.checkCancellation()
            let lines = Set(sample.split(whereSeparator: \.isNewline).map { normalize(String($0).trimmingCharacters(in: .whitespaces)) }.filter { $0.count >= 30 })
            for line in lines { repeatedLines[line, default: 0] += 1 }
            // A running header or footer sits at a page edge, is often short, and may carry the page number.
            let pageLines = sample.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if pageLines.count >= 3, let first = pageLines.first, let last = pageLines.last {
                let edges = Set([edgeForm(first), edgeForm(last)].filter { !$0.isEmpty })
                for edge in edges { repeatedEdges[edge, default: 0] += 1 }
            }
        }
        let rules = try wordRules(for: samples)
        let threshold = max(3, samples.count / 3)
        let boilerplate = Set(repeatedLines.filter { $0.value >= threshold }.map(\.key))
        let runningEdges = Set(repeatedEdges.filter { $0.value >= threshold }.map(\.key))
        let fileTitle = (filename as NSString).deletingPathExtension.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        try collect(String(fileTitle.prefix(500)), page: nil, rules: rules, candidates: &candidates)
        for (number, sample) in samples {
            try Task.checkCancellation()
            for line in sample.split(whereSeparator: \.isNewline) {
                let text = String(line)
                let normalized = normalize(text.trimmingCharacters(in: .whitespaces))
                guard !boilerplate.contains(normalized), !isBoilerplate(normalized),
                      !runningEdges.contains(edgeForm(text)) else { continue }
                try collect(text, page: number, rules: rules, candidates: &candidates)
            }
        }
        let ranked = candidates.values.compactMap { candidate -> KeywordEvidence? in
            guard var result = candidate.evidence,
                  candidate.pages.isEmpty || result.pageNumber != nil else { return nil }
            let words = result.term.split(separator: " ").count
            let named = canonicalLabels[result.term] != nil
            guard candidate.filename || candidate.count >= (words > 1 || named ? 2 : 3) else { return nil }
            // Opaque download names and edition labels are not subjects just because they are filenames.
            guard !candidate.pages.isEmpty || named || !hasText else { return nil }
            result.score = min(100, log(1 + Double(candidate.count)) * (words > 1 ? 2.4 : 1.4)
                + (candidate.filename ? 6 : 0) + min(Double(candidate.pages.count), 5) * 0.35 + (named ? 3 : 0))
            return result
        }.sorted { $0.score == $1.score ? $0.term < $1.term : $0.score > $1.score }
        var selected: [KeywordEvidence] = []
        for keyword in ranked {
            // Avoid presenting both "neural" and "neural networks" as separate suggestions.
            if canonicalLabels[keyword.term] == nil,
               selected.contains(where: { $0.term.split(separator: " ").contains(Substring(keyword.term)) }) { continue }
            selected.append(keyword)
            if selected.count == 40 { break }
        }
        return DocumentInsights(originalSHA256: originalSHA256, keywords: selected,
                                sampledPages: indices.count, totalPages: totalPages, textWasTruncated: truncated)
    }

    private static func sampledIndices(count: Int) -> [Int] {
        guard count > 64 else { return Array(0..<count) }
        // Keep the abstract/introduction, then cover the remaining document evenly, including its end.
        let opening = Array(0..<8)
        let rest = (0..<56).map { 8 + $0 * (count - 9) / 55 }
        return Array(Set(opening + rest)).sorted()
    }

    /// The function-word list with the most matches applies when it covers at least 5% of the sampled words
    /// with five or more different words, and outnumbers the English stop words. One repeated word is not
    /// enough: "door", "per", "par" or "com" alone can pass 5% of an English PDF. English PDFs keep the
    /// English rules, so words such as "die" and "pour" remain usable there.
    private static func wordRules(for samples: [(Int, String)]) throws -> WordRules {
        var total = 0
        var english = 0
        var matches = Array(repeating: 0, count: otherLanguageFunctionWords.count)
        var distinct = Array(repeating: Set<String>(), count: otherLanguageFunctionWords.count)
        for (_, sample) in samples {
            try Task.checkCancellation()
            for token in tokenize(sample) {
                total += 1
                if stopWords.contains(token.normalized) { english += 1 }
                for (index, words) in otherLanguageFunctionWords.enumerated() where words.contains(token.normalized) {
                    matches[index] += 1
                    distinct[index].insert(token.normalized)
                }
            }
        }
        guard let best = matches.indices.max(by: { matches[$0] < matches[$1] }),
              matches[best] > 0, matches[best] * 20 >= total,
              distinct[best].count >= 5, matches[best] > english else { return WordRules() }
        return WordRules(refused: otherLanguageFunctionWords[best], englishPlurals: false)
    }

    private static func collect(_ text: String, page: Int?, rules: WordRules, candidates: inout [String: Candidate]) throws {
        let tokens = tokenize(text)
        for index in tokens.indices {
            if index % 256 == 0 { try Task.checkCancellation() }
            var phrase = ""
            var needsSpacing = false
            for length in 1...min(3, tokens.count - index) {
                let slice = tokens[index..<(index + length)]
                // Even a rejected prefix can begin an alias such as "large language models".
                let word = tokens[index + length - 1].normalized
                if length > 1 { phrase.append(" ") }
                phrase.append(word)
                // The English transform collapses spaces and only changes words ending in s.
                needsSpacing = needsSpacing || word.isEmpty || word.utf8.contains(0x20)
                let adjust = rules.englishPlurals && (needsSpacing || phrase.hasSuffix("s"))
                let canonical = aliases[phrase] ?? (adjust ? normalizedPhrase(phrase) : phrase)
                let isKnown = canonicalLabels[canonical] != nil
                if length == 1 && genericSingleWords.contains(canonical) { continue }
                if ["processing system", "real world"].contains(canonical) { continue }
                if length > 1 && slice.last?.normalized == "pre" { continue }
                if !isKnown {
                    guard length <= 2, slice.allSatisfy({ useful($0.normalized) && !rules.refused.contains($0.normalized) }) else { continue }
                    if length == 1 && slice.first!.normalized.count < 4 { continue }
                }
                // Two-letter aliases such as ML/AI should not turn units or ordinary words into topics.
                if length == 1, ["ml", "ai"].contains(phrase), tokens[index].raw != phrase.uppercased() { continue }
                let first = tokens[index], last = tokens[index + length - 1]
                let sourceRange = first.range.lowerBound..<last.range.upperBound
                let between = text[sourceRange]
                guard !between.contains("\n"), !between.contains("."), !between.contains(":") else { continue }
                if candidates[canonical] == nil && candidates.count >= 20_000 { continue }
                guard !canonical.isEmpty, canonical.utf8.count <= DocumentInsights.maximumKeywordBytes else { continue }
                var item = candidates[canonical] ?? Candidate()
                item.count += 1
                item.filename = item.filename || page == nil
                if let page { item.pages.insert(page) }
                // A wide gap can make the whole match too long to quote. Keep its score
                // and let the next usable occurrence supply the first page evidence.
                if (item.evidence == nil || (page != nil && item.evidence?.pageNumber == nil)),
                   between.utf8.count <= DocumentInsights.maximumSnippetBytes {
                    let lower = text.index(first.range.lowerBound, offsetBy: -70, limitedBy: text.startIndex) ?? text.startIndex
                    let upper = text.index(last.range.upperBound, offsetBy: 110, limitedBy: text.endIndex) ?? text.endIndex
                    let context = text[lower..<upper]
                    let raw = String(between)
                    let snippet = context.utf8.count <= DocumentInsights.maximumSnippetBytes ? String(context) : raw
                    let label = canonicalLabels[canonical] ?? displayLabel(raw, normalized: canonical, englishPlurals: rules.englishPlurals)
                    let display = !label.isEmpty && label.utf8.count <= DocumentInsights.maximumKeywordBytes ? label : canonical
                    item.evidence = KeywordEvidence(term: canonical, label: display, score: 1, pageNumber: page,
                                                    snippet: snippet, source: page == nil ? "filename" : "text")
                }
                candidates[canonical] = item
            }
        }
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var start: String.Index?
        for index in text.indices {
            if text[index].isLetter {
                if start == nil { start = index }
            } else if let lower = start {
                let raw = String(text[lower..<index])
                tokens.append(Token(raw: raw, normalized: normalizedToken(raw), range: lower..<index)); start = nil
            }
        }
        if let start {
            let raw = String(text[start...])
            tokens.append(Token(raw: raw, normalized: normalizedToken(raw), range: start..<text.endIndex))
        }
        return tokens
    }
    private static func normalizedToken(_ word: String) -> String {
        // The tokenizer passes only letters. Keep raw spelling for acronym checks.
        if word.utf8.allSatisfy({ $0 < 128 }) { return word.lowercased() }
        return normalize(word)
    }
    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: SearchEngine.posixLocale).lowercased()
    }
    /// The digit-free, whitespace-collapsed form used to recognise a running header or footer.
    private static func edgeForm(_ line: String) -> String {
        normalize(line).filter { !$0.isNumber }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    private static func isBoilerplate(_ line: String) -> Bool {
        ["all rights reserved", "may not be copied", "editorial review", "copyright ©", "copyright (c)",
         "third-party content", "third party content", "restrictions require", "terms of use", "downloaded from", "https://", "http://"]
            .contains { line.contains($0) }
    }
    private static func normalizedPhrase(_ phrase: String) -> String {
        var words = phrase.split(separator: " ").map(String.init)
        guard let last = words.last else { return phrase }
        if last == "matrices" { words[words.count - 1] = "matrix" }
        else if last == "maps" { words[words.count - 1] = "map" }
        else if last.count > 5 && last.hasSuffix("ies") { words[words.count - 1] = String(last.dropLast(3)) + "y" }
        else if last.count > 4 && last.hasSuffix("s") && !["ss", "us", "is", "ics"].contains(where: last.hasSuffix) {
            words[words.count - 1] = String(last.dropLast())
        }
        return words.joined(separator: " ")
    }
    private static func useful(_ word: String) -> Bool {
        word.count >= 3 && word.count <= 32 && !stopWords.contains(word)
    }
    /// The words as the page spells them when they fold to the term: "Économie" for "economie", "Résumé"
    /// from "résumés". Otherwise the label is made from the term, as it is for "self-driving".
    private static func displayLabel(_ raw: String, normalized: String, englishPlurals: Bool) -> String {
        if raw.count <= 4 && raw == raw.uppercased() { return raw }
        let words = raw.split(separator: " ")
        if words.count > 1, words.allSatisfy({ $0.first?.isUppercase == true && String($0) != $0.uppercased() }) { return raw }
        // A ligature character ("ﬁ") is spelled out first, as it is in the term: "Filtres", not "FIltres".
        let lowered = raw.precomposedStringWithCompatibilityMapping.lowercased()
        let spelled = englishPlurals ? normalizedPhrase(lowered) : lowered
        let label = spelled.prefix(1).uppercased() + spelled.dropFirst()
        // `validate` refuses a label over 160 bytes, and stacked marks can pass that where the term does not.
        if label.utf8.count <= DocumentInsights.maximumKeywordBytes, normalize(spelled) == normalized { return label }
        return normalized.prefix(1).uppercased() + normalized.dropFirst()
    }
    private static let aliases = [
        "ml": "machine learning", "machine learning": "machine learning",
        "llm": "large language models", "llms": "large language models",
        "large language model": "large language models", "large language models": "large language models",
        "ai": "artificial intelligence", "artificial intelligence": "artificial intelligence",
        "neural network": "neural networks", "neural networks": "neural networks",
        "language model": "language models", "language models": "language models",
        "deep learning": "deep learning", "reinforcement learning": "reinforcement learning",
        "computer vision": "computer vision", "natural language processing": "natural language processing",
        "pre training": "pre training", "pre trained": "pre training",
        "fine tuning": "fine tuning", "retrieval augmented generation": "retrieval augmented generation",
        "leica": "leica", "photography": "photography"
    ]
    private static let canonicalLabels = [
        "machine learning": "Machine learning", "large language models": "LLMs",
        "artificial intelligence": "Artificial intelligence", "neural networks": "Neural networks",
        "language models": "Language models", "deep learning": "Deep learning",
        "reinforcement learning": "Reinforcement learning", "computer vision": "Computer vision",
        "natural language processing": "Natural language processing", "fine tuning": "Fine-tuning",
        "pre training": "Pre-training",
        "retrieval augmented generation": "Retrieval-augmented generation", "leica": "Leica", "photography": "Photography"
    ]
    private static let genericSingleWords: Set<String> = ["task", "user", "system", "tool", "human", "world", "performance", "content", "process", "problem", "question"]
    private static let stopWords = Set("""
    a about above across after again against ours analysis insight insights untitled saved note early late updated revised version edition all almost along already also although always am among an and another any anyone anything are around as at away back be because become been before being below between beyond both but by can cannot could day did different do does doing done down during each either else enough especially even ever every everyone everything example few first for former from further get gets given gives giving go good got had has have having he her here hers herself him himself his how however i if important in include included includes including into is it its itself just keep kind last later least less let like likely little made main make many may me might more most much must my name near need neither never new next no nor not nothing now of off often old on once one only or other others otherwise our out over own part per perhaps place please rather really result results same say second see seem several shall she should show shown shows since so some someone something sometimes still such take than that the their them themselves then there therefore these they thing things this those though through throughout thus time to together too toward two under until up upon us use used useful uses using usually very via want was way we well were what whatever when where whether which while who whole whom whose why will with within without would year years yet you your yours abstract acknowledgments acknowledgement author authors article available chapter chapters citation cited copyright corresponding doi download edition editor editors email figure figures fig http https introduction isbn issn journal license manuscript online org page pages paper papers preprint press proceedings published publisher publishing references reserved rights section sections table tables text university volume www et al vol https arxiv appendix supplementary conclusion conclusions discussion respectively study studies research approach approaches method methods based using present proposed provides provide work works data model models learning language large information number following can also etal
    """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// Function words of German, French, Spanish, Italian, Portuguese and Dutch, in normalized form.
    /// Common English words ("in", "on", "also", "come") are left out. Some list words are still English words
    /// ("door", "per", "par", "com", "die"), which is why `wordRules` asks for more than one repeated word.
    private static let otherLanguageFunctionWords: [Set<String>] = [
        // German
        """
        der die das den dem des ein eine einer eines einem einen und oder aber dass fur von vom zum zur mit auf aus bei nach
        ist sind wird werden wurde wurden nicht auch als wie sie wir ihr ich sich uns noch nur um uber unter durch gegen ohne
        bis kann konnen muss mussen soll sollen dieser diese dieses diesem diesen jeder jede jedes sein seine seiner seinen
        ihre ihren ihrer hat haben wenn ob zu im es er dies sowie bzw du dich dir dein deine deinen deiner damit bist
        """,
        // French
        """
        le la les un une des du de ou que qui dans pour par sur avec sans sous vous nous ils elles est sont au aux ce cet
        cette ces son sa ses leur leurs mais donc pas plus ne se en il elle votre vos notre nos aussi entre comme tout tous
        toute toutes dont lors afin etre avoir peut doit ainsi qu
        """,
        // Spanish
        """
        el la los las un una unos unas del de que en es por para con sobre entre como pero mas su sus lo se le les este
        esta estos estas ese esa eso son fue ser han ha muy tambien cuando donde porque sino hasta desde segun usted
        ustedes nos
        """,
        // Italian
        """
        il lo la gli le un una uno di del della dello dei degli delle alla allo agli alle da dal dalla dai dalle con su
        per tra fra che non anche piu sono essere questo questa questi queste quello quella suo sua suoi sue loro dell
        nell sull dall se si ne sulla sullo sulle sui nella nello nelle nei
        """,
        // Portuguese
        """
        os um uma uns umas de da dos das em na nos nas que para por com sem sobre entre como mas mais seu sua seus suas ao
        aos pelo pela pelos pelas este esta estes estas esse essa isso isto nao sao ser foi tem ou muito tambem quando
        onde porque ate voce voces deste desta destes destas neste nesta
        """,
        // Dutch
        """
        de het een en van die dat voor met zijn niet aan ook als maar bij naar door deze dit wordt worden werd kan zal hun
        wij zij uit tot onder tussen omdat wanneer waar wat hoe welke moet kunnen heeft hebben geen uw op te om ze er
        """
    ].map { Set($0.split(whereSeparator: \.isWhitespace).map(String.init)) }
}

public struct InsightDocument: Sendable {
    public var id: UUID
    public var insights: DocumentInsights
    public init(id: UUID, insights: DocumentInsights) { self.id = id; self.insights = insights }
}
public struct SmartCollection: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var members: [UUID: KeywordEvidence]
}
public struct RelatedDocument: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var sharedKeywords: [String]
    public var evidence: KeywordEvidence
    public var score: Double
}
/// Complete topic memberships and compact postings; no related-document pairs are precomputed.
public struct LibraryOrganization: Sendable {
    public let collections: [SmartCollection]
    fileprivate let keywords: [UUID: [KeywordEvidence]]
    fileprivate let postings: [String: [(UUID, KeywordEvidence)]]
    fileprivate let documentCount: Int

    /// Rank only the requested document. Work is proportional to its eligible postings.
    public func relatedDocuments(to documentID: UUID) throws -> RelatedDocumentRanking {
        try Task.checkCancellation()
        var candidateVisits = 0
        var scores: [UUID: Double] = [:]
        var matches: [UUID: [KeywordEvidence]] = [:]
        for keyword in keywords[documentID] ?? [] {
            guard let entries = postings[keyword.term], entries.count > 1 else { continue }
            if documentCount >= 3 && Double(entries.count) / Double(documentCount) > 0.85 { continue }
            let rarity = log(1 + Double(documentCount) / Double(entries.count))
            for (id, evidence) in entries where id != documentID {
                try Task.checkCancellation()
                candidateVisits += 1
                scores[id, default: 0] += rarity * min(keyword.score, evidence.score)
                matches[id, default: []].append(evidence)
            }
        }
        // Multiple matches always qualify. With one match there is no evidence
        // ordering to resolve, so we can select the six winners before sorting quotes.
        var winners: [(id: UUID, score: Double)] = []
        for (id, score) in scores {
            try Task.checkCancellation()
            guard let entries = matches[id], let only = entries.first,
                  entries.count >= 2 || (only.score >= 9 && only.term.split(separator: " ").count >= 2) else { continue }
            let position = winners.firstIndex { score == $0.score ? id < $0.id : score > $0.score } ?? winners.count
            guard position < 6 else { continue }
            winners.insert((id, score), at: position)
            if winners.count > 6 { winners.removeLast() }
        }
        let related = winners.compactMap { id, score -> RelatedDocument? in
            guard let evidence = matches[id]?.sorted(by: {
                if ($0.pageNumber != nil) != ($1.pageNumber != nil) { return $0.pageNumber != nil }
                return $0.score == $1.score ? $0.term < $1.term : $0.score > $1.score
            }), let first = evidence.first else { return nil }
            return RelatedDocument(id: id, sharedKeywords: evidence.prefix(3).map(\.label), evidence: first, score: score)
        }
        return RelatedDocumentRanking(documents: related, candidateVisits: candidateVisits)
    }
}

public struct RelatedDocumentRanking: Sendable {
    public let documents: [RelatedDocument]
    /// Actual candidate contributions accumulated, useful for verifying bounded on-demand work.
    public let candidateVisits: Int
}

/// Operates only on compact profiles. It never reopens originals or decodes the text corpus.
public enum LibraryOrganizer {
    public static func organize(_ documents: [InsightDocument]) throws -> LibraryOrganization {
        var postings: [String: [(UUID, KeywordEvidence)]] = [:]
        var keywords: [UUID: [KeywordEvidence]] = [:]
        for document in documents {
            try Task.checkCancellation()
            let eligible = document.insights.keywords.prefix(24).filter { $0.score >= 4.5 }
            keywords[document.id] = eligible
            for keyword in eligible {
                postings[keyword.term, default: []].append((document.id, keyword))
            }
        }
        let count = max(documents.count, 1)
        let topics = try postings.compactMap { term, entries -> (topic: SmartCollection, weight: Double)? in
            try Task.checkCancellation()
            guard entries.count >= 2 else { return nil }
            // Generic vocabulary shared by almost everything is poor organization.
            if count >= 3 && Double(entries.count) / Double(count) > 0.85 { return nil }
            let ordered = entries.sorted { $0.0 < $1.0 }
            // Sum in document order. Dictionary iteration can round equal scores
            // differently, changing which overlapping topic wins a tie.
            var members: [UUID: KeywordEvidence] = [:]
            var total = 0.0
            for (id, evidence) in ordered where members[id] == nil {
                members[id] = evidence
                total += evidence.score
            }
            let topic = SmartCollection(id: term, name: ordered[0].1.label, members: members)
            let average = total / Double(members.count)
            let weight = log(1 + Double(members.count)) * average * (term.contains(" ") ? 1.2 : 1)
            return (topic, weight)
        }.sorted { left, right in
            left.weight == right.weight ? left.topic.id < right.topic.id : left.weight > right.weight
        }
        // Keep overlapping topics, but collapse near-identical groupings with redundant labels.
        var selected: [SmartCollection] = []
        for (topic, _) in topics {
            try Task.checkCancellation()
            let redundant = selected.contains { previous in
                guard topic.id.contains(previous.id) || previous.id.contains(topic.id) else { return false }
                let (smaller, larger) = topic.members.count <= previous.members.count
                    ? (topic.members, previous.members) : (previous.members, topic.members)
                var shared = 0
                for id in smaller.keys where larger.index(forKey: id) != nil { shared += 1 }
                let unionCount = larger.count + (smaller.count - shared)
                return Double(shared) / Double(unionCount) >= 0.9
            }
            if !redundant { selected.append(topic) }
            if selected.count == 24 { break }
        }
        try Task.checkCancellation()
        return LibraryOrganization(collections: selected, keywords: keywords, postings: postings, documentCount: count)
    }
}
