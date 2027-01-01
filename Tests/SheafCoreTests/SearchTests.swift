import Foundation
import Testing
@testable import SheafCore

private func item(title: String = "Service receipt", context: String = "", tags: [String] = [],
                  kind: DocumentKind = .pdf, pages: [ExtractedPage] = [],
                  date: Date = Date(timeIntervalSince1970: 0)) -> SearchDocument {
    SearchDocument(id: UUID(), title: title, context: context, tags: tags, kind: kind, pages: pages, capturedAt: date)
}

@Test func renamedItemsRemainSearchableByOriginalFilenameAndSavedURL() {
    var renamed = item(title: "My camera guide", pages: [.init(number: 17, text: "Warranty details")])
    renamed.originalFilename = "Leica-Q3-Manuál.pdf"
    let hit = SearchEngine.search("leica manual warranty", in: [renamed]).first
    #expect(hit?.id == renamed.id)
    #expect(hit?.pageNumber == 17)
    #expect(hit?.reason.contains("original filename") == true)
    var link = item(title: "Read later", kind: .bookmark)
    link.sourceURL = "https://example.org/Camera%20Repair"
    #expect(SearchEngine.search("example camera repair", in: [link]).first?.reason == "Matched saved URL")
    #expect(SearchEngine.search("#camera", in: [link]).isEmpty)
}

@Test func normalizedSearchFieldsKeepSpacingAndUnicodeRules() {
    let printable = String((32...126).map { Character(UnicodeScalar($0)!) })
    #expect(SearchEngine.normalize(printable) == printable.lowercased())
    #expect(SearchEngine.normalize("  Map   AA-2.PDF ") == " map aa-2.pdf ")
    #expect(SearchEngine.normalize(" Blue Sky ") == " blue sky ")
    #expect(SearchEngine.normalize("PDF\t\r\nFile") == "pdf file")
    #expect(SearchEngine.normalize("learn-\ning Café") == "learning cafe")
    #expect(SearchEngine.normalize("A\0B–Ｃ") == "a\0b-c")
}

@Test func searchFallbackKeepsWholeNotesAndHonorsPageEvidence() {
    let prefix = String(repeating: "x", count: 219) + "👩🏽‍🚀"
    var paper = item(title: "Guide", context: prefix + "ending", tags: ["keep"],
                     pages: [.init(number: 7, text: "Flight information")])
    paper.sourceURL = "https://example.org/orbit"
    for query in ["guide", "#keep", "orbit", ""] {
        #expect(SearchEngine.search(query, in: [paper]).first?.excerpt == prefix)
    }
    let page = SearchEngine.search("flight", in: [paper]).first
    #expect(page?.excerpt == "Flight information")
    #expect(page?.pageNumber == 7)
    #expect(SearchEngine.search("flight absent", in: [paper]).isEmpty)
    paper.context = ""
    #expect(SearchEngine.search("orbit", in: [paper]).first?.excerpt.contains("orbit") == true)
}

@Test func inlineHyphensPreserveLaterLineBreaksAndSourceOffsets() {
    let prefix = "📘 AB-123\n- entries and well\u{2010}known items\n"
    #expect(SearchEngine.joiningLineEndHyphensWithOffsets(prefix) == nil)
    for split in ["-\t\u{A0}\r\n  ", "\u{2010} \u{85}", "-\u{2029}", "\u{AD}"] {
        let page = prefix + "learn" + split + "ing"
        let copy = SearchEngine.joiningLineEndHyphensWithOffsets(page)
        #expect(copy?.joined == prefix + "learning")
        #expect(copy?.offsets.last == page.utf16.count - 1)
        #expect(copy?.offsets[prefix.utf16.count + 5] == prefix.utf16.count + 5 + split.utf16.count)
    }
}

@Test func singleTagKeepsPersonalAttributionAndAutomaticEvidence() {
    var paper = item(tags: ["CAFÉ", "map"])
    paper.automaticTags = ["cafe", "orchard"]
    paper.automaticTagEvidence = [.init(term: "café", label: "Coffee", score: 5, pageNumber: 7,
                                       snippet: "Evidence", source: "text")]
    let hit = SearchEngine.search("#cafe", in: [paper]).first
    #expect(hit?.reason == "Matched tags")
    #expect(hit?.pageNumber == 7)
    #expect(hit?.excerpt == "Evidence")
    #expect(SearchEngine.search("#cafe orchard", in: [paper]).first?.score == 5)
    paper.tags = []
    #expect(SearchQuery("#cafe").matchesMetadata(paper))
    #expect(!SearchQuery("#cafe #map").matchesMetadata(paper))
    #expect(SearchEngine.search("#cafe", in: [paper]).first?.sheafReason == "Matched suggested keywords")
}

@Test func retrievesWordsFromPersonalContext() {
    let document = item(context: "Service for the Leica before our trip")
    let hits = SearchEngine.search("Leica trip", in: [document])
    #expect(hits.first?.id == document.id)
    #expect(hits.first?.reason == "Matched your context")
}

@Test func searchReasonsUseSheafWords() {
    // PDFs as the library hands them to search: the file name beside the title, the user's notes
    // in `context`, and each suggested keyword with the page it came from.
    func pdf(_ title: String, filename: String, notes: String = "", tags: [String] = [],
             keywords: [KeywordEvidence] = [], pages: [ExtractedPage] = []) -> SearchDocument {
        var document = item(title: title, context: notes, tags: tags, pages: pages)
        document.originalFilename = filename
        document.automaticTagEvidence = keywords
        document.automaticTags = keywords.flatMap { [$0.term, $0.label] }
        return document
    }
    // A title nobody edited follows the file name.
    let named = pdf("Tax return 2025", filename: "Tax return 2025.pdf")
    let noted = pdf("Household", filename: "scan-0001.pdf", notes: "Ask the accountant about this one")
    let suggested = pdf("Garden", filename: "scan-0002.pdf", keywords: [
        KeywordEvidence(term: "compost", label: "Compost", score: 9, pageNumber: 3, snippet: "Turn the compost weekly.", source: "text"),
    ])
    let printed = pdf("Seed guide", filename: "scan-0003.pdf", pages: [
        .init(number: 1, text: "Contents"),
        .init(number: 7, text: "Plant zucchini after the last frost."),
    ])
    let tagged = pdf("Hardware store", filename: "scan-0004.pdf", tags: ["Receipts"])
    let library = [named, noted, suggested, printed, tagged]

    // What matched, in the words `reason` has always used and in the words Sheaf shows.
    let expected: [(query: String, id: UUID, reason: String, sheafReason: String, page: Int?)] = [
        ("accountant", noted.id, "Matched your context", "Matched notes", nil),
        ("tax", named.id, "Matched original filename, title", "Matched file name, title", nil),
        ("compost", suggested.id, "Matched automatic tags", "Matched suggested keywords", 3),
        ("zucchini", printed.id, "Matched document text", "Matched text", 7),
        ("receipts", tagged.id, "Matched tags", "Matched tags", nil),
        // A filter alone names the same fields.
        ("#compost", suggested.id, "Matched automatic tags", "Matched suggested keywords", 3),
        ("#receipts", tagged.id, "Matched tags", "Matched tags", nil),
    ]
    for sample in expected {
        let hits = SearchEngine.search(sample.query, in: library)
        #expect(hits.map(\.id) == [sample.id], "\(sample.query)")
        #expect(hits.first?.sheafReason == sample.sheafReason, "\(sample.query)")
        #expect(hits.first?.reason == sample.reason, "\(sample.query)")
        #expect(hits.first?.pageNumber == sample.page, "\(sample.query)")
    }

    // Several fields at once: each is renamed, and the words shown are in alphabetical order.
    let everything = pdf("Zucchini bread", filename: "scan-0005.pdf", notes: "Zucchini from the garden",
                         pages: [.init(number: 2, text: "Grate the zucchini.")])
    let several = SearchEngine.search("zucchini", in: [everything]).first
    #expect(several?.reason == "Matched document text, title, your context")
    #expect(several?.sheafReason == "Matched notes, text, title")
    #expect(several?.pageNumber == 2)

    // No word of Gather's is left in what Sheaf shows, whichever fields matched.
    let all = pdf("Composting", filename: "compost.pdf", notes: "compost", tags: ["Compost heap"], keywords: [
        KeywordEvidence(term: "compost", label: "Compost", score: 9, pageNumber: 4, snippet: "Turn the compost weekly.", source: "text"),
    ], pages: [.init(number: 4, text: "Turn the compost weekly.")])
    let every = SearchEngine.search("compost", in: [all]).first
    #expect(every?.reason == "Matched automatic tags, document text, original filename, tags, title, your context")
    #expect(every?.sheafReason == "Matched file name, notes, suggested keywords, tags, text, title")

    // A word Sheaf already uses stays as it is, and with no matched field both say the kind.
    var link = item(title: "Read later", kind: .bookmark)
    link.sourceURL = "https://example.org/Camera%20Repair"
    let saved = SearchEngine.search("example", in: [link]).first
    #expect(saved?.reason == "Matched saved URL")
    #expect(saved?.sheafReason == "Matched saved URL")
    for query in ["", "type:pdf"] {
        let browsed = SearchEngine.search(query, in: library)
        #expect(browsed.count == library.count, "\(query)")
        #expect(browsed.allSatisfy { $0.reason == "PDF" && $0.sheafReason == "PDF" }, "\(query)")
    }
}

@Test func identifiesTheSourcePage() {
    let document = item(pages: [ExtractedPage(number: 7, text: "Heat pump installation proposal")])
    let hits = SearchEngine.search("heat pump", in: [document])
    #expect(hits.first?.pageNumber == 7)
    #expect(hits.first?.excerpt.contains("Heat pump") == true)
}

@Test func verifiedPageMatchesLoadOnlyTheExcerptThatWillBeShown() {
    let first = ExtractedPage(number: 2, text: "An early chapter on apples.")
    let later = ExtractedPage(number: 9, text: "A chapter on orchards.")
    let body = item(pages: [first, later, .init(number: 11, text: "Other orchards")])
    let note = item(context: "My apples", pages: [later])
    let rejected = item(pages: [later])
    var keyword = item(pages: [first, later])
    keyword.automaticTags = ["orchards"]
    keyword.automaticTagEvidence = [.init(term: "orchards", label: "Orchards", score: 5, pageNumber: 7,
                                         snippet: "Recommended orchards", source: "text")]
    let documents = [body, note, rejected, keyword]
    var reads: [Int] = []
    let query = "orchards apples orchards"
    let hits = SearchEngine.search(SearchQuery(query), in: documents, firstPages: { document in
        var matches = ["orchards": (number: later.number, source: later)]
        if document.id == body.id || document.id == keyword.id {
            matches["apples"] = (first.number, first)
        }
        return matches
    }, pageText: { page in
        reads.append(page.number)
        return page.text
    })
    #expect(reads == [9])
    #expect(hits.map(\.id) == [keyword.id, note.id, body.id])
    #expect(hits.map(\.score) == [19, 15, 9])
    #expect(hits.map(\.pageNumber) == [7, 9, 9])
    #expect(hits.map(\.excerpt) == ["Recommended orchards", "My apples", later.text])
    let reference = SearchEngine.search(query, in: documents)
    #expect(reference.map(\.id) == hits.map(\.id))
    #expect(reference.map(\.pageNumber) == hits.map(\.pageNumber))
    #expect(reference.map(\.excerpt) == hits.map(\.excerpt))
    #expect(reference.map(\.reason) == hits.map(\.reason))
    #expect(reference.map(\.score) == hits.map(\.score))
}

@Test func quotedPhraseMustStayTogether() {
    let match = item(context: "Keep the final quote")
    let other = item(context: "Final inspection; preliminary quote")
    let hits = SearchEngine.search("\"final quote\"", in: [match, other])
    #expect(hits.map(\.id) == [match.id])
}

@Test func quotedOperatorsRemainLiteralButQuotedTagsRemainFilters() {
    let literal = item(title: "Literal type:pdf and #camera", kind: .text)
    let filtered = item(title: "Other", tags: ["camera", "machine learning"], kind: .pdf)
    #expect(SearchEngine.search("\"type:pdf\"", in: [literal, filtered]).map(\.id) == [literal.id])
    #expect(SearchEngine.search("\"#camera\"", in: [literal, filtered]).map(\.id) == [literal.id])
    #expect(SearchEngine.search("#\"machine learning\"", in: [literal, filtered]).map(\.id) == [filtered.id])
    #expect(SearchQuery("\"type:pdf\" #\"machine learning\"").terms == ["type:pdf"])
    #expect(SearchQuery("type:pdf \"#camera\"").types == ["pdf"])
    #expect(SearchQuery("\"#camera\"").tags.isEmpty)
}

@Test func tagsAreExactFilters() {
    let match = item(tags: ["Home"])
    let other = item(tags: ["Homework"])
    #expect(SearchEngine.search("#home", in: [match, other]).map(\.id) == [match.id])
}

@Test func typeAndTagFiltersCombine() {
    let match = item(tags: ["Photography"], kind: .pdf)
    let image = item(tags: ["Photography"], kind: .image)
    let unrelated = item(kind: .pdf)
    #expect(SearchEngine.search("#photography type:pdf", in: [image, match, unrelated]).map(\.id) == [match.id])
}

@Test func supportsCaseAndAccents() {
    let document = item(title: "Café receipt", context: "Lunch in Zürich")
    #expect(SearchEngine.search("CAFE zurich", in: [document]).count == 1)
}

@Test func doesNotInventPartialMatches() {
    #expect(SearchEngine.search("camera warranty", in: [item(title: "Camera receipt")]).isEmpty)
}

@Test func titleMatchesRankAboveBodyMatches() {
    let title = item(title: "Leica invoice")
    let body = item(title: "Other invoice", pages: [ExtractedPage(number: 1, text: "Leica")])
    #expect(SearchEngine.search("Leica", in: [body, title]).first?.id == title.id)
}

@Test func emptyQuerySortsByCaptureDate() {
    let older = item(date: Date(timeIntervalSince1970: 1))
    let newer = item(date: Date(timeIntervalSince1970: 2))
    #expect(SearchEngine.search("", in: [older, newer]).map(\.id) == [newer.id, older.id])
}

@Test func encodedPageSnapshotsPreserveSearchEvidence() throws {
    let pages = [ExtractedPage(number: 137, text: "Camera repair in Zürich")]
    let document = SearchDocument(id: UUID(), title: "Invoice", context: "", tags: ["travel"], kind: .pdf,
                                  encodedPages: try JSONEncoder().encode(pages), capturedAt: .now)
    #expect(SearchEngine.search("repair zurich", in: [document]).first?.pageNumber == 137)
    #expect(SearchEngine.search("#travel type:pdf", in: [document]).count == 1)
    #expect(SearchEngine.search("", in: [document]).first?.score == 0)
}

@Test func browsingAndMetadataFiltersDoNotRequireDocumentText() {
    #expect(!SearchEngine.needsDocumentText(""))
    #expect(!SearchEngine.needsDocumentText("  "))
    #expect(!SearchEngine.needsDocumentText("#travel type:pdf"))
    #expect(SearchEngine.needsDocumentText("#travel camera"))
    #expect(SearchEngine.needsDocumentText("\"camera repair\""))
}

@Test @MainActor func cancelledSearchReturnsNoResults() async {
    // This actor cannot start the child until after cancellation is set.
    let search = Task { SearchEngine.search("camera", in: [item(title: "Camera")]) }
    search.cancel()
    #expect(await search.value.isEmpty)
}

@Test func deduplicatesTagsWithoutLosingDisplayCase() {
    #expect(TagNormalizer.normalize([" Photography ", "#photography", "", "#Service", "##"]) == ["Photography", "Service"])
}

@Test func longTagPrefixesKeepTheFirstSpellingAndWholeHashCharacters() {
    let prefix = String(repeating: "# \t#\r\n#\u{A0}", count: 4_096)
    #expect(TagNormalizer.normalize([prefix, prefix + "Café#  ", "café#", "Cafe#"]) == ["Café#", "Cafe#"])
    #expect(TagNormalizer.normalize(["##️⃣", "# #\u{301}", "# \u{301}abc"]) == ["#️⃣", "#\u{301}", "\u{301}abc"])
}

@Test func tagsKeepAHashAnywhereButTheirStart() {
    // Only the '#'s at a tag's start, the mark a search puts before a tag, are dropped.
    #expect(TagNormalizer.normalize(["C#", "#F#", "##", " #Service "]) == ["C#", "F#", "Service"])
    // Spaces among those marks do not keep one: a tag never starts with '#'.
    #expect(TagNormalizer.normalize(["# #Service", "# ##", " # "]) == ["Service"])
    // "C" and "C#" are two tags, and "c#" is "C#" again, spelled as it was first.
    #expect(TagNormalizer.normalize(["C", "C#", "c#"]) == ["C", "C#"])
    // A PDF tagged C# is found by #C#, which keeps the '#' after the C, and not by #C.
    let sharp = item(tags: TagNormalizer.normalize(["C#"]))
    let plain = item(tags: TagNormalizer.normalize(["C"]))
    #expect(SearchEngine.search("#C#", in: [sharp, plain]).map(\.id) == [sharp.id])
    #expect(SearchEngine.search("#C", in: [sharp, plain]).map(\.id) == [plain.id])
}

@Test(arguments: ["https://example.com/path?q=one", "http://example.org", " https://example.com "])
func acceptsWebLinks(_ value: String) {
    #expect(WebAddress.parse(value) != nil)
}

@Test(arguments: ["javascript:alert(1)", "file:///etc/passwd", "https://", "https://name:password@example.com", "not a URL"])
func rejectsNonWebAndCredentialLinks(_ value: String) {
    #expect(WebAddress.parse(value) == nil)
}

@Test(arguments: ["", " \n\t", "https://example.org/reference", " HTTP://example.org ", "https://example.org/a%20page"])
func emptyAndAcceptedLinksHaveNoValidationMessage(_ value: String) {
    #expect(WebAddress.validationMessage(for: value) == nil)
}

@Test(arguments: [
    ("example.org", "Start the web address with https:// or http://."),
    ("ftp://example.org", "Start the web address with https:// or http://."),
    ("https://", "Add a website name after the scheme, such as https://example.org."),
    ("https:///path", "Add a website name after the scheme, such as https://example.org."),
    ("https://example.org/a page", "Remove spaces or line breaks from the web address."),
    ("https://example.org/\npath", "Remove spaces or line breaks from the web address."),
    ("https://name:secret@example.org", "Remove the username or password from the web address."),
    ("https://name@example.org", "Remove the username or password from the web address."),
    ("https://[invalid", "Enter a complete web address, such as https://example.org.")
])
func invalidLinksExplainHowToCorrectTheAddress(_ example: (String, String)) {
    #expect(WebAddress.parse(example.0) == nil)
    #expect(WebAddress.validationMessage(for: example.0) == example.1)
}

@Test func intakeEnvelopeRoundTrips() throws {
    let original = IntakeEnvelope(context: "Kitchen", filenames: ["0-Quote.pdf", "1-Photo.heic"])
    let decoded = try JSONDecoder().decode(IntakeEnvelope.self, from: JSONEncoder().encode(original))
    #expect(decoded.id == original.id)
    #expect(try decoded.validatedFilenames() == original.filenames)
}

@Test(arguments: ["../secret.pdf", "/private.pdf", "folder/file.pdf", "folder\\file.pdf", "..", ".pending", ""])
func rejectsEscapingIntakePaths(_ filename: String) {
    let envelope = IntakeEnvelope(context: "", filenames: [filename])
    #expect(throws: IntakeEnvelope.IntakeError.self) { try envelope.validatedFilenames() }
}

@Test func boundsIntakeMetadataAndRejectsDuplicatePaths() throws {
    for filenames in [["same.txt", "same.txt"], ["Photo.txt", "photo.txt"], ["café.txt", "cafe\u{301}.txt"]] {
        #expect(throws: IntakeEnvelope.IntakeError.duplicateFilename) {
            try IntakeEnvelope(context: "", filenames: filenames).validatedFilenames()
        }
    }
    #expect(throws: IntakeEnvelope.IntakeError.attachmentCount) {
        try IntakeEnvelope(context: "", filenames: (0...100).map { "\($0).txt" }).validatedFilenames()
    }
    #expect(throws: IntakeEnvelope.IntakeError.contextTooLong) {
        try IntakeEnvelope(context: String(repeating: "🐈", count: 8_193), filenames: ["a.txt"]).validatedFilenames()
    }
    #expect(try IntakeEnvelope(context: String(repeating: "x", count: 32_768), filenames: (0..<100).map { "\($0).txt" }).validatedFilenames().count == 100)
    for name in ["bad\0.txt", "bad\n.txt", "manifest.json", String(repeating: "x", count: 256)] {
        #expect(throws: IntakeEnvelope.IntakeError.invalidFilename) {
            try IntakeEnvelope(context: "", filenames: [name]).validatedFilenames()
        }
    }
}

@Test func intakeFilenamesKeepJoinersAndRefuseOtherFormatCharacters() throws {
    // A Persian word needs its zero-width non-joiner, and an emoji sequence its joiners.
    let joined = ["0-گزارش\u{200C}ها.pdf", "1-Trip 👩\u{200D}👩\u{200D}👧.pdf"]
    #expect(try IntakeEnvelope(context: "", filenames: joined).validatedFilenames() == joined)
    // Direction marks, embedding, override and isolate controls, and every other
    // control or format character, are still refused.
    let refused: [Unicode.Scalar] = ["\u{200E}", "\u{200F}", "\u{061C}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}",
                                     "\u{202E}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", "\u{200B}", "\u{FEFF}",
                                     "\u{00AD}", "\u{E0001}", "\u{7F}", "\u{85}"]
    for scalar in refused {
        #expect(throws: IntakeEnvelope.IntakeError.invalidFilename) {
            try IntakeEnvelope(context: "", filenames: ["0-Report\(scalar)2026.pdf"]).validatedFilenames()
        }
    }
}

@Test func attachmentFilenamesAreOnesTheManifestAccepts() throws {
    // Joiners stay; separators and every other control or format character go.
    #expect(IntakeEnvelope.attachmentFilename(index: 0, stem: "گزارش\u{200C}ها", pathExtension: "pdf") == "0-گزارش\u{200C}ها.pdf")
    #expect(IntakeEnvelope.attachmentFilename(index: 1, stem: "Trip 👩\u{200D}👩\u{200D}👧", pathExtension: "pdf")
            == "1-Trip 👩\u{200D}👩\u{200D}👧.pdf")
    #expect(IntakeEnvelope.attachmentFilename(index: 2, stem: "\u{2067}דוח\u{200F}\u{2069} \u{202E}20/26\\\0\n\u{FEFF}",
                                              pathExtension: "pdf") == "2-דוח 2026.pdf")
    // A long stem loses whole Characters from its end until the name fits in 255
    // bytes. The 83rd of these 120 CJK Characters carries a variation selector, so
    // a cut by bytes or scalars would keep its ideograph and split it.
    let cjk = String(repeating: "漢", count: 82) + "葛\u{E0100}" + String(repeating: "字", count: 37)
    let cut = IntakeEnvelope.attachmentFilename(index: 2, stem: cjk, pathExtension: "pdf")
    #expect(cut == "2-" + String(cjk.prefix(82)) + ".pdf")
    #expect(cut.utf8.count == 252)
    // A longer prefix and extension leave less room for the stem.
    let ascii = IntakeEnvelope.attachmentFilename(index: 99, stem: String(repeating: "x", count: 300), pathExtension: "jpeg")
    #expect(ascii == "99-" + String(repeating: "x", count: 247) + ".jpeg")
    // Every name it makes is one the manifest accepts.
    let stems = ["Report", "", "\u{202E}", cjk, String(repeating: "👩\u{200D}👩\u{200D}👧", count: 40),
                 String(repeating: "e\u{301}", count: 200), "../" + String(repeating: "/", count: 300)]
    for (index, stem) in stems.enumerated() {
        let name = IntakeEnvelope.attachmentFilename(index: index, stem: stem, pathExtension: "pdf")
        #expect(try IntakeEnvelope(context: "", filenames: [name]).validatedFilenames() == [name])
        #expect(name.utf8.count <= IntakeEnvelope.maximumFilenameBytes)
    }
    // An extension too long for any name keeps nothing of the stem, and the
    // manifest refuses the name rather than accepting one over 255 bytes.
    let long = IntakeEnvelope.attachmentFilename(index: 0, stem: "Report", pathExtension: String(repeating: "x", count: 260))
    #expect(long == "0-." + String(repeating: "x", count: 260))
    #expect(throws: IntakeEnvelope.IntakeError.invalidFilename) {
        try IntakeEnvelope(context: "", filenames: [long]).validatedFilenames()
    }
}

@Test func intakeEnvelopeCarriesSkippedCount() throws {
    let older = Data(#"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","createdAt":0,"context":"Kitchen","filenames":["0-Quote.pdf"]}"#.utf8)
    let decodedOlder = try JSONDecoder().decode(IntakeEnvelope.self, from: older)
    #expect(decodedOlder.skippedAttachments == nil)
    #expect(try decodedOlder.validatedFilenames() == ["0-Quote.pdf"])
    #expect(try !String(decoding: JSONEncoder().encode(decodedOlder), as: UTF8.self).contains("skippedAttachments"))

    let original = IntakeEnvelope(context: "Kitchen", filenames: ["0-Quote.pdf", "2-Photo.heic"], skippedAttachments: 3)
    let decoded = try JSONDecoder().decode(IntakeEnvelope.self, from: JSONEncoder().encode(original))
    #expect(decoded.id == original.id)
    #expect(decoded.skippedAttachments == 3)
    #expect(try decoded.validatedFilenames() == original.filenames)
}

@Test func intakeEnvelopeCarriesOversizedCount() throws {
    let older = Data(#"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","createdAt":0,"context":"Kitchen","filenames":["0-Quote.pdf"],"skippedAttachments":2}"#.utf8)
    let decodedOlder = try JSONDecoder().decode(IntakeEnvelope.self, from: older)
    #expect(decodedOlder.oversizedAttachments == nil)
    #expect(decodedOlder.skippedAttachments == 2)
    #expect(try decodedOlder.validatedFilenames() == ["0-Quote.pdf"])
    #expect(try !String(decoding: JSONEncoder().encode(decodedOlder), as: UTF8.self).contains("oversizedAttachments"))

    let original = IntakeEnvelope(context: "Kitchen", filenames: ["0-Quote.pdf", "1-Atlas.pdf"], oversizedAttachments: 1)
    let decoded = try JSONDecoder().decode(IntakeEnvelope.self, from: JSONEncoder().encode(original))
    #expect(decoded.id == original.id)
    #expect(decoded.oversizedAttachments == 1)
    #expect(decoded.skippedAttachments == nil)
    #expect(try decoded.validatedFilenames() == original.filenames)
}

@Test func captureDateFiltersUseLocalDaysAcrossDaylightSaving() throws {
    let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let parsed = SearchQuery("after:2026-03-08 before:2026-03-09", timeZone: zone)
    let start = try #require(parsed.capturedFrom), end = try #require(parsed.capturedBefore)
    #expect(end.timeIntervalSince(start) == 23 * 60 * 60)
    let outside = item(date: start.addingTimeInterval(-1))
    let first = item(date: start)
    let last = item(date: end.addingTimeInterval(-1))
    let next = item(date: end)
    #expect(SearchEngine.search("after:2026-03-08 before:2026-03-09", in: [outside, first, last, next], timeZone: zone).map(\.id) == [last.id, first.id])
    #expect(!SearchEngine.needsDocumentText("after:2026-03-08 before:2026-03-09 #home type:pdf"))
}

@Test(arguments: ["after:2026-02-30", "before:2026-13-01", "after:26-09-01", "before:", "after:2026-09-20 before:2026-09-20"])
func malformedCaptureDatesDoNotBecomeUnrestrictedSearch(_ query: String) {
    #expect(SearchQuery(query).validationMessage != nil)
    #expect(SearchEngine.search(query, in: [item()]).isEmpty)
    #expect(!SearchEngine.needsDocumentText(query))
}

@Test func captureDatesCombineWithMetadataAndPageEvidence() throws {
    let zone = try #require(TimeZone(secondsFromGMT: 0))
    let start = try #require(SearchQuery("after:2026-09-20", timeZone: zone).capturedFrom)
    let match = item(tags: ["Home"], pages: [.init(number: 9, text: "Repair warranty")], date: start)
    let early = item(tags: ["Home"], pages: [.init(number: 9, text: "Repair warranty")], date: start.addingTimeInterval(-1))
    let wrongTag = item(tags: ["Office"], pages: [.init(number: 9, text: "Repair warranty")], date: start)
    let hits = SearchEngine.search("after:2026-09-20 type:pdf #home warranty", in: [match, early, wrongTag], timeZone: zone)
    #expect(hits.map(\.id) == [match.id])
    #expect(hits.first?.pageNumber == 9)
    #expect(hits.first?.reason.contains("document text") == true)
    #expect(SearchEngine.needsDocumentText("after:2026-09-20 warranty"))
    #expect(PassageSearch.terms("after:2026-09-20 before:2026-10-01 warranty") == ["warranty"])
    #expect(SearchQuery.removingDateFilters("\"final quote\" #home after:2026-09-20") == "\"final quote\" #home")
}

@Test(arguments: ["after:2026-09-20", "before: deadline"])
func quotedCaptureDateTextRemainsLiteral(_ phrase: String) {
    let query = "\"\(phrase)\""
    let parsed = SearchQuery(query)
    #expect(parsed.validationMessage == nil)
    #expect(parsed.capturedFrom == nil)
    #expect(parsed.capturedBefore == nil)
    #expect(parsed.terms == [phrase])
    #expect(SearchEngine.needsDocumentText(query))
    #expect(PassageSearch.terms(query) == [phrase])
    let match = item(pages: [.init(number: 7, text: "The literal phrase is \(phrase).")])
    let unrelated = item(date: .distantFuture)
    let hits = SearchEngine.search(query, in: [unrelated, match])
    #expect(hits.map(\.id) == [match.id])
    #expect(hits.first?.pageNumber == 7)
}

@Test func clearingCaptureDatesPreservesQuotedTextAndOtherFilters() {
    let query = "\"meeting before:deadline\" #home after:2026-09-20"
    let cleared = SearchQuery.removingDateFilters(query)
    #expect(cleared == "\"meeting before:deadline\" #home")
    #expect(SearchQuery(cleared).terms == ["meeting before:deadline"])
    #expect(SearchQuery(cleared).tags == ["home"])
    let match = item(context: "meeting before:deadline", tags: ["Home"])
    #expect(SearchEngine.search(cleared, in: [match, item(tags: ["Home"])]).map(\.id) == [match.id])

    let quotedDate = "\"after:2026-09-20\""
    #expect(SearchQuery.removingDateFilters(quotedDate) == quotedDate)
    #expect(SearchQuery.removingDateFilters("AFTER:2026-09-20 \(quotedDate) before:2026-10-01") == quotedDate)
    #expect(SearchQuery.removingDateFilters("after:2026-09-20 before:2026-10-01") == "")
    #expect(SearchQuery.removingDateFilters("after:bad \"meeting before:deadline\" before:") == "\"meeting before:deadline\"")
    #expect(SearchEngine.tokenize("\"final quote\" #\"machine learning\" type:pdf") == ["final quote", "#machine learning", "type:pdf"])
}

@Test func phraseBeingTypedIsFoundBeforeItsClosingQuote() {
    let report = item(title: "Paper S", pages: [
        .init(number: 1, text: "Contents"),
        .init(number: 6, text: "The annual report is due in March."),
    ])
    // Both words, but not together.
    let apart = item(title: "Paper T", pages: [.init(number: 2, text: "An annual budget for each sales rep.")])
    #expect(SearchEngine.search("annual rep", in: [apart, report]).count == 2)

    // An opening quote of any kind that no quote of its kind follows opens a phrase that runs to
    // the end of the query, so the phrase is searched while it is still being typed.
    for query in ["\"annual rep", "\u{201C}annual rep", "\u{201E}annual rep", "\u{00AB}annual rep", "\u{00BB}annual rep"] {
        #expect(SearchQuery(query).terms == ["annual rep"], "\(query)")
        #expect(SearchEngine.tokenize(query) == ["annual rep"], "\(query)")
        #expect(PassageSearch.terms(query) == ["annual rep"], "\(query)")
        let hits = SearchEngine.search(query, in: [apart, report])
        #expect(hits.map(\.id) == [report.id], "\(query)")
        #expect(hits.first?.pageNumber == 6, "\(query)")
    }

    // Words, filters and closed phrases before it keep their meaning, and a phrase closed by a
    // quote of its kind ends there as before.
    let tagged = item(title: "Paper U", tags: ["Home"], pages: [.init(number: 3, text: "Our annual report, at last.")])
    let typing = "#home \u{201C}our\u{201D} \"annual rep"
    #expect(SearchQuery(typing).tags == ["home"])
    #expect(SearchQuery(typing).terms == ["our", "annual rep"])
    #expect(SearchEngine.search(typing, in: [report, apart, tagged]).map(\.id) == [tagged.id])
    #expect(SearchQuery("\"annual report\" \"du").terms == ["annual report", "du"])
    #expect(SearchQuery("\u{00AB}annual report\u{00BB} \u{201E}du").terms == ["annual report", "du"])
    // A quote of another kind stays in the phrase, as it does in a closed one, even a pair that
    // would make a phrase of its own; a quote inside a word opens no phrase.
    #expect(SearchQuery("\"the so-called \u{201C}dark pat").terms == ["the so-called \"dark pat"])
    let nested = "\"the so-called \u{201C}dark pattern\u{201D} pro"
    #expect(SearchQuery(nested).terms == ["the so-called \"dark pattern\" pro"])
    let critics = item(title: "Paper X", pages: [.init(number: 4, text: "Critics describe the so-called \u{201C}dark pattern\u{201D} problem in detail.")])
    #expect(SearchEngine.search(nested, in: [report, critics]).map(\.id) == [critics.id])
    #expect(SearchQuery("\u{201C}a 12\" vinyl rec").terms == ["a 12\" vinyl rec"])
    #expect(SearchQuery("a 12\" vinyl").terms == ["a", "12\"", "vinyl"])

    // A quoted #tag being typed is read the same way, and finds its PDFs once the whole tag is typed.
    let toRead = item(title: "Paper V", tags: ["To Read"])
    for query in ["#\"to read", "#\u{201C}to read", "#\u{00AB}to read"] {
        #expect(SearchQuery(query).tags == ["to read"], "\(query)")
        #expect(SearchQuery(query).terms.isEmpty, "\(query)")
        #expect(SearchEngine.search(query, in: [toRead, report]).map(\.id) == [toRead.id], "\(query)")
    }

    // A word made only of quote marks holds nothing to search for: an opening quote typed before
    // the phrase's first letter, or a pair with nothing between. It does not narrow the library to
    // the PDFs that print a quote mark.
    let quoting = item(title: "Paper W", pages: [.init(number: 1, text: "He said \u{201C}no\u{201D} twice.")])
    for query in ["\"", "\u{201C}", "\u{00AB}", "\"\"", "\u{201C}\u{201D}", "\u{00AB}\u{00BB}"] {
        #expect(SearchEngine.tokenize(query).isEmpty, "\(query)")
        #expect(!SearchEngine.needsDocumentText(query), "\(query)")
        #expect(SearchEngine.search(query, in: [quoting, report]).count == 2, "\(query)")
    }
    #expect(SearchQuery("annual \"").terms == ["annual"])
    #expect(SearchQuery("\"\" annual \u{201C}\u{201D}").terms == ["annual"])

    // A date filter before the phrase is still a filter, and clearing it keeps the phrase as typed.
    // Typed after the opening quote, it is part of the phrase, as it is inside a closed one.
    #expect(SearchQuery.removingDateFilters("after:2026-09-20 \"annual rep") == "\"annual rep")
    let late = SearchQuery("\"annual rep after:2026-09-20")
    #expect(late.terms == ["annual rep after:2026-09-20"])
    #expect(late.capturedFrom == nil && late.validationMessage == nil)
    #expect(SearchQuery.removingDateFilters("\"annual rep after:2026-09-20") == "\"annual rep after:2026-09-20")
}

@Test func normalizingTensOfThousandsOfTokensStaysDeterministic() {
    let tokens = (0..<65_536).map { "Tökén\($0)" }
    let text = tokens.joined(separator: " ")
    let expected = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        .lowercased()
    #expect(SearchEngine.normalize(text) == expected)
    #expect(SearchEngine.normalize(text) == SearchEngine.normalize(text))
    #expect(expected.hasPrefix("token0 token1 "))
    #expect(SearchEngine.tokenize(text).count == tokens.count)
    #expect(SearchEngine.tokenize("Tökén \"Grüne Ärger\" #Café") == ["token", "grune arger", "#cafe"])
    #expect(AutomaticTags.normalize(" Café ") == "cafe")
}

@Test func phraseSearchIgnoresLineBreaks() {
    let wrapped = item(title: "Paper A", pages: [
        .init(number: 1, text: "Introduction"),
        .init(number: 4, text: "Recent work in machine\nlearning improves retrieval."),
    ])
    let spaced = item(title: "Paper B", pages: [.init(number: 2, text: "Applied machine  learning\r\n\tmethods.")])
    let elsewhere = item(title: "Paper C", pages: [.init(number: 1, text: "Machine tools; learning curves.")])
    let hits = SearchEngine.search("\"machine learning\"", in: [wrapped, spaced, elsewhere])
    #expect(Set(hits.map(\.id)) == [wrapped.id, spaced.id])
    #expect(hits.first { $0.id == wrapped.id }?.pageNumber == 4)
    #expect(hits.first { $0.id == spaced.id }?.pageNumber == 2)
    #expect(hits.allSatisfy { $0.reason == "Matched document text" })
    #expect(SearchEngine.search("\"learning methods\"", in: [spaced]).map(\.id) == [spaced.id])

    let fullWidth = item(title: "Paper D", pages: [.init(number: 3, text: "Notes on \u{FF2C}\u{FF25}\u{FF29}\u{FF23}\u{FF21} lenses.")])
    let wide = SearchEngine.search("leica", in: [fullWidth]).first
    #expect(wide?.id == fullWidth.id)
    #expect(wide?.pageNumber == 3)
    #expect(wide?.excerpt.contains("\u{FF2C}\u{FF25}\u{FF29}\u{FF23}\u{FF21}") == true)
    #expect(SearchEngine.normalize("Machine\n\n  Learning") == "machine learning")
}

@Test func curlyQuotedPhraseMatches() {
    let match = item(title: "Paper E", pages: [.init(number: 3, text: "Notes about machine learning today.")])
    let other = item(title: "Paper F", pages: [.init(number: 1, text: "Machine tools; learning curves.")])
    for query in ["\u{201C}machine learning\u{201D}", "\u{201E}machine learning\u{201C}", "\u{00AB}machine learning\u{00BB}"] {
        #expect(SearchQuery(query).terms == ["machine learning"], "\(query)")
        let hits = SearchEngine.search(query, in: [match, other])
        #expect(hits.map(\.id) == [match.id], "\(query)")
        #expect(hits.first?.pageNumber == 3)
    }
    #expect(SearchQuery("\u{201C}machine learning\u{201D} #camera").tags == ["camera"])
    #expect(SearchEngine.normalize("\u{201C}Machine\u{201D} \u{00AB}x\u{00BB} \u{201E}y") == "\"machine\" \"x\" \"y")

    // A phrase ends only at a quote of its own kind. A quote of another kind, such as one copied
    // from the page, stays inside the phrase and folds like the page's own.
    let nested: [(query: String, term: String, text: String)] = [
        ("\"the so-called \u{201C}dark pattern\u{201D} problem\"", "the so-called \"dark pattern\" problem",
         "Critics describe the so-called \u{201C}dark pattern\u{201D} problem in detail."),
        ("\"see \u{00AB}Annex\u{00BB} 2\"", "see \"annex\" 2", "Please see \u{00AB}Annex\u{00BB} 2 for the rest."),
        ("\"a 12\u{201D} vinyl record\"", "a 12\" vinyl record", "Found a 12\u{201D} vinyl record there."),
        ("\u{201C}a 12\" vinyl record\u{201D}", "a 12\" vinyl record", "Found a 12\" vinyl record there."),
        ("\u{201E}see \u{00AB}Annex\u{00BB} 2\u{201C}", "see \"annex\" 2", "Please see \u{00AB}Annex\u{00BB} 2 for the rest."),
        ("\u{00AB}he said \u{201C}no\u{201D} again\u{00BB}", "he said \"no\" again", "Then he said \u{201C}no\u{201D} again today."),
        ("\u{00BB}a 12\" vinyl record\u{00AB}", "a 12\" vinyl record", "Found a 12\" vinyl record there."),
    ]
    for (offset, sample) in nested.enumerated() {
        let page = item(title: "Paper N", pages: [.init(number: offset + 2, text: sample.text)])
        #expect(SearchQuery(sample.query).terms == [sample.term], "\(sample.query)")
        let hits = SearchEngine.search(sample.query, in: [page, other])
        #expect(hits.map(\.id) == [page.id], "\(sample.query)")
        #expect(hits.first?.pageNumber == offset + 2, "\(sample.query)")
    }
    // Two phrases in one query stay two, whichever kinds of quotes they use.
    for query in ["\u{201C}machine learning\u{201D} \u{201C}notes about\u{201D}", "\u{00AB}machine learning\u{00BB} \"notes about\"",
                  "\"machine learning\" \u{201E}notes about\u{201C}"] {
        #expect(SearchQuery(query).terms == ["machine learning", "notes about"], "\(query)")
        #expect(SearchEngine.search(query, in: [match, other]).map(\.id) == [match.id], "\(query)")
    }

    // A quoted tag in each kind of quotes, and one whose name holds typeset quotes.
    let tagged = item(title: "Paper G", tags: ["To Read"])
    for query in ["#\"to read\"", "#\u{201C}to read\u{201D}", "#\u{201E}to read\u{201C}", "#\u{00AB}to read\u{00BB}"] {
        #expect(SearchQuery(query).tags == ["to read"], "\(query)")
        #expect(SearchQuery(query).terms.isEmpty, "\(query)")
        #expect(SearchEngine.search(query, in: [tagged, other]).map(\.id) == [tagged.id], "\(query)")
    }
    let quotedTag = item(title: "Paper O", tags: ["\u{201C}Best of\u{201D}"])
    for query in ["#\"\u{201C}best of\u{201D}\"", "#\u{00AB}\u{201C}best of\u{201D}\u{00BB}"] {
        #expect(SearchQuery(query).tags == ["\"best of\""], "\(query)")
        #expect(SearchQuery(query).terms.isEmpty, "\(query)")
        #expect(SearchEngine.search(query, in: [quotedTag, tagged]).map(\.id) == [quotedTag.id], "\(query)")
    }
}

@Test func curlyApostropheMatchesStraight() {
    // Filler keeps the match past the excerpt's fallback prefix, so the excerpt proves the snippet found it.
    let filler = String(repeating: "filler ", count: 50)
    let typeset = item(title: "Paper H", pages: [.init(number: 4, text: filler + "We don\u{2019}t stop at the \u{2018}first\u{2019} result.")])
    let typed = item(title: "Paper I", pages: [.init(number: 2, text: "We don't stop here.")])
    let straight = SearchEngine.search("don't", in: [typeset, typed])
    #expect(Set(straight.map(\.id)) == [typeset.id, typed.id])
    #expect(straight.first { $0.id == typeset.id }?.pageNumber == 4)
    #expect(straight.first { $0.id == typeset.id }?.excerpt.contains("don\u{2019}t") == true)
    let curly = SearchEngine.search("don\u{2019}t", in: [typeset, typed])
    #expect(Set(curly.map(\.id)) == [typeset.id, typed.id])
    #expect(curly.first { $0.id == typed.id }?.pageNumber == 2)
    #expect(SearchEngine.search("\"stop at the 'first'\"", in: [typeset, typed]).map(\.id) == [typeset.id])
    #expect(SearchEngine.normalize("Don\u{2019}t \u{2018}x\u{2019}") == "don't 'x'")
    // One character for one character, so snippet and highlight offsets stay valid.
    let text = "\u{201C}A\u{201D} \u{2018}b\u{2019} \u{201E}c\u{00AB}\u{00BB}"
    #expect(SearchEngine.normalize(text).utf16.count == text.utf16.count)
}

@Test func hyphenatedLineEndMatches() {
    let other = item(title: "Paper J", pages: [.init(number: 1, text: "Learn more; ing.")])
    for text in ["machine learn-\ning works well", "machine learn\u{AD}\ning works well", "machine learn\u{AD}ing works well",
                 "machine learn-\r\n  ing works well", "machine learn\u{2010}\ning works well"] {
        let wrapped = item(title: "Paper K", pages: [.init(number: 6, text: text)])
        let hits = SearchEngine.search("learning", in: [wrapped, other])
        #expect(hits.map(\.id) == [wrapped.id], "\(text.debugDescription)")
        #expect(hits.first?.pageNumber == 6, "\(text.debugDescription)")
        #expect(SearchEngine.search("\"machine learning works\"", in: [wrapped]).map(\.id) == [wrapped.id], "\(text.debugDescription)")
    }
    #expect(SearchEngine.normalize("Learn-\ning") == "learning")
    #expect(SearchEngine.normalize("learn\u{AD}\ning") == "learning")
    #expect(SearchEngine.normalize("learn\u{AD}ing") == "learning")

    // A spaced dash, a capital after the break, digits, and a hyphen with no line break stay as they are.
    let spaced = item(title: "Paper L", pages: [.init(number: 2, text: "apples -\noranges")])
    #expect(SearchEngine.normalize("apples -\noranges") == "apples - oranges")
    #expect(SearchEngine.search("\"apples - oranges\"", in: [spaced]).map(\.id) == [spaced.id])
    #expect(SearchEngine.search("apples oranges", in: [spaced]).map(\.id) == [spaced.id])
    #expect(SearchEngine.search("applesoranges", in: [spaced]).isEmpty)
    #expect(SearchEngine.normalize("North-\nEast") == "north- east")
    #expect(SearchEngine.normalize("1990-\n2000") == "1990- 2000")
    #expect(SearchEngine.normalize("well-known") == "well-known")
    #expect(SearchEngine.normalize("learn- ing") == "learn- ing")

    // The joining stops at the end of the text: a page that ends with a hyphen and a line break keeps
    // its hyphen and is still searched.
    #expect(SearchEngine.normalize("learn-\n") == "learn- ")
    #expect(SearchEngine.normalize("learn-") == "learn-")
    let ending = item(title: "Paper O", pages: [.init(number: 7, text: "as we learn-\n")])
    #expect(SearchEngine.search("learn-", in: [ending]).first?.pageNumber == 7)
    // A capital or a digit on either side is not joined, whatever is on the other side.
    #expect(SearchEngine.normalize("X-\nray") == "x- ray")
    #expect(SearchEngine.normalize("NORTH-\neast") == "north- east")
    #expect(SearchEngine.normalize("mp3-\nplayer") == "mp3- player")
    #expect(SearchEngine.normalize("pre-\n5") == "pre- 5")
    // An accent written as a combining mark does not hide the lowercase letter before the hyphen.
    #expect(SearchEngine.normalize("cafe\u{301}-\nteria") == "cafeteria")
    // What the code does today, not something the plan asks for: a lone carriage return and a line
    // separator (U+2028) are line breaks like "\n", after a hyphen and after a soft hyphen.
    #expect(SearchEngine.normalize("learn-\ring") == "learning")
    #expect(SearchEngine.normalize("learn-\u{2028}ing") == "learning")
    #expect(SearchEngine.normalize("learn\u{AD}\ring") == "learning")
    #expect(SearchEngine.normalize("learn\u{AD}\u{2028}ing") == "learning")

    // A compound broken at a line end is found by its joined form or its separate words.
    let compound = item(title: "Paper M", pages: [.init(number: 3, text: "a well-\nknown result")])
    #expect(SearchEngine.search("wellknown", in: [compound]).map(\.id) == [compound.id])
    #expect(SearchEngine.search("well known", in: [compound]).map(\.id) == [compound.id])

    // A soft hyphen standing alone in a pasted query is not a term: the words around it still find the page.
    let dashed = item(title: "Paper N", pages: [.init(number: 4, text: "We compare apples \u{AD} oranges in table 2.")])
    let pasted = SearchEngine.search("apples \u{AD} oranges", in: [dashed, other])
    #expect(pasted.map(\.id) == [dashed.id])
    #expect(pasted.first?.pageNumber == 4)
    #expect(SearchQuery("apples \u{AD} oranges").terms == ["apples", "oranges"])
    #expect(SearchEngine.search("\"\u{AD}\" apples", in: [dashed, other]).map(\.id) == [dashed.id])
}

@Test func excerptShowsAMatchBrokenAtALineEnd() {
    // Over 400 characters of other text first, so an excerpt from the top of the page cannot show the match.
    let filler = String(repeating: "Opening filler sentence that says nothing at all. ", count: 9)
    #expect(filler.count > 400)
    let hyphenated = item(title: "Paper P", pages: [
        .init(number: 1, text: "Contents"),
        .init(number: 6, text: filler + "Then machine learn-\ning works well on scans."),
    ])
    let wrapped = item(title: "Paper Q", pages: [.init(number: 2, text: filler + "Recent work in machine\nlearning improves retrieval.")])
    let indented = item(title: "Paper R", pages: [.init(number: 3, text: filler + "Applied machine\r\n    learning methods here.")])

    let hyphenHit = SearchEngine.search("learning", in: [hyphenated]).first
    #expect(hyphenHit?.pageNumber == 6)
    #expect(hyphenHit?.excerpt.contains("learning") == true)
    #expect(hyphenHit?.excerpt.contains("machine learning works well") == true)
    #expect(hyphenHit?.excerpt.contains("Then machine learning works well") == true)
    #expect(hyphenHit?.excerpt.hasPrefix("…") == true)

    // A quoted phrase the page wraps across two lines: the excerpt shows that passage, not the top of the page.
    let phraseHit = SearchEngine.search("\"machine learning\"", in: [wrapped]).first
    #expect(phraseHit?.pageNumber == 2)
    #expect(phraseHit?.excerpt.contains("machine learning") == true)
    #expect(phraseHit?.excerpt.contains("machine learning improves retrieval") == true)
    #expect(phraseHit?.excerpt.hasPrefix("…") == true)
    #expect(phraseHit.map { $0.excerpt.count <= 222 } == true)

    let indentedHit = SearchEngine.search("\"machine learning methods\"", in: [indented]).first
    #expect(indentedHit?.pageNumber == 3)
    #expect(indentedHit?.excerpt.contains("machine learning methods") == true)
    #expect(indentedHit?.excerpt.hasPrefix("…") == true)

    // A match that does not cross a line end keeps its excerpt from the page as written.
    let plain = item(title: "Paper S", pages: [.init(number: 4, text: filler + "A \u{2018}machine\u{2019} learn-\ning note.")])
    let plainHit = SearchEngine.search("note", in: [plain]).first
    #expect(plainHit?.pageNumber == 4)
    #expect(plainHit?.excerpt.contains("\u{2018}machine\u{2019} learn- ing note.") == true)

    // The joined copy keeps the page's own letters: case, accents and typeset quotes.
    let typeset = item(title: "Paper T", pages: [.init(number: 5, text: filler + "Caf\u{E9} \u{2018}Machine\u{2019} learn-\ning Notes.")])
    let typesetHit = SearchEngine.search("learning", in: [typeset]).first
    #expect(typesetHit?.pageNumber == 5)
    #expect(typesetHit?.excerpt.contains("Caf\u{E9} \u{2018}Machine\u{2019} learning Notes.") == true)
}

@Test func libraryExcerptsKeepFittingPhrasesHighlightable() throws {
    let prefix = String(repeating: "intro ", count: 40)
    for length in [165, 166, 220, 221] {
        let phrase = "🐈 " + String(repeating: "a", count: length - 7) + " pear"
        let query = "\"\(phrase)\""
        let wrapped = phrase.replacingOccurrences(of: " pear", with: "\npear")
        let paper = item(pages: [.init(number: 3, text: prefix + wrapped + " after")])
        let note = item(context: prefix + phrase + " after")
        let hits = SearchEngine.search(query, in: [paper, note])
        #expect(hits.map(\.pageNumber) == [nil, 3])
        for hit in hits {
            #expect(hit.excerpt.count <= 222)
            let ranges = SearchHighlight.ranges(in: hit.excerpt, query: query)
            if length <= 220 {
                #expect(ranges.map { String(hit.excerpt[$0]) } == [phrase])
            } else {
                #expect(ranges.isEmpty)
                #expect(hit.excerpt == "…" + prefix.suffix(54) + phrase.prefix(165) + "…")
            }
        }
    }
    let early = "🐈 " + String(repeating: "a", count: 215)
    let note = item(context: "Hello " + early + " after")
    let hit = try #require(SearchEngine.search("\"\(early)\"", in: [note]).first)
    #expect(hit.excerpt == "…" + early + "…")
}

@Test func excerptBeginsAndEndsWithWholeWords() throws {
    // Six-letter words and single spaces: the match is 140 characters in, and each cut, 55
    // characters before the match and 220 in all, falls inside a word ("w|ord13" and "word|44").
    let words = (1...60).map { $0 == 21 ? "quince" : String(format: "word%02d", $0) }
    let text = words.joined(separator: " ")
    let paper = item(title: "Paper AA", pages: [.init(number: 2, text: text)])
    let excerpt = try #require(SearchEngine.search("quince", in: [paper]).first?.excerpt)
    // After its ellipsis it begins with the first whole word after the cut, and it ends with the
    // last whole word before the other cut, then its own ellipsis.
    #expect(excerpt == "…" + words[13...42].joined(separator: " ") + "…")
    #expect(text.contains(" " + String(excerpt.dropFirst().dropLast()) + " "))
    #expect(excerpt.contains("quince"))
    #expect(excerpt.count <= 222)

    // Cuts that fall between words keep all 220 characters, and nothing cuts the excerpt again:
    // its last word and its closing ellipsis stay.
    let window = ((1...5).map { String(format: "lead%06d", $0) } + ["quince"]
        + (1...14).map { String(format: "tail%06d", $0) } + ["last"]).joined(separator: " ")
    #expect(window.count == 220)
    let aligned = item(title: "Paper AB", pages: [.init(number: 3, text: "Opening words. " + window + " closing words.")])
    #expect(SearchEngine.search("quince", in: [aligned]).first?.excerpt == "…" + window + "…")

    // With no space between a cut and the match, as inside a long web address, the cut stays
    // where it is: the excerpt never begins past the match.
    let linkedText = "Opening words. See https://example.org/" + String(repeating: "archive/", count: 10)
        + "quince/notes.html for the rest."
    let linked = item(title: "Paper AC", pages: [.init(number: 4, text: linkedText)])
    #expect(SearchEngine.search("quince", in: [linked]).first?.excerpt == "…" + linkedText.dropFirst(64))

    // Chinese and Japanese are written without spaces between words, and their lines break
    // anywhere, so a cut between two of their characters stays where it is: 55 characters before
    // the match, between 書 and き, and 220 in all, between 章 and は.
    let line = "日本語の文章は単語の間に空白を入れずに書きます。"
    let japaneseText = String(repeating: line + "\n", count: 4) + "機械学習の研究。\n" + String(repeating: line + "\n", count: 10)
    let japanese = item(title: "Paper AD", pages: [.init(number: 5, text: japaneseText)])
    let japaneseWindow = japaneseText.dropFirst(45).prefix(220)
    #expect(SearchEngine.search("機械学習", in: [japanese]).first?.excerpt
        == "…" + japaneseWindow.replacingOccurrences(of: "\n", with: " ") + "…")
}

@Test func typesetDashesMatchTypedHyphen() throws {
    // Typeset PDFs join words with a hyphen (U+2010), a non-breaking hyphen (U+2011), a figure
    // dash (U+2012), an en dash (U+2013) or a minus sign (U+2212) where a keyboard types "-".
    // Filler keeps the match past the excerpt's fallback prefix, so the excerpt proves the snippet found it.
    let filler = String(repeating: "filler ", count: 50)
    for dash in ["\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2212}"] {
        let paper = item(title: "Fluids", pages: [
            .init(number: 1, text: "Contents"),
            .init(number: 4, text: filler + "We solve the Navier\(dash)Stokes equations on a grid."),
        ])
        let hit = SearchEngine.search("Navier-Stokes", in: [paper]).first
        #expect(hit?.pageNumber == 4, "dash U+\(String(dash.unicodeScalars.first!.value, radix: 16, uppercase: true))")
        #expect(hit?.excerpt.contains("Navier\(dash)Stokes") == true)
        // Folding keeps every UTF-16 offset, so excerpts and highlights stay where they were.
        let text = "the Navier\(dash)Stokes equations"
        #expect(SearchEngine.normalize(text).utf16.count == text.utf16.count)
    }

    // An en dash typed or pasted in the query finds text written with a hyphen.
    let hyphenated = item(title: "Report", pages: [.init(number: 2, text: "The fiscal 2019-2020 report.")])
    #expect(SearchEngine.search("2019\u{2013}2020", in: [hyphenated]).first?.pageNumber == 2)

    // Find in a PDF: the typed hyphen finds the minus sign, and the range is in the page as written.
    let page = "Bash, the Bourne\u{2212}Again Shell"
    let range = try #require(try PassageSearch.range(in: page, terms: PassageSearch.terms("Bourne-Again")))
    #expect((page as NSString).substring(with: range) == "Bourne\u{2212}Again")

    // The em dash separates clauses, not words: it is left alone.
    let compound = item(title: "Notes", pages: [.init(number: 3, text: "A well-known result.")])
    #expect(SearchEngine.search("well\u{2014}known", in: [compound]).isEmpty)
}

@Test func arabicAndHebrewVowelMarksDoNotHideMatches() throws {
    func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }
    // Filler keeps the match past the excerpt's fallback prefix, so the excerpt proves the snippet found it.
    let filler = String(repeating: "filler ", count: 50)

    // Arabic is typed without its vowel marks. The page prints "qala muhammad shukran" with damma,
    // fatha, shadda and tanween; the queries are the same words as a keyboard types them.
    let markedMuhammad = "\u{645}\u{64F}\u{62D}\u{64E}\u{645}\u{64E}\u{651}\u{62F}"
    let plainMuhammad = "\u{645}\u{62D}\u{645}\u{62F}"
    let markedShukran = "\u{634}\u{643}\u{631}\u{64B}\u{627}"
    let plainShukran = "\u{634}\u{643}\u{631}\u{627}"
    let arabicLine = "\u{642}\u{627}\u{644} \(markedMuhammad) \(markedShukran)"
    let plainArabicLine = "\u{642}\u{627}\u{644} \(plainMuhammad) \(plainShukran)"
    let arabic = item(title: "Paper U", pages: [
        .init(number: 1, text: "Contents"),
        .init(number: 3, text: filler + arabicLine),
    ])
    let muhammad = SearchEngine.search(plainMuhammad, in: [arabic]).first
    #expect(muhammad?.pageNumber == 3)
    #expect(muhammad?.reason == "Matched document text")
    #expect(muhammad.map { scalars($0.excerpt).contains(scalars(markedMuhammad)) } == true)
    let shukran = SearchEngine.search(plainShukran, in: [arabic]).first
    #expect(shukran?.pageNumber == 3)
    #expect(shukran.map { scalars($0.excerpt).contains(scalars(markedShukran)) } == true)
    // A query pasted with its marks finds the page too, and finds a page that prints no marks.
    #expect(SearchEngine.search(markedMuhammad, in: [arabic]).first?.pageNumber == 3)
    let unmarked = item(title: "Paper V", pages: [.init(number: 6, text: plainArabicLine)])
    #expect(SearchEngine.search(markedShukran, in: [unmarked]).first?.pageNumber == 6)
    #expect(SearchEngine.search("\"\(plainMuhammad) \(plainShukran)\"", in: [arabic]).first?.pageNumber == 3)
    // A word that is not on the page is still not found.
    #expect(SearchEngine.search("\u{645}\u{62D}\u{645}\u{648}\u{62F}", in: [arabic]).isEmpty)

    // Hebrew "shalom olam" with its points as separate marks, as text is typed.
    let pointedLine = "\u{5E9}\u{5B8}\u{5C1}\u{5DC}\u{5D5}\u{5B9}\u{5DD} \u{5E2}\u{5D5}\u{5B9}\u{5DC}\u{5B8}\u{5DD}"
    let plainShalom = "\u{5E9}\u{5DC}\u{5D5}\u{5DD}"
    let plainOlam = "\u{5E2}\u{5D5}\u{5DC}\u{5DD}"
    let plainHebrewLine = "\(plainShalom) \(plainOlam)"
    let hebrew = item(title: "Paper W", pages: [.init(number: 2, text: pointedLine)])
    #expect(SearchEngine.search(plainShalom, in: [hebrew]).first?.pageNumber == 2)
    #expect(SearchEngine.search(plainOlam, in: [hebrew]).first?.pageNumber == 2)

    // The same words as PDFKit reads them from a page: shin with its dot (U+FB2A) and vav with
    // holam (U+FB4B) are one character each, and the other points stay separate marks.
    let pdfKitShalom = "\u{FB2A}\u{5B8}\u{5DC}\u{FB4B}\u{5DD}"
    let pdfKitOlam = "\u{5E2}\u{FB4B}\u{5DC}\u{5B8}\u{5DD}"
    let pdfKitLine = "\(pdfKitShalom) \(pdfKitOlam)"
    let pdfKit = item(title: "Paper X", pages: [.init(number: 5, text: pdfKitLine)])
    let shalom = SearchEngine.search(plainShalom, in: [pdfKit]).first
    #expect(shalom?.pageNumber == 5)
    #expect(shalom.map { scalars($0.excerpt) } == scalars(pdfKitLine))
    #expect(SearchEngine.search(plainOlam, in: [pdfKit]).first?.pageNumber == 5)
    #expect(SearchEngine.search("\"\(plainHebrewLine)\"", in: [pdfKit]).first?.pageNumber == 5)
    // Past the fallback prefix, the excerpt is cut around the word as the page spells it.
    let late = item(title: "Paper Y", pages: [.init(number: 8, text: filler + pdfKitLine)])
    let lateOlam = SearchEngine.search(plainOlam, in: [late]).first
    #expect(lateOlam?.pageNumber == 8)
    #expect(lateOlam.map { scalars($0.excerpt).contains(scalars(pdfKitOlam)) } == true)

    // Find in a PDF: each word is found at its own offsets in the page as PDFKit reads it.
    let found = try PassageSearch.range(in: pdfKitLine, terms: PassageSearch.terms(plainOlam))
    #expect(found == NSRange(location: 6, length: 5))
    #expect(found.map { scalars((pdfKitLine as NSString).substring(with: $0)) } == scalars(pdfKitOlam))
    #expect(try PassageSearch.range(in: pdfKitLine, terms: PassageSearch.terms(plainShalom)) == NSRange(location: 0, length: 5))
    #expect(try PassageSearch.range(in: "x " + pdfKitLine, terms: PassageSearch.terms(plainOlam)) == NSRange(location: 8, length: 5))
    // A pointed letter that is one character folds to its base letter, one UTF-16 unit for one.
    #expect(scalars(SearchEngine.foldingQuotesAndDashes(pdfKitLine))
        == scalars("\u{5E9}\u{5B8}\u{5DC}\u{5D5}\u{5DD} \u{5E2}\u{5D5}\u{5DC}\u{5B8}\u{5DD}"))
    // Yod with hiriq, shin with dagesh and its dot (two steps to its letter), and pe with rafe.
    #expect(scalars(SearchEngine.foldingQuotesAndDashes("\u{FB1D}\u{FB2C}\u{FB4E}")) == [0x5D9, 0x5E9, 0x5E4])
    for value in UInt32(0xFB1D)...0xFB4F {
        let letter = String(try #require(Unicode.Scalar(value)))
        #expect(SearchEngine.foldingQuotesAndDashes(letter).utf16.count == 1, "U+\(String(value, radix: 16, uppercase: true))")
    }
    // The wide alef (U+FB21) and the alef-lamed ligature (U+FB4F) are not pointed letters: left alone.
    #expect(scalars(SearchEngine.foldingQuotesAndDashes("\u{FB21}\u{FB4F}")) == [0xFB21, 0xFB4F])

    // With and without the marks, the text searched is the same scalars.
    #expect(scalars(SearchEngine.normalize(plainArabicLine)) == scalars(plainArabicLine))
    #expect(scalars(SearchEngine.normalize(arabicLine)) == scalars(plainArabicLine))
    #expect(scalars(SearchEngine.normalize(plainHebrewLine)) == scalars(plainHebrewLine))
    #expect(scalars(SearchEngine.normalize(pointedLine)) == scalars(plainHebrewLine))
    #expect(scalars(SearchEngine.normalize(pdfKitLine)) == scalars(plainHebrewLine))
    // Quran marks, the superscript alef and cantillation marks go the same way.
    #expect(scalars(SearchEngine.normalize("\u{647}\u{670}\u{630}\u{627}\u{6D6}")) == [0x647, 0x630, 0x627])
    #expect(scalars(SearchEngine.normalize("\u{5D1}\u{5BC}\u{5B0}\u{5E8}\u{5B5}\u{5D0}\u{5E9}\u{5B4}\u{5C1}\u{596}\u{5D9}\u{5EA}"))
        == [0x5D1, 0x5E8, 0x5D0, 0x5E9, 0x5D9, 0x5EA])
    // A mark standing alone between a line separator and a space leaves one space, not two.
    #expect(scalars(SearchEngine.normalize("\(plainShalom)\u{2028}\u{5B8} \(plainOlam)")) == scalars(plainHebrewLine))
    // The maqaf joins words and the tatweel stretches one: neither is a vowel mark, both stay.
    #expect(scalars(SearchEngine.normalize("\u{5E2}\u{5DC}\u{5BE}\u{5E4}\u{5B4}\u{5D9}")) == [0x5E2, 0x5DC, 0x5BE, 0x5E4, 0x5D9])
    #expect(scalars(SearchEngine.normalize("\u{645}\u{640}\u{62F}")) == [0x645, 0x640, 0x62F])

    // Madda and hamza written as separate marks (U+0653 to U+0655) are part of the letter and stay:
    // "ahmad" typed with alef-hamza still finds a page that spells it alef, then hamza above.
    let ahmad = item(title: "Paper Z", pages: [.init(number: 4, text: "\u{627}\u{654}\u{62D}\u{645}\u{62F}")])
    #expect(SearchEngine.search("\u{623}\u{62D}\u{645}\u{62F}", in: [ahmad]).first?.pageNumber == 4)
    let vowelledAhmad = item(title: "Paper Z2", pages: [.init(number: 9, text: "\u{627}\u{64E}\u{654}\u{62D}\u{652}\u{645}\u{64E}\u{62F}")])
    #expect(SearchEngine.search("\u{623}\u{62D}\u{645}\u{62F}", in: [vowelledAhmad]).first?.pageNumber == 9)
    #expect(scalars(SearchEngine.normalize("\u{627}\u{64E}\u{653}")) == [0x627, 0x653])
    #expect(scalars(SearchEngine.normalize("\u{627}\u{654}")) == [0x627, 0x654])
    #expect(scalars(SearchEngine.normalize("\u{627}\u{650}\u{655}")) == [0x627, 0x655])

    // The marks of other scripts are left alone: a Thai tone mark and a Japanese voicing mark
    // change the word, so the unmarked spelling still does not find the marked one.
    let thai = item(title: "Paper T1", pages: [.init(number: 1, text: "\u{E44}\u{E21}\u{E48}")])
    #expect(SearchEngine.search("\u{E44}\u{E21}", in: [thai]).isEmpty)
    #expect(SearchEngine.search("\u{E44}\u{E21}\u{E48}", in: [thai]).first?.pageNumber == 1)
    let kana = item(title: "Paper K1", pages: [.init(number: 1, text: "\u{304C}\u{304D}"), .init(number: 2, text: "\u{304B}\u{3099}\u{304D}")])
    #expect(SearchEngine.search("\u{304B}\u{304D}", in: [kana]).isEmpty)
    #expect(SearchEngine.search("\u{304C}\u{304D}", in: [kana]).first?.pageNumber == 1)
}

@Test func arabicPresentationFormsMatchTypedLetters() throws {
    func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }
    // Filler keeps the match past the excerpt's fallback prefix, so the excerpt proves the snippet found it.
    let filler = String(repeating: "filler ", count: 50)

    // Three lines as PDFKit reads them from a page set in Times New Roman. A letter comes back as
    // the shape it takes alone, first, in the middle or last in its word (a presentation form),
    // yeh and heh at the start or in the middle of a word as Farsi yeh (U+06CC, or its forms) and
    // heh doachashmee (U+06BE), and lam with alef, and the word Allah, as one character each.
    // The queries are the same words as a keyboard types them.
    // "qala ahmad shukran lakum"
    let pdfKitAhmad = "\u{623}\u{FEA3}\u{FEE4}\u{FEAA}"
    let ahmadLine = "\u{FED7}\u{FE8E}\u{644} \(pdfKitAhmad) \u{FEB7}\u{FEDC}\u{FEAE}\u{627} \u{FEDF}\u{FEDC}\u{FEE2}"
    let plainAhmad = "\u{623}\u{62D}\u{645}\u{62F}"
    let plainShukran = "\u{634}\u{643}\u{631}\u{627}"
    let plainAhmadLine = "\u{642}\u{627}\u{644} \(plainAhmad) \(plainShukran) \u{644}\u{643}\u{645}"
    // "as-salam alaykum", then the Allah ligature (U+FDF2); "as-salam" holds a lam-alef ligature (U+FEFC).
    let salamLine = "\u{627}\u{FEDF}\u{FEB4}\u{FEFC}\u{645} \u{FECB}\u{FEE0}\u{FBFF}\u{FEDC}\u{FEE2} \u{FDF2}"
    let plainSalam = "\u{627}\u{644}\u{633}\u{644}\u{627}\u{645}"
    let plainAlaykum = "\u{639}\u{644}\u{64A}\u{643}\u{645}"
    let plainAllah = "\u{627}\u{644}\u{644}\u{647}"
    // "hadha yawm fi bayt mutamar"
    let pdfKitYawm = "\u{FBFE}\u{FEEE}\u{645}"
    let yawmLine = "\u{6BE}\u{FEAC}\u{627} \(pdfKitYawm) \u{FED3}\u{FEF2} \u{FE91}\u{FBFF}\u{FE96} \u{FEE3}\u{FE86}\u{FE97}\u{FEE4}\u{FEAE}"
    let plainHadha = "\u{647}\u{630}\u{627}"
    let plainYawm = "\u{64A}\u{648}\u{645}"
    let plainBayt = "\u{628}\u{64A}\u{62A}"
    let plainMutamar = "\u{645}\u{624}\u{62A}\u{645}\u{631}"
    let plainYawmLine = "\(plainHadha) \(plainYawm) \u{641}\u{64A} \(plainBayt) \(plainMutamar)"
    let document = item(title: "Paper A1", pages: [
        .init(number: 1, text: "Contents"),
        .init(number: 2, text: filler + ahmadLine),
        .init(number: 3, text: salamLine),
        .init(number: 4, text: filler + yawmLine),
    ])

    // Library search: each typed word finds its page, and the excerpt shows the page as it is written.
    let ahmad = SearchEngine.search(plainAhmad, in: [document]).first
    #expect(ahmad?.pageNumber == 2)
    #expect(ahmad?.reason == "Matched document text")
    #expect(ahmad.map { scalars($0.excerpt).contains(scalars(pdfKitAhmad)) } == true)
    let shukran = SearchEngine.search(plainShukran, in: [document]).first
    #expect(shukran?.pageNumber == 2)
    #expect(shukran.map { scalars($0.excerpt).contains(scalars(pdfKitAhmad)) } == true)
    // A lam-alef ligature and the Allah ligature stand for their letters; Farsi yeh in the middle is yeh.
    #expect(SearchEngine.search(plainSalam, in: [document]).first?.pageNumber == 3)
    #expect(SearchEngine.search(plainAllah, in: [document]).first?.pageNumber == 3)
    #expect(SearchEngine.search(plainAlaykum, in: [document]).first?.pageNumber == 3)
    let yawm = SearchEngine.search(plainYawm, in: [document]).first
    #expect(yawm?.pageNumber == 4)
    #expect(yawm.map { scalars($0.excerpt).contains(scalars(pdfKitYawm)) } == true)
    #expect(SearchEngine.search(plainHadha, in: [document]).first?.pageNumber == 4)
    #expect(SearchEngine.search(plainBayt, in: [document]).first?.pageNumber == 4)
    #expect(SearchEngine.search(plainMutamar, in: [document]).first?.pageNumber == 4)
    #expect(SearchEngine.search("\"\(plainYawm) \u{641}\u{64A} \(plainBayt)\"", in: [document]).first?.pageNumber == 4)
    // A word that is not on any page is still not found.
    #expect(SearchEngine.search("\u{645}\u{62D}\u{645}\u{648}\u{62F}", in: [document]).isEmpty)
    // A page that holds the typed letters, as PDFKit reads Geeza Pro, is found as before, and a
    // query typed on a Persian keyboard, with Farsi yeh, finds both spellings.
    let typed = item(title: "Paper A2", pages: [.init(number: 7, text: plainYawmLine)])
    #expect(SearchEngine.search(plainYawm, in: [typed]).first?.pageNumber == 7)
    #expect(SearchEngine.search("\u{6CC}\u{648}\u{645}", in: [typed]).first?.pageNumber == 7)
    #expect(SearchEngine.search("\u{6CC}\u{648}\u{645}", in: [document]).first?.pageNumber == 4)

    // The text searched is exactly the typed letters: waw with hamza stays one letter (U+0624),
    // and each ligature becomes its letters.
    #expect(scalars(SearchEngine.normalize(ahmadLine)) == scalars(plainAhmadLine))
    #expect(scalars(SearchEngine.normalize(yawmLine)) == scalars(plainYawmLine))
    #expect(scalars(SearchEngine.normalize(plainYawmLine)) == scalars(plainYawmLine))
    #expect(scalars(SearchEngine.normalize(plainAhmadLine)) == scalars(plainAhmadLine))
    #expect(scalars(SearchEngine.normalize(salamLine)) == scalars("\(plainSalam) \(plainAlaykum) \(plainAllah)"))
    // "la" as one lam-alef character (U+FEFB), and with hamza below the alef (U+FEF9).
    #expect(scalars(SearchEngine.normalize("\u{FEFB} \u{FEF9}")) == [0x644, 0x627, 0x20, 0x644, 0x625])

    // Find in a PDF: each word is found at its own offsets in the page as PDFKit reads it.
    let foundAhmad = try PassageSearch.range(in: ahmadLine, terms: PassageSearch.terms(plainAhmad))
    #expect(foundAhmad == NSRange(location: 4, length: 4))
    #expect(foundAhmad.map { scalars((ahmadLine as NSString).substring(with: $0)) } == scalars(pdfKitAhmad))
    #expect(try PassageSearch.range(in: yawmLine, terms: PassageSearch.terms(plainHadha)) == NSRange(location: 0, length: 3))
    let foundYawm = try PassageSearch.range(in: yawmLine, terms: PassageSearch.terms(plainYawm))
    #expect(foundYawm == NSRange(location: 4, length: 3))
    #expect(foundYawm.map { scalars((yawmLine as NSString).substring(with: $0)) } == scalars(pdfKitYawm))
    #expect(try PassageSearch.range(in: yawmLine, terms: PassageSearch.terms(plainMutamar)) == NSRange(location: 15, length: 5))
    // A word after a ligature keeps its offsets too: the ligature is still one character there.
    #expect(try PassageSearch.range(in: salamLine, terms: PassageSearch.terms(plainAlaykum)) == NSRange(location: 6, length: 5))

    // A form that stands for one letter folds to that letter, one UTF-16 unit for one, so the
    // line folds to the typed letters at the same offsets.
    #expect(scalars(SearchEngine.foldingQuotesAndDashes(yawmLine)) == scalars(plainYawmLine))
    #expect(scalars(SearchEngine.foldingQuotesAndDashes(ahmadLine)) == scalars(plainAhmadLine))
    // A ligature stands for two or more letters: it is left as it is, and so is every offset after it.
    #expect(scalars(SearchEngine.foldingQuotesAndDashes(salamLine))
        == [0x627, 0x644, 0x633, 0xFEFC, 0x645, 0x20] + scalars(plainAlaykum) + [0x20, 0xFDF2])
    for value in [UInt32(0x6BE), 0x6CC] + Array(UInt32(0xFB50)...0xFDFF) + Array(UInt32(0xFE70)...0xFEFF) {
        let form = String(try #require(Unicode.Scalar(value)))
        #expect(SearchEngine.foldingQuotesAndDashes(form).utf16.count == 1, "U+\(String(value, radix: 16, uppercase: true))")
    }
    // What lies between the two ranges is not Arabic and is left alone: a variation selector, a
    // combining half mark and two small punctuation forms. So is the byte order mark (U+FEFF).
    #expect(scalars(SearchEngine.foldingQuotesAndDashes("\u{FE0F}\u{FE20}\u{FE58}\u{FE6B}\u{FEFF}")) == [0xFE0F, 0xFE20, 0xFE58, 0xFE6B, 0xFEFF])
    // The text searched keeps the small em dash and the small commercial at too, not a dash and "@".
    #expect(scalars(SearchEngine.normalize("a\u{FE58}b\u{FE6B}c")) == [0x61, 0xFE58, 0x62, 0xFE6B, 0x63])

    // Find in a PDF, a word drawn with a ligature. Copied from the page and pasted into Find it is
    // the page's own scalars; the query becomes its letters, so the page is searched as letters too,
    // and the range is in the page as PDFKit reads it. The line ends with "la" as one character (U+FEFB).
    let pdfKitSalam = "\u{627}\u{FEDF}\u{FEB4}\u{FEFC}\u{645}"
    let pdfKitAlaykum = "\u{FECB}\u{FEE0}\u{FBFF}\u{FEDC}\u{FEE2}"
    let laLine = salamLine + " \u{FEFB}"
    let pastedSalam = try PassageSearch.range(in: laLine, terms: PassageSearch.terms(pdfKitSalam))
    #expect(pastedSalam == NSRange(location: 0, length: 5))
    #expect(pastedSalam.map { scalars((laLine as NSString).substring(with: $0)) } == scalars(pdfKitSalam))
    #expect(try PassageSearch.range(in: laLine, terms: PassageSearch.terms("\u{FDF2}")) == NSRange(location: 12, length: 1))
    #expect(try PassageSearch.range(in: laLine, terms: PassageSearch.terms("\"\(pdfKitSalam) \(pdfKitAlaykum)\"")) == NSRange(location: 0, length: 11))
    // The same words typed on a keyboard are found in the same places.
    #expect(try PassageSearch.range(in: laLine, terms: PassageSearch.terms(plainSalam)) == NSRange(location: 0, length: 5))
    #expect(try PassageSearch.range(in: laLine, terms: PassageSearch.terms(plainAllah)) == NSRange(location: 12, length: 1))
    // "la" is the lam-alef inside "as-salam", then the one that ends the line, in both directions.
    for la in [PassageSearch.terms("\u{FEFB}"), PassageSearch.terms("\u{644}\u{627}")] {
        let first = try PassageSearch.range(in: laLine, terms: la)
        #expect(first == NSRange(location: 3, length: 1))
        let second = try PassageSearch.range(in: laLine, terms: la, after: first)
        #expect(second == NSRange(location: 14, length: 1))
        #expect(try PassageSearch.range(in: laLine, terms: la, after: second) == nil)
        #expect(try PassageSearch.range(in: laLine, terms: la, direction: .backward) == second)
        #expect(try PassageSearch.range(in: laLine, terms: la, after: second, direction: .backward) == first)
        #expect(try PassageSearch.range(in: laLine, terms: la, after: first, direction: .backward) == nil)
    }
    // A match that begins or ends inside a ligature covers the whole character: "lam", the end of "as-salam".
    #expect(try PassageSearch.range(in: laLine, terms: PassageSearch.terms("\u{644}\u{627}\u{645}")) == NSRange(location: 3, length: 2))
    // After a character of two UTF-16 units, and on a page that also hyphenates a word at a line end.
    #expect(try PassageSearch.range(in: "🐈 " + laLine, terms: PassageSearch.terms(pdfKitSalam)) == NSRange(location: 3, length: 5))
    let hyphenated = "machine learn-\ning " + laLine
    #expect(try PassageSearch.range(in: hyphenated, terms: PassageSearch.terms("learning")) == NSRange(location: 8, length: 10))
    #expect(try PassageSearch.range(in: hyphenated, terms: PassageSearch.terms(pdfKitSalam)) == NSRange(location: 19, length: 5))
    #expect(try PassageSearch.range(in: hyphenated, terms: PassageSearch.terms("\u{FDF2}")) == NSRange(location: 31, length: 1))
    // A word that is not on the line is still not found.
    #expect(try PassageSearch.range(in: laLine, terms: PassageSearch.terms("\u{645}\u{62D}\u{645}\u{648}\u{62F}")) == nil)

    // The copy Find searches beside the page: each ligature written as its letters, every letter at
    // the ligature's offset in the page. A page with no ligature and no joined hyphen has no copy.
    let laCopy = SearchEngine.joiningLineEndHyphensWithOffsets("🐈 \u{FEFB}b \u{FDF2}")
    #expect(laCopy.map { scalars($0.joined) } == scalars("🐈 \u{644}\u{627}b \(plainAllah)"))
    #expect(laCopy?.offsets == [0, 1, 2, 3, 3, 4, 5, 6, 6, 6, 6])
    let bothCopy = SearchEngine.joiningLineEndHyphensWithOffsets("learn-\ning \u{FEFC}.")
    #expect(bothCopy.map { scalars($0.joined) } == scalars("learning \u{644}\u{627}."))
    #expect(bothCopy?.offsets == [0, 1, 2, 3, 4, 7, 8, 9, 10, 11, 11, 12])
    #expect(SearchEngine.joiningLineEndHyphensWithOffsets(ahmadLine)?.joined == nil)
    #expect(SearchEngine.joiningLineEndHyphensWithOffsets(yawmLine)?.joined == nil)

    // Library search: the excerpt is cut around a ligature word too, pasted or typed, and the word
    // in it is found again for its emphasis in the list of results.
    let late = item(title: "Paper A3", pages: [.init(number: 9, text: filler + laLine)])
    for query in [pdfKitSalam, plainSalam, "\u{FDF2}", plainAllah] {
        let hit = SearchEngine.search(query, in: [late]).first
        #expect(hit?.pageNumber == 9, "\(scalars(query))")
        #expect(hit.map { scalars($0.excerpt).contains(scalars(plainSalam)) } == true, "\(scalars(query))")
        #expect(hit.map { scalars($0.excerpt).contains(scalars(plainAllah)) } == true, "\(scalars(query))")
        let emphasis = try hit.flatMap { try PassageSearch.range(in: $0.excerpt, terms: PassageSearch.terms(query)) }
        #expect(emphasis != nil, "\(scalars(query))")
    }
    // An excerpt cut around another word shows the page as it is written, ligatures included, and
    // the ligature word is still found in it.
    let alaykum = SearchEngine.search(plainAlaykum, in: [late]).first
    #expect(alaykum.map { scalars($0.excerpt).contains(scalars(laLine)) } == true)
    #expect(try alaykum.flatMap { try PassageSearch.range(in: $0.excerpt, terms: PassageSearch.terms(pdfKitSalam)) }?.length == 5)
}

@Test func tagFilterTextFindsExactlyThatTag() {
    for tag in ["taxes", "to read", "2025", "Machine Learning", "say \"hi\"", "\u{201C}Best of\u{201D}", "a\u{00AB}b c", "c++"] {
        guard let filter = SearchQuery.tagFilter(for: tag) else { Issue.record("no filter for \(tag)"); continue }
        let parsed = SearchQuery(filter)
        #expect(parsed.tags == [SearchEngine.normalize(tag)], "\(tag) -> \(filter)")
        #expect(parsed.terms.isEmpty && parsed.types.isEmpty && parsed.validationMessage == nil, "\(tag) -> \(filter)")
        let tagged = SearchDocument(id: UUID(), title: "Tagged", context: "", tags: [tag], kind: .pdf, pages: [], capturedAt: .now)
        let other = SearchDocument(id: UUID(), title: "Other " + tag, context: tag, tags: ["else"], kind: .pdf, pages: [], capturedAt: .now)
        #expect(SearchEngine.search(filter, in: [tagged, other]).map(\.id) == [tagged.id], "\(tag) -> \(filter)")
    }
    #expect(SearchQuery.tagFilter(for: "taxes") == "#taxes")
    #expect(SearchQuery.tagFilter(for: " to read ") == "#\"to read\"")
    #expect(SearchQuery.tagFilter(for: "   ") == nil)
}

@Test func repeatedTagSuggestionsPreserveTheFirstSpellingAndFrequency() {
    let first = "Cafe\u{301}"
    let tags = [first, "Else", "東京", "café", "東京", "Else", first, "東京", "Tokyo", "東京", "\u{AD}"]
    let counts = SearchSuggestions.TagCounts(tags)
    let all = SearchSuggestions.tagCompletions(for: "#") { counts }
    #expect(all.map(\.tag) == ["東京", first, "Else", "Tokyo"])
    #expect(all.dropFirst().first?.tag.utf8.elementsEqual(first.utf8) == true)
    let filtered = SearchSuggestions.tagCompletions(for: "#CAFE #", limit: 2) { counts }
    #expect(filtered.map(\.completion) == ["#CAFE #東京 ", "#CAFE #Else "])
}

@Test func tagSuggestionsCompleteTheHashWordBeingTyped() {
    let tags = ["reading", "Reading", "receipts", "to read", "taxes", "re"]
    let offered = SearchSuggestions.tagCompletions(for: "tax #re", tags: tags)
    #expect(offered.map(\.tag) == ["reading", "receipts"])
    #expect(offered.map(\.completion) == ["tax #reading ", "tax #receipts "])
    #expect(SearchSuggestions.tagCompletions(for: "#to", tags: tags).map(\.completion) == ["#\"to read\" "])
    #expect(SearchSuggestions.tagCompletions(for: "#", tags: tags).count == 5)
    #expect(SearchSuggestions.tagCompletions(for: "#", tags: tags, limit: 2).map(\.tag) == ["reading", "re"])
    #expect(SearchSuggestions.tagCompletions(for: "#RE", tags: tags).map(\.tag) == ["reading", "receipts"])
    for text in ["", "re", "#reading ", "#taxes", "#\"to", "tax", "#zzz", "a#re"] {
        #expect(SearchSuggestions.tagCompletions(for: text, tags: tags).isEmpty, "\(text)")
    }
    // Every completion is a search the parser reads as that one tag after the earlier words.
    for completion in SearchSuggestions.tagCompletions(for: "tax #", tags: tags) {
        let parsed = SearchQuery(completion.completion)
        #expect(parsed.terms == ["tax"] && parsed.tags == [SearchEngine.normalize(completion.tag)])
    }
}

@Test func tagSuggestionsSkipActiveFiltersBeforeApplyingTheLimit() {
    let counts = SearchSuggestions.TagCounts(["cafe", "Café", "CAFE", "camera bag", "Camera Bag", "camera"])
    let head = "after:2026-01-01  #Café\t#«Camera  bag»\n"
    let offered = SearchSuggestions.tagCompletions(for: head + "#ca", limit: 1) { counts }
    #expect(offered.map(\.completion) == [head + "#camera "])
    for option in offered {
        #expect(SearchQuery(option.completion).tags == ["cafe", "camera bag", "camera"])
    }
    #expect(SearchSuggestions.tagCompletions(for: head + "#camera #") { counts }.isEmpty)
    // A hash in a phrase or in the middle of a word is not a filter.
    for literal in ["\"#Café\" ", "map#cafe ", "«#camera bag» "] {
        let tags = SearchSuggestions.tagCompletions(for: literal + "#ca") { counts }
        #expect(tags.map(\.tag) == ["cafe", "camera bag", "camera"])
    }
}

@Test func suggestionLimitCountsOnlyUsableFiltersInRankOrder() {
    let blocked = "Read \"all\" “words” «copy»"
    let tags = Array(repeating: blocked, count: 5) +
        ["READ", "Read", "read", "Read 10", "read 10", "Read 2", "READ 2", "Reading"]
    let counts = SearchSuggestions.TagCounts(tags)
    #expect(SearchQuery.tagFilter(for: blocked) == nil)
    let head = "«Résumé»  "
    let offered = SearchSuggestions.tagCompletions(for: head + "#read", limit: 2, counts: { counts })
    #expect(offered.map(\.tag) == ["Read 2", "Read 10"])
    for choice in offered {
        #expect(choice.completion.hasPrefix(head))
        #expect(SearchQuery(choice.completion).tags == [SearchEngine.normalize(choice.tag)])
    }
    #expect(SearchSuggestions.tagCompletions(for: "#r", limit: 1, counts: { counts }).map(\.tag) == ["READ"])
    #expect(SearchSuggestions.tagCompletions(for: "#reading", counts: { counts }).isEmpty)
}

@Test func anIncompletePhraseDoesNotOfferToReplaceItsLastHashWord() {
    var requests = 0
    func counts() -> SearchSuggestions.TagCounts {
        requests += 1
        return .init(["reading", "to read"])
    }
    for opening in ["\"", "“", "”", "„", "«", "»"] {
        for start in ["", "#"] {
            let query = "🗂 \(start)\(opening)some words\n#re"
            #expect(!SearchQuery(query).tags.contains("re"))
            #expect(SearchSuggestions.tagCompletions(for: query, counts: counts).isEmpty)
        }
    }
    for query in ["\"a “nested” #re", "«a \"quoted\" word #", "notes #\"to #re"] {
        #expect(SearchSuggestions.tagCompletions(for: query, counts: counts).isEmpty)
    }
    #expect(requests == 0)
    for head in ["\"some words\" ", "„two words“\n", "«a “quote”» ", "12\" vinyl ", "#\"to read\" "] {
        let options = SearchSuggestions.tagCompletions(for: head + "#re", counts: counts)
        #expect(options.map(\.completion) == [head + "#reading "])
        #expect(SearchQuery(head + "#reading ").tags.last == "reading")
    }
    #expect(requests == 5)
}

/// A library's tags are counted once, and the count is asked of for each #word typed. It is asked
/// for only when the text ends in a #word that is not quoted: a # earlier in the text, or a last
/// word that only holds one, does not ask for it. Counted once, the tags complete each #word as
/// they do when they are counted for each question: most used first, as their first PDF spells
/// them, quoted where a filter needs it, and no more than the limit.
@Test func countedTagsAreAskedForOnlyWhileAHashWordIsTyped() {
    let tags = ["Taxes", "taxes", "tax returns", "TAXES", "Tax Returns", "tariffs", "tables", "to read", "2025"]
    let counted = SearchSuggestions.TagCounts(tags)
    var asked = 0
    func counts() -> SearchSuggestions.TagCounts {
        asked += 1
        return counted
    }
    for text in ["", "ta", "#taxes rep", "#taxes ", "notes #ta x", "a#ta", "#\"tax", "#ta\u{201C}"] {
        #expect(SearchSuggestions.tagCompletions(for: text, counts: counts).isEmpty, "\(text)")
    }
    #expect(SearchSuggestions.tagCompletions(for: "#ta", limit: 0, counts: counts).isEmpty)
    #expect(asked == 0, "The tags were asked for \(asked) times for text that does not end in a #word")

    #expect(SearchSuggestions.tagCompletions(for: "#ta", counts: counts).map(\.completion)
            == ["#Taxes ", "#\"tax returns\" ", "#tables ", "#tariffs "])
    #expect(SearchSuggestions.tagCompletions(for: "notes #TA", counts: counts).map(\.completion)
            == ["notes #Taxes ", "notes #\"tax returns\" ", "notes #tables ", "notes #tariffs "])
    #expect(SearchSuggestions.tagCompletions(for: "#", limit: 3, counts: counts).map(\.tag) == ["Taxes", "tax returns", "2025"])
    #expect(SearchSuggestions.tagCompletions(for: "#taxes", counts: counts).isEmpty)
    #expect(asked == 4, "Four #words asked for the tags \(asked) times")
    for text in ["#", "#t", "#tax", "#TO", "#2", "#zzz", "tax #re"] {
        #expect(SearchSuggestions.tagCompletions(for: text, counts: counts) ==
                SearchSuggestions.tagCompletions(for: text, tags: tags), "\(text)")
    }
}

/// The examples Settings shows under Search tips are read as the tips say.
@Test func theSearchTipsShownInSettingsParseAsDescribed() {
    let tag = SearchQuery("#taxes")
    #expect(tag.tags == ["taxes"] && tag.terms.isEmpty && tag.validationMessage == nil)
    let quotedTag = SearchQuery("#\"to read\"")
    #expect(quotedTag.tags == ["to read"] && quotedTag.terms.isEmpty)
    let phrase = SearchQuery("\"annual report\"")
    #expect(phrase.terms == ["annual report"] && phrase.tags.isEmpty && phrase.validationMessage == nil)
    let utc = TimeZone(identifier: "UTC")!
    let after = SearchQuery("after:2026-01-31", timeZone: utc)
    #expect(after.capturedFrom == Date(timeIntervalSince1970: 1_769_817_600) && after.capturedBefore == nil && after.validationMessage == nil)
    let before = SearchQuery("before:2026-03-01", timeZone: utc)
    #expect(before.capturedBefore == Date(timeIntervalSince1970: 1_772_323_200) && before.capturedFrom == nil && before.validationMessage == nil)
    // Combined with ordinary words, as the footer says.
    let combined = SearchQuery("tide tables #taxes after:2026-01-31", timeZone: utc)
    #expect(combined.terms == ["tide", "tables"] && combined.tags == ["taxes"] && combined.capturedFrom != nil)
}
