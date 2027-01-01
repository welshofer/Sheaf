import Foundation
import Testing
@testable import SheafCore

private let insightDigest = String(repeating: "a", count: 64)

@Test func keywordEvidenceKeepsUsablePagesWhenOnePassageExceedsByteLimits() throws {
    let wide = "machine" + String(repeating: " ", count: 2_500) + "learning"
    let marks = "A" + String(repeating: "\u{301}", count: 1_200)
    let longTerm = String(repeating: "漢", count: 32)
    let pair = longTerm + " " + longTerm
    let garden = "Orchid" + String(repeating: " ", count: 180) + "Garden"
    let pages = [ExtractedPage(number: 1, text: wide),
                 ExtractedPage(number: 2, text: "ML and Leica Leica Leica " + marks),
                 ExtractedPage(number: 3, text: [pair, pair, garden, "Orchid Garden"].joined(separator: "\n"))]
    let info = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Machine-learning.pdf", pages: pages)
    try info.validate(originalSHA256: insightDigest, pages: pages)
    let learning = info.keywords.first { $0.term == "machine learning" }
    #expect(learning?.pageNumber == 2)
    #expect(learning?.snippet == "ML")
    #expect(info.keywords.contains { $0.term == "leica" && $0.pageNumber == 2 })
    #expect(info.keywords.contains { $0.term == "orchid garden" && $0.snippet == garden })
    #expect(!info.keywords.contains { $0.term == pair })
    let ordinary = [ExtractedPage(number: 1, text: "machine learning")] + pages.dropFirst()
    let reference = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Machine-learning.pdf", pages: ordinary)
    #expect(learning?.score == reference.keywords.first { $0.term == "machine learning" }?.score)
}

@Test func overlappingTopicsWithIdenticalFractionalScoresUseTheTermTieBreak() throws {
    let documents = try (0..<60).map { n -> InsightDocument in
        let id = try #require(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n)))
        let score = 6.35 + log(1.0 + Double(n % 8 + 1)) * 1.4
        let words = ["oak", "oaks"].map { term in
            KeywordEvidence(term: term, label: "\(term) \(n)", score: score, pageNumber: 1,
                            snippet: "oak and oaks", source: "text")
        }
        return InsightDocument(id: id, insights: DocumentInsights(originalSHA256: insightDigest,
            keywords: n < 48 ? words : [], sampledPages: 1, totalPages: 1))
    }
    for input in [documents, Array(documents.reversed())] {
        let topics = try LibraryOrganizer.organize(input).collections
        #expect(topics.map(\.id) == ["oak"])
        #expect(topics.first?.name == "oak 0")
        #expect(topics.first?.members.count == 48)
    }
}

@Test func topicOverlapIncludesTheNinetyPercentBoundaryAndRequiresRelatedNames() throws {
    for shift in [1, 2] {
        let documents = (0..<25).map { n -> InsightDocument in
            var terms = n < 19 ? ["oak", "sun"] : []
            if n >= shift && n < shift + 19 { terms.append("oaks") }
            let words = terms.map {
                KeywordEvidence(term: $0, label: $0, score: 10, pageNumber: 1, snippet: $0, source: "text")
            }
            return InsightDocument(id: UUID(), insights: DocumentInsights(originalSHA256: insightDigest,
                keywords: words, sampledPages: 1, totalPages: 1))
        }
        // Eighteen shared members out of twenty, then seventeen out of twenty-one.
        let expected = shift == 1 ? ["oak", "sun"] : ["oak", "oaks", "sun"]
        let topics = try LibraryOrganizer.organize(documents).collections
        #expect(topics.map(\.id) == expected)
        #expect(topics.allSatisfy { $0.members.count == 19 })
        #expect(try LibraryOrganizer.organize(documents.reversed()).collections == topics)
    }
}

@Test func relatedRankingChecksEligibilityBeforeChoosingSixWinners() throws {
    let single = KeywordEvidence(term: "water", label: "Water", score: 100, pageNumber: 1, snippet: "water", source: "text")
    let phrase = KeywordEvidence(term: "river delta", label: "River delta", score: 9, pageNumber: 2,
                                 snippet: "river delta", source: "text")
    let documents = (0..<15).map { n -> InsightDocument in
        let terms = n == 0 ? [single, phrase] : (n < 8 ? [single] : [phrase])
        return InsightDocument(id: UUID(), insights: DocumentInsights(originalSHA256: insightDigest,
            keywords: terms, sampledPages: 2, totalPages: 2))
    }
    let ranking = try LibraryOrganizer.organize(documents).relatedDocuments(to: documents[0].id)
    let expected = documents[8...].map(\.id).sorted { $0.uuidString < $1.uuidString }
    #expect(ranking.candidateVisits == 14)
    #expect(ranking.documents.map(\.id) == Array(expected.prefix(6)))
    #expect(ranking.documents.allSatisfy { $0.evidence == phrase })
}

@Test func keywordPhrasesKeepFilteredPrefixesAndPluralEndings() throws {
    let line = "Large language models. Valley maps. Orchard berries. Neural networks. Natural language processing."
    let pages = (1...2).map { ExtractedPage(number: $0, text: line) }
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Guide.pdf", pages: pages)
    try result.validate(originalSHA256: insightDigest, pages: pages)
    let terms = Set(result.keywords.map(\.term))
    for term in ["large language models", "valley map", "orchard berry", "neural networks", "natural language processing"] {
        #expect(terms.contains(term))
    }
    #expect(result.keywords.allSatisfy { $0.pageNumber == 1 && line.contains($0.snippet) })
}

@Test func keywordTokensKeepAcronymCaseAndAccentsAtWordBoundaries() throws {
    let page = ExtractedPage(number: 1, text: "ML. Café. café. Cafe\u{301}. ML")
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Guide.pdf", pages: [page])
    try result.validate(originalSHA256: insightDigest, pages: [page])
    #expect(result.keywords.contains { $0.term == "machine learning" && $0.pageNumber == 1 })
    #expect(result.keywords.contains { $0.term == "cafe" && $0.label == "Café" && $0.snippet == page.text })
    let lowercase = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Guide.pdf",
                                                  pages: [.init(number: 1, text: "ml. ml. ml")])
    #expect(!lowercase.keywords.contains { $0.term == "machine learning" })
}

@Test func extractsGroundedKeywordsAndUnifiesAcronyms() throws {
    let pages = [ExtractedPage(number: 1, text: "Machine learning supports this workflow. ML and LLMs are useful. Large language models improve document retrieval. Leica photography uses careful lighting. Leica photography rewards practice.")]
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Machine-learning-Leica.pdf", pages: pages)
    #expect(result.keywords.contains { $0.term == "machine learning" })
    #expect(result.keywords.filter { $0.term == "large language models" }.count == 1)
    #expect(result.keywords.contains { $0.label == "Leica" && $0.pageNumber == 1 })
    #expect(!result.keywords.contains { ["the", "and", "page", "document"].contains($0.term) })
    try result.validate(originalSHA256: insightDigest, pages: pages)
    for keyword in result.keywords where keyword.pageNumber != nil {
        #expect(pages[0].text.contains(keyword.snippet))
    }
}

@Test func keywordSamplingStopsAtTheGraphemeLimitAndObservesCancellation() async throws {
    let prefix = String(repeating: " ", count: 5_999) + "🧑‍🌾"
    for suffix in ["", "e\u{301}"] {
        let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Guide.pdf",
                                                   pages: [.init(number: 1, text: prefix + suffix)])
        #expect(result.textWasTruncated == !suffix.isEmpty)
    }
    let task = Task { () throws -> Int in
        var reads = 0
        do {
            _ = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Guide.pdf",
                                             totalPages: 128, hasText: true) { index in
                reads += 1
                if index == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                return ExtractedPage(number: index + 1, text: "Leica")
            }
            Issue.record("Cancelled keyword sampling completed")
        } catch is CancellationError { }
        return reads
    }
    let reads = try await task.value
    #expect(reads == 1)
}

@Test func intelligenceSamplesLongDocumentsAndRetainsLateEvidence() throws {
    let pages = (1...1_000).map { number in
        ExtractedPage(number: number, text: number == 1_000 ? "Leica Leica Leica photography photography photography" : "Ordinary content without a recurring subject.")
    }
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "fixture.pdf", pages: pages)
    #expect(result.sampledPages == 64)
    #expect(result.textWasTruncated)
    #expect(result.keywords.contains { $0.term == "leica" && $0.pageNumber == 1_000 })
    #expect(result.keywords.count <= 40)
    try result.validate(originalSHA256: insightDigest, pages: pages)
}

@Test func smartCollectionsOverlapAndConnectionsExplainTheirEvidence() throws {
    let texts = [
        "Machine learning and LLMs. Machine learning and LLMs improve retrieval. Leica photography. Leica photography.",
        "Large language models use machine learning. Large language models use machine learning.",
        "Leica photography with portrait lighting. Leica photography with portrait lighting.",
        "Gardening compost planting. Gardening compost planting."
    ]
    let documents = try texts.enumerated().map { index, text in
        InsightDocument(id: UUID(), insights: try KeywordExtractor.extract(originalSHA256: insightDigest,
            filename: "fixture-\(index).txt", pages: [.init(number: 1, text: text)]))
    }
    let result = try LibraryOrganizer.organize(documents)
    #expect(result.collections.contains { $0.id == "machine learning" && $0.members.count == 2 })
    #expect(result.collections.contains { $0.id == "leica" && $0.members.count == 2 })
    let related = try result.relatedDocuments(to: documents[0].id).documents
    #expect(related.contains { $0.id == documents[1].id && $0.evidence.pageNumber == 1 })
    #expect(related.contains { $0.id == documents[2].id })
    #expect(!related.contains { $0.id == documents[3].id || $0.id == documents[0].id })
    #expect(try LibraryOrganizer.organize(documents.reversed()).collections.map(\.id) == result.collections.map(\.id))
    let withoutTrashed = try LibraryOrganizer.organize(Array(documents.dropFirst()))
    for document in documents.dropFirst() {
        #expect(try withoutTrashed.relatedDocuments(to: document.id).documents.allSatisfy { $0.id != documents[0].id })
    }
}

@Test func insightsRejectInventedEvidenceAndSurviveIndexRoundTrip() throws {
    let pages = [ExtractedPage(number: 1, text: "Leica photography. Leica photography.")]
    let insights = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Leica.pdf", pages: pages)
    let artifact = DerivedIndex(originalSHA256: insightDigest, originalByteCount: 42, kind: .pdf,
                                pages: pages, requiresReview: false, notice: nil, insights: insights)
    try artifact.validate()
    let decoded = try PropertyListDecoder().decode(DerivedIndex.self, from: PropertyListEncoder().encode(artifact))
    #expect(decoded.insights == insights)
    var bad = insights
    bad.keywords[0].snippet = "Invented passage"
    #expect(throws: (any Error).self) { try bad.validate(originalSHA256: insightDigest, pages: pages) }
    #expect(throws: (any Error).self) { try insights.validate(originalSHA256: String(repeating: "b", count: 64), pages: pages) }
    let old = DerivedIndex(originalSHA256: insightDigest, originalByteCount: 42, kind: .pdf,
                           pages: pages, requiresReview: false, notice: nil)
    #expect(try PropertyListDecoder().decode(DerivedIndex.self, from: PropertyListEncoder().encode(old)).insights == nil)
}

@Test func emptyTextAndUnitsDoNotInventTopics() throws {
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "0001.pdf",
                                              pages: [.init(number: 1, text: "Add 20 ml and 30 ml and 40 ml.")])
    #expect(!result.keywords.contains { $0.term == "machine learning" })
    let empty = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "1234.jpg", pages: [])
    #expect(empty.keywords.isEmpty)
    #expect(try LibraryOrganizer.organize([]).collections.isEmpty)
}

@Test func repeatedPublisherBoilerplateDoesNotBecomeACollection() throws {
    let pages = (1...12).map { number in
        ExtractedPage(number: number, text: "Copyright notice. This material may not be copied or scanned.\nEditorial review has suppressed third-party content.\nLeica photography and portrait lighting. Leica photography and portrait lighting.\nSection \(number)")
    }
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "Leica-photography.pdf", pages: pages)
    #expect(!result.keywords.contains { $0.term.contains("copied") || $0.term.contains("editorial") || $0.term.contains("party") })
    #expect(result.keywords.contains { $0.term == "leica" })
    try result.validate(originalSHA256: insightDigest, pages: pages)
}

@Test func runningHeadersAndFootersAreNotKeywords() throws {
    let subjects = ["lenses", "lighting", "portraits", "film", "framing", "exposure",
                    "street scenes", "landscapes", "rangefinders", "printing", "focus", "travel"]
    let pages = (1...12).map { number in
        ExtractedPage(number: number, text: "BASH(1) BASH(1)\nPage \(number) covers Leica photography and \(subjects[number - 1]).\nGNU Bash-3.1-beta1 2005 Aug 27 \(number)")
    }
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "notes.pdf", pages: pages)
    #expect(!result.keywords.contains { ["bash bash", "beta aug", "gnu bash"].contains($0.term) })
    #expect(result.keywords.contains { $0.term == "leica" })
    try result.validate(originalSHA256: insightDigest, pages: pages)
}

// Only a first or last line that repeats is a header or footer. Here "Leica" is only in the first
// lines and "Portrait lighting" only in the last lines, and both lines differ on every page.
@Test func firstAndLastLinesThatDoNotRepeatStayKeywords() throws {
    let subjects = ["lenses", "lighting", "portraits", "film", "framing", "exposure",
                    "street scenes", "landscapes", "rangefinders", "printing", "focus", "travel"]
    let pages = (1...12).map { number in
        ExtractedPage(number: number, text: "Leica photography opens with \(subjects[number - 1]) here.\nFiller sentence number \(number) sits between.\nPortrait lighting closes after \(subjects[12 - number]) there.")
    }
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "notes.pdf", pages: pages)
    let terms = result.keywords.map(\.term)
    #expect(terms.contains("leica"), "The first lines were not read: \(terms)")
    #expect(terms.contains("portrait lighting"), "The last lines were not read: \(terms)")
    try result.validate(originalSHA256: insightDigest, pages: pages)
}

@Test func functionWordsOfOtherLanguagesAreNotKeywords() throws {
    let german = [
        "Die Stadtbibliothek öffnet für die Leser der Stadt jeden Morgen um neun Uhr.",
        "Im Lesesaal der Bibliothek finden die Leser Zeitungen und Bücher von der Stadt.",
        "Die Leser können Bücher für die Ferien ausleihen, oder sie bleiben im Lesesaal.",
        "Der Katalog der Bibliothek zeigt, dass die Leser auch Filme und Karten finden.",
        "Für die Kinder der Stadt gibt es von der Bibliothek eine eigene Ecke mit Bilderbüchern.",
        "Die Stadtbibliothek dankt den Lesern der Stadt, dass sie die Bücher pünktlich zurückbringen."
    ]
    let french = [
        "La bibliothèque de la ville ouvre pour les lecteurs chaque matin, et vous pouvez emprunter les livres.",
        "Les livres et les cartes de la bibliothèque sont prêtés pour les familles que vous connaissez.",
        "Vous trouvez les cartes de lecteur à l'accueil de la bibliothèque, par la porte principale.",
        "Les lecteurs disent que les livres anciens sont rangés par thème pour les cartes et les plans.",
        "Pour les enfants, la bibliothèque prépare les livres illustrés que vous pouvez lire sur place.",
        "Vous rendez les livres et les cartes par la boîte de retour de la bibliothèque."
    ]
    let functionWords: Set<Substring> = ["der", "die", "und", "oder", "dass", "fur", "von", "les", "que", "vous", "pour", "par"]
    for (filename, sentences) in [("Stadtbibliothek.pdf", german), ("Bibliotheque.pdf", french)] {
        let pages = sentences.enumerated().map { ExtractedPage(number: $0.offset + 1, text: $0.element) }
        let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: filename, pages: pages)
        let shown = AutomaticTags.select(from: result)
        #expect(!shown.isEmpty, "\(filename) shows no keywords")
        let offending = shown.filter { $0.term.split(separator: " ").contains(where: functionWords.contains) }
        #expect(offending.isEmpty, "\(filename): \(offending.map(\.label))")
        try result.validate(originalSHA256: insightDigest, pages: pages)
    }

    // The English plural rules are skipped for these PDFs: "livres" is not cut to "livre".
    let frenchTerms = try keywordTerms(filename: "Bibliotheque.pdf", sentences: french)
    #expect(frenchTerms.isSuperset(of: ["livres", "cartes"]), "Bibliotheque.pdf has \(frenchTerms.sorted())")
    #expect(frenchTerms.isDisjoint(with: ["livre", "carte"]), "Bibliotheque.pdf has \(frenchTerms.sorted())")

    // Informal pronouns and prepositions joined to an article are function words too.
    let informalGerman = [
        "Dein Leseausweis gilt für die Bibliothek deiner Stadt, und du erklärst dich damit einverstanden.",
        "Solange du damit einverstanden bist, leiht dir die Bibliothek Bücher für vier Wochen.",
        "Wenn du nicht damit einverstanden bist, melde dich an der Theke und gib deinen Leseausweis zurück.",
        "Deine Bücher und dein Leseausweis gehören zusammen, ohne deinen Leseausweis leiht dir die Bibliothek nichts.",
        "Die Bibliothek deiner Stadt schreibt dir, wenn deine Bücher fällig sind oder dein Leseausweis abläuft.",
        "Bist du umgezogen, dann melde dich an der Theke, damit dein Leseausweis gültig bleibt."
    ]
    let italian = [
        "Le informazioni sulla tessera della biblioteca si trovano nella sala di lettura.",
        "Nella sala di lettura i lettori trovano i giornali sullo scaffale, e sulla tessera è scritto il numero del lettore.",
        "I libri nelle sale della biblioteca sono ordinati per autore, e sui libri si trova un timbro.",
        "Nei giorni di festa la biblioteca è chiusa, ma nelle sale si può studiare fino alle sei, come è scritto sulle porte.",
        "Le note sui libri antichi sono raccolte nello studio, e le riviste restano sullo scaffale.",
        "Nei giorni di pioggia i lettori leggono nello studio, e gli orari sono scritti sulle porte."
    ]
    let portuguese = [
        "Os leitores desta biblioteca recebem um cartão, e o uso deste cartão é pessoal.",
        "Nesta sala os leitores encontram os jornais, e neste balcão pedem os livros.",
        "As regras desta biblioteca estão no verso deste cartão e na porta destas salas.",
        "Os livros pedidos neste balcão são lidos nesta sala, e a lista destes livros fica na entrada.",
        "Quem perde o cartão avisa a equipa desta biblioteca, que anula o uso deste cartão.",
        "A limpeza destas salas é feita à noite, e a arrumação destes livros é feita de manhã."
    ]
    let joinedWords: [(filename: String, sentences: [String], words: Set<Substring>)] = [
        ("Leseausweis.pdf", informalGerman, ["du", "dich", "dir", "dein", "deine", "deinen", "deiner", "damit", "bist"]),
        ("Biblioteca comunale.pdf", italian, ["sulla", "sullo", "sulle", "sui", "nella", "nello", "nelle", "nei"]),
        ("Biblioteca municipal.pdf", portuguese, ["deste", "desta", "destes", "destas", "neste", "nesta"])
    ]
    for fixture in joinedWords {
        let terms = try keywordTerms(filename: fixture.filename, sentences: fixture.sentences)
        #expect(!terms.isEmpty, "\(fixture.filename) has no keywords")
        let offending = terms.filter { $0.split(separator: " ").contains(where: fixture.words.contains) }.sorted()
        #expect(offending.isEmpty, "\(fixture.filename): \(offending)")
    }

    // English PDFs keep the English rules. In all but the last, the words of one list add up to 5% or
    // more of the text; in the last they stay below 5%, and that alone keeps the English rules.
    let englishControls: [(filename: String, sentences: [String], kept: Set<String>, unfolded: Set<String>)] = [
        // "door" is Dutch for "through": one repeated word in ordinary English prose.
        ("Garage door guide.pdf", [
            "Fitting a garage door starts with the frame. Check that the door frame is square before the door goes in.",
            "Hang the garage door on three hinges. The hinges carry the weight of the door, so use long screws.",
            "A garage door that sticks usually has loose hinges. Tighten the hinges and close the door again.",
            "Oil the hinges of the garage door every spring, and wipe the door seal with a dry cloth.",
            "If the door drops at the handle side, pack the lower hinges until the door sits level in the frame.",
            "Paint the garage door after the hinges are set, and leave the door open until the paint is dry."
        ], ["garage door", "hinge"], ["hinges"]),
        // "per" is Italian for "for": a price list has few other words.
        ("Boat hire prices.pdf", [
            "Boat hire prices for the summer: rowing boats 12 per hour, 40 per day.",
            "Boat hire prices for the winter: rowing boats 9 per hour, 30 per day.",
            "Canoes 8 per hour, 25 per day, 90 per week. Life jackets 2 per day.",
            "Motor boats 30 per hour, 110 per day. Fuel 3 per litre.",
            "Fishing rods 5 per day. Bait 4 per tub. Canoes for groups 6 per person per hour.",
            "Deposit 50 per boat. Late return 10 per hour."
        ], ["hire price", "rowing boat"], ["hire prices", "rowing boats"]),
        // "par" is French for "by": here it is the subject of the PDF.
        ("Par file notes.pdf", [
            "A par file holds a program and its modules. Build the par file with the packer.",
            "Unpack a par file to see the modules. Each par file lists its modules in a manifest.",
            "The loader reads the par file, then finds the modules by name.",
            "Sign a par file before sharing. Signed par files can be checked by the loader.",
            "Old par files stay readable. The packer writes one par file for each program.",
            "To update modules, rebuild the par file and replace the old one."
        ], ["par file", "module"], ["modules"]),
        // "com" is Portuguese for "with". A list of addresses has no English function words to outnumber
        // it, so only the count of different list words (one) keeps the English rules.
        ("Committee contacts.pdf", [
            "Hall committee contacts: Ann Field, chair, ann@example.com; Raj Patel, treasurer, raj@example.com",
            "Garden committee contacts: Lena Moss, secretary, lena@example.com; Tom Reed, tom@example.com",
            "Youth club leaders: Sara Lund, sara@example.com; Omar Haddad, omar@example.com",
            "Youth club leaders, Friday group: Nina Voss, nina@example.com; Paul Marsh, paul@example.com",
            "Hall bookings: Iris Cole, iris@example.com; Ben Hart, ben@example.com",
            "Hall caretaker: Joe Flint, joe@example.com; Mia Stone, cleaner, mia@example.com"
        ], ["committee contact", "club leader"], ["committee contacts", "club leaders"]),
        // Six different Dutch list words (de, van, met, die, door, en) in English prose: only the English
        // function words, which outnumber them, keep the English rules.
        ("Commando diary.pdf", [
            "Sergeant de Wet met the farmers at the door of the church, and the commandos rode out en route to the river.",
            "The van der Merwe brothers met the scouts by the barn door; they would rather die than give up the farm.",
            "At the river the commandos of de Wet met a column, and the van Wyk scouts saw two riders die.",
            "The scouts of van Wyk left word at the door of each farm that de Wet would cross the river at night.",
            "Many would die of fever in the camps, and van der Merwe met the doctor at the hospital door.",
            "After the war de Wet went back to the farm, where the old door still showed the marks of the commandos."
        ], ["door", "commando"], ["commandos"]),
        // Five different French list words (de, au, pour, sous, du) and no English function words, but
        // under 5% of the text: "pour" stays usable.
        ("Kitchen shop stock.pdf", [
            "Aisle 1: copper saucepans, steel woks, roasting trays, cake tins, pain de mie tins, bread knives, pastry brushes, wire whisks, rolling pins, flour sifters",
            "Aisle 2: cafe au lait bowls, soup bowls, egg cups, milk jugs, pour spouts, tea strainers, coffee grinders, sugar tongs, butter dishes, honey pots",
            "Aisle 3: sous vide bags, freezer boxes, jam jars, spice racks, oil cans, pour spouts, salt mills, pepper mills, storage tubs, bottle brushes",
            "Aisle 4: soup du jour boards, menu holders, chalk pens, wine coolers, bottle openers, cork screws, ice buckets, drink trays, cocktail shakers",
            "Aisle 5: chopping boards, carving forks, soup ladles, flour sieves, steel colanders, cheese graters, potato peelers, kitchen scales, oven gloves, cotton aprons",
            "Aisle 6: lunch boxes, picnic baskets, steel flasks, linen napkins, beeswax candles, cork mats, cloth napkins, tea towels, dish racks, peg bags"
        ], ["pour spout"], ["pour spouts"])
    ]
    for control in englishControls {
        let terms = try keywordTerms(filename: control.filename, sentences: control.sentences)
        #expect(control.kept.isSubset(of: terms),
                "\(control.filename) lost \(control.kept.subtracting(terms).sorted()); it has \(terms.sorted())")
        #expect(control.unfolded.isDisjoint(with: terms),
                "\(control.filename) kept the plural \(control.unfolded.intersection(terms).sorted())")
    }
}

private func keywordTerms(filename: String, sentences: [String]) throws -> Set<String> {
    let pages = sentences.enumerated().map { ExtractedPage(number: $0.offset + 1, text: $0.element) }
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: filename, pages: pages)
    try result.validate(originalSHA256: insightDigest, pages: pages)
    return Set(result.keywords.map(\.term))
}

// The label is what Details shows for a suggested keyword, what names an automatic collection and what
// "Add as tag" copies into the user's tags. It keeps the page's accents; the term stays folded.
@Test func keywordLabelsKeepThePDFsAccents() throws {
    let french = try keywordLabels(sentences: [
        "L'économie de la ville dépend du port et des marchés pour les habitants.",
        "Les marchés et le port font vivre l'économie de la ville que vous connaissez.",
        "Pour les habitants, l'économie du port est une affaire de marchés et de pêche."
    ])
    #expect(french["economie"] == "Économie")
    let swedish = try keywordLabels(sentences: [
        "Göteborg ligger vid havet och har en stor hamn.",
        "Från Göteborg går färjor till Danmark varje dag.",
        "Hamnen i Göteborg är den största i Norden."
    ])
    #expect(swedish["goteborg"] == "Göteborg")
    let german = try keywordLabels(sentences: [
        "Die Straße führt durch das Dorf und endet am Fluss.",
        "Auf der Straße spielen die Kinder nach der Schule.",
        "Der Markt an der Straße öffnet jeden Morgen."
    ])
    #expect(german["strasse"] == "Straße")
    let greek = try keywordLabels(sentences: [
        "Η οικονομία της χώρας μεγαλώνει κάθε χρόνο.",
        "Η οικονομία στηρίζεται στον τουρισμό και στη ναυτιλία.",
        "Οι εφημερίδες γράφουν για την οικονομία κάθε μέρα."
    ])
    #expect(greek["οικονομια"] == "Οικονομία")

    // The English plural rule is applied to the page's spelling too, and a known name keeps its own label.
    let english = try keywordLabels(sentences: [
        "Strong résumés mention the naïve estimator and the Leica project.",
        "Recruiters skim résumés for the naïve estimator and for Leica experience.",
        "Most résumés explain the naïve estimator before the Leica results."
    ])
    #expect(english["resume"] == "Résumé")
    #expect(english["naive estimator"] == "Naïve estimator")
    #expect(english["leica"] == "Leica")

    // A hyphen is not in the term, so the page's spelling does not fold to it: the label is made from the term.
    let hyphenated = try keywordLabels(sentences: [
        "A self-driving shuttle crosses the campus.",
        "The self-driving shuttle stops at the library.",
        "Students ride the self-driving shuttle home."
    ])
    #expect(hyphenated["self driving"] == "Self driving")

    // Ligature characters, which some PDFs carry for "fi" and "ffi", are spelled out as they are in the term.
    let ligatures = try keywordLabels(sentences: [
        "Les ﬁltres mesurent l'eﬃcacité de la pompe pour les ateliers de la ville.",
        "Vous changez les ﬁltres quand l'eﬃcacité de la pompe baisse dans les ateliers.",
        "Pour les ateliers, l'eﬃcacité est notée sur les ﬁltres par la ville."
    ])
    #expect(ligatures["efficacite"] == "Efficacité")
    #expect(ligatures["filtres"] == "Filtres")

    // A spelling that stacks marks past the 160 bytes a saved label may have gives way to the term,
    // so the PDF keeps its suggestions.
    let stacked = "infrastructure".map { "\($0)\u{301}\u{302}\u{303}\u{304}\u{306}\u{307}\u{308}" }.joined()
    #expect(stacked.utf8.count > 160)
    let overlong = try keywordLabels(sentences: (1...3).map { "Page \($0): the \(stacked) is here." })
    #expect(overlong["infrastructure"] == "Infrastructure")

    // What the user already decided stays decided. A rejected keyword is saved by its term, which is the
    // same as before, and a tag added under the old spelling is kept as the user's own.
    let pages = (1...3).map { ExtractedPage(number: $0, text: "L'économie du port fait vivre la ville, page \($0).") }
    let insights = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "economie.pdf", pages: pages)
    try insights.validate(originalSHA256: insightDigest, pages: pages)
    #expect(AutomaticTags.select(from: insights).contains { $0.term == "economie" && $0.label == "Économie" })
    #expect(!AutomaticTags.select(from: insights, dismissed: ["economie"]).contains { $0.term == "economie" })
    #expect(TagNormalizer.normalize(["Economie", "Économie"]) == ["Economie", "Économie"])
}

private func keywordLabels(sentences: [String]) throws -> [String: String] {
    let pages = sentences.enumerated().map { ExtractedPage(number: $0.offset + 1, text: $0.element) }
    let result = try KeywordExtractor.extract(originalSHA256: insightDigest, filename: "notes.pdf", pages: pages)
    try result.validate(originalSHA256: insightDigest, pages: pages)
    return Dictionary(result.keywords.map { ($0.term, $0.label) }, uniquingKeysWith: { first, _ in first })
}

@Test func relatedRankingPreservesLegacyOutputWithoutAllPairsWork() throws {
    let documents = try relatedRankingFixture()
    let reference = try legacyOrganization(documents)
    let prepared = try LibraryOrganizer.organize(documents)
    #expect(prepared.collections == reference.collections)
    #expect(prepared.collections.first { $0.id == "common topic" }?.members.count == 80)
    #expect(prepared.collections.first { $0.id == "boundary topic" }?.members.count == 85)
    #expect(!prepared.collections.contains { $0.id == "generic topic" })
    let selected = try prepared.relatedDocuments(to: documents[0].id)
    #expect(selected.documents.count == 6)
    #expect(selected.candidateVisits == 79 + 79 + 84)
    #expect(reference.candidateVisits > selected.candidateVisits * 80)
    #expect(selected.documents.map(\.id) == Array(documents[1...6].map(\.id)))
    #expect(selected.documents.allSatisfy { $0.evidence.pageNumber == 7 && $0.evidence.source == "text" })
    let reordered = try LibraryOrganizer.organize(documents.reversed())
    for document in documents {
        let result = try prepared.relatedDocuments(to: document.id).documents
        #expect(result == reference.connections[document.id])
        #expect(try reordered.relatedDocuments(to: document.id).documents == result)
    }
    #expect(try prepared.relatedDocuments(to: UUID()).candidateVisits == 0)
    #expect(try prepared.relatedDocuments(to: UUID()).documents.isEmpty)
}

@Test func relatedRankingObservesCancellation() async throws {
    let prepared = try LibraryOrganizer.organize(relatedRankingFixture())
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try prepared.relatedDocuments(to: UUID())
    }
    do {
        _ = try await task.value
        Issue.record("Cancelled related ranking completed")
    } catch is CancellationError { }
}

private func relatedRankingFixture() throws -> [InsightDocument] {
    try (0..<100).map { index in
        let id = try #require(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index)))
        func evidence(_ term: String, _ score: Double, page: Int?) -> KeywordEvidence {
            KeywordEvidence(term: term, label: term.capitalized, score: score, pageNumber: page,
                            snippet: "Synthetic evidence \(index): \(term)", source: page == nil ? "filename" : "text")
        }
        var keywords: [KeywordEvidence] = []
        if index < 80 {
            keywords += [evidence("common topic", 12, page: nil), evidence("shared subject", 10, page: 7)]
        }
        if index < 85 { keywords.append(evidence("boundary topic", 5, page: 2)) }
        if index < 86 { keywords.append(evidence("generic topic", 20, page: 1)) }
        keywords += [evidence("unique \(index)", 15, page: 3), evidence("weak topic", 4, page: 4)]
        return InsightDocument(id: id, insights: DocumentInsights(originalSHA256: insightDigest,
            keywords: keywords, sampledPages: 7, totalPages: 7))
    }
}

// Frozen eager organizer from baseline ff0ec71. This independent parity oracle keeps the
// established topic grouping, scoring, tie breaks and evidence selection under test.
private enum LegacyOrganizationOracle {
    static func organize(_ documents: [InsightDocument]) throws -> (collections: [SmartCollection], connections: [UUID: [RelatedDocument]], candidateVisits: Int) {
        var postings: [String: [(UUID, KeywordEvidence)]] = [:]
        for document in documents {
            try Task.checkCancellation()
            for keyword in document.insights.keywords.prefix(24) where keyword.score >= 4.5 {
                postings[keyword.term, default: []].append((document.id, keyword))
            }
        }
        let count = max(documents.count, 1)
        var topics = postings.compactMap { term, entries -> SmartCollection? in
            guard entries.count >= 2 else { return nil }
            // Generic vocabulary shared by almost everything is poor organization.
            if count >= 3 && Double(entries.count) / Double(count) > 0.85 { return nil }
            let ordered = entries.sorted { $0.0.uuidString < $1.0.uuidString }
            return SmartCollection(id: term, name: ordered[0].1.label,
                                   members: Dictionary(ordered, uniquingKeysWith: { first, _ in first }))
        }.sorted { left, right in
            let a = topicWeight(left), b = topicWeight(right)
            return a == b ? left.id < right.id : a > b
        }
        // Keep overlapping topics, but collapse near-identical groupings with redundant labels.
        var selected: [SmartCollection] = []
        for topic in topics {
            let members = Set(topic.members.keys)
            let redundant = selected.contains { previous in
                let other = Set(previous.members.keys)
                let overlap = Double(members.intersection(other).count) / Double(members.union(other).count)
                return overlap >= 0.9 && (topic.id.contains(previous.id) || previous.id.contains(topic.id))
            }
            if !redundant { selected.append(topic) }
            if selected.count == 24 { break }
        }
        topics = selected
        var candidateVisits = 0
        var connections: [UUID: [RelatedDocument]] = [:]
        for document in documents {
            try Task.checkCancellation()
            var scores: [UUID: Double] = [:]
            var matches: [UUID: [KeywordEvidence]] = [:]
            for keyword in document.insights.keywords.prefix(24) where keyword.score >= 4.5 {
                guard let entries = postings[keyword.term], entries.count > 1 else { continue }
                if count >= 3 && Double(entries.count) / Double(count) > 0.85 { continue }
                let rarity = log(1 + Double(count) / Double(entries.count))
                for (id, evidence) in entries where id != document.id {
                    candidateVisits += 1
                    scores[id, default: 0] += rarity * min(keyword.score, evidence.score)
                    matches[id, default: []].append(evidence)
                }
            }
            let related = scores.compactMap { id, score -> RelatedDocument? in
                guard let evidence = matches[id]?.sorted(by: {
                    if ($0.pageNumber != nil) != ($1.pageNumber != nil) { return $0.pageNumber != nil }
                    return $0.score == $1.score ? $0.term < $1.term : $0.score > $1.score
                }),
                      let first = evidence.first,
                      evidence.count >= 2 || (first.score >= 9 && first.term.split(separator: " ").count >= 2) else { return nil }
                return RelatedDocument(id: id, sharedKeywords: Array(evidence.prefix(3).map(\.label)), evidence: first, score: score)
            }.sorted { $0.score == $1.score ? $0.id.uuidString < $1.id.uuidString : $0.score > $1.score }
            connections[document.id] = Array(related.prefix(6))
        }
        return (topics, connections, candidateVisits)
    }
    private static func topicWeight(_ topic: SmartCollection) -> Double {
        let average = topic.members.values.reduce(0) { $0 + $1.score } / Double(topic.members.count)
        return log(1 + Double(topic.members.count)) * average * (topic.id.contains(" ") ? 1.2 : 1)
    }
}

private func legacyOrganization(_ documents: [InsightDocument]) throws
    -> (collections: [SmartCollection], connections: [UUID: [RelatedDocument]], candidateVisits: Int) {
    try LegacyOrganizationOracle.organize(documents)
}
