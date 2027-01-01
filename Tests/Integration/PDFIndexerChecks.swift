import Foundation
import CryptoKit
import SheafCore
import SQLite3
import os

/// Stands in for PDFKit and Vision: treats a fixture file as text, one page per
/// form feed, and returns two pages per call so checkpoints are exercised.
private struct FixtureExtractor: TextExtracting {
    struct Unreadable: LocalizedError { var errorDescription: String? { "This fixture cannot be read." } }

    func extract(url: URL, kind: DocumentKind, startingAt: Int, indexedTextBytes: Int) async throws -> ExtractionResult {
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        guard !text.contains("UNREADABLE") else { throw Unreadable() }
        let all = text.split(separator: "\u{0C}", omittingEmptySubsequences: false).map(String.init)
        let end = min(all.count, startingAt + 2)
        let pages = (startingAt..<end).map { ExtractedPage(number: $0 + 1, text: all[$0]) }
        return ExtractionResult(pages: pages, notice: nil, totalPages: all.count, nextPage: end < all.count ? end : nil)
    }
}

/// Keeps the third PDF in extraction until the check releases it. Collections
/// from completed PDFs must already be visible during that unfinished work.
private actor ProgressiveFixtureExtractor: TextExtracting {
    private(set) var waitingForThird = false
    private var thirdReleased = false

    func releaseThird() { thirdReleased = true }

    func extract(url: URL, kind: DocumentKind, startingAt: Int, indexedTextBytes: Int) async throws -> ExtractionResult {
        if url.lastPathComponent == "C.pdf" {
            waitingForThird = true
            while !thirdReleased { try await Task.sleep(for: .milliseconds(20)) }
        }
        return try await FixtureExtractor().extract(url: url, kind: kind, startingAt: startingAt,
                                                     indexedTextBytes: indexedTextBytes)
    }
}

/// Exercises text extraction checkpoints, search, keyword analysis, and
/// automatic collections against the real page-text store and search index,
/// with synthetic text standing in for PDF pages.
@MainActor
enum PDFIndexerChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(description: message) }
    }

    private static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private static func open(_ library: URL, suite: String) throws -> (PDFLibraryStore, PDFLibraryIndexer) {
        let store = try PDFLibraryStore(storageDirectory: library)
        let preferences = UserDefaults(suiteName: suite)!
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
                                        workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: preferences,
                                        extractor: FixtureExtractor(), batchPause: .milliseconds(1))
        return (store, indexer)
    }

    private static func batchWritesAreAtomic(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("Batch.sqlite")
        let store = PageTextStore(url: url)
        let empty = try await store.begin(from: nil)
        let start = try await store.append([], to: empty)
        let pages = ["cafe\u{301}\0🌲", "", "Oak", "", "Oak"].enumerated().map {
            ExtractedPage(number: $0.offset + 1, text: $0.element)
        }
        func execute(_ sql: String) throws {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            try require(sqlite3_open_v2(start.databaseURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "Could not check the batch fixture")
        }
        try execute("""
            CREATE TRIGGER stop_batch BEFORE INSERT ON pages WHEN NEW.number=3
            BEGIN SELECT RAISE(ABORT,'Stop after the third body'); END;
            """)
        do {
            _ = try await store.append(pages, to: start)
            throw Failure(description: "A failed page mapping reported success")
        } catch PageTextError.unavailable {}
        try execute("DROP TRIGGER stop_batch")
        do {
            var db: OpaquePointer?, query: OpaquePointer?
            defer { sqlite3_finalize(query); sqlite3_close(db) }
            let counts = "SELECT (SELECT COUNT(*) FROM bodies),(SELECT COUNT(*) FROM pages),(SELECT COUNT(*) FROM revisions)"
            try require(sqlite3_open_v2(start.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK &&
                        sqlite3_prepare_v2(db, counts, -1, &query, nil) == SQLITE_OK && sqlite3_step(query) == SQLITE_ROW &&
                        sqlite3_column_int(query, 0) == 0 && sqlite3_column_int(query, 1) == 0 &&
                        sqlite3_column_int(query, 2) == 2, "A failed batch changed the two empty checkpoints")
        }
        let saved = try await store.append(pages, to: start)
        guard let snapshot = try await PageTextStore(url: url).snapshot(revision: saved.revision) else {
            throw Failure(description: "Could not reopen the batch")
        }
        let result = try PageTextReader(snapshot).window(startingAt: 0)
        try require(result == pages && result.map { Data($0.text.utf8) } == pages.map { Data($0.text.utf8) } &&
                    snapshot.textBytes == pages.reduce(0) { $0 + $1.text.utf8.count } && snapshot.hasReadableText,
                    "Batch lost page numbers, text or totals")
        print("PASS: a failed page mapping rolls back the batch and a retry preserves every page")
    }

    private static func rereadRepairsSharedText(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = PageTextStore(url: root.appendingPathComponent("Reread.sqlite"))
        let pages = [ExtractedPage(number: 1, text: "Maple"), .init(number: 2, text: ""), .init(number: 3, text: "Maple")]
        let source = try await store.append(pages, to: store.begin(from: nil))
        do {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            let damage = """
                UPDATE bodies SET body=x'626164' WHERE digest=(SELECT digest FROM pages WHERE number=1);
                CREATE TRIGGER protect_empty BEFORE UPDATE ON bodies WHEN length(OLD.body)=0
                BEGIN SELECT RAISE(ABORT,'Updated a healthy shared body'); END;
                """
            try require(sqlite3_open_v2(source.databaseURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_exec(db, damage, nil, nil, nil) == SQLITE_OK && sqlite3_changes(db) == 1,
                        "Could not damage the shared text fixture")
        }
        let reader = try PageTextReader(source)
        func requireDamage() throws {
            do {
                _ = try reader.page(1)
                throw Failure(description: "Read damaged text before a successful retry")
            } catch PageTextError.invalidCheckpoint {}
        }
        try requireDamage()
        let empty = try await store.begin(from: nil)
        do {
            _ = try await store.append([pages[0], pages[2]], to: empty)
            throw Failure(description: "Accepted a gap during a retry")
        } catch PageTextError.invalidCheckpoint {}
        try requireDamage()
        let retry = try await store.append(pages, to: empty)
        let previous = try reader.window(startingAt: 0)
        let current = try PageTextReader(retry).window(startingAt: 0)
        try require(previous == pages && current == pages && source.generation != retry.generation,
                    "A full reread left shared text unreadable")
        print("PASS: rereading restores shared text on commit and leaves healthy bodies unchanged")
    }

    private static func savedPageTotalsMustBeValid(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = PageTextStore(url: root.appendingPathComponent("Totals.sqlite"))
        let empty = try await store.begin(from: nil)
        let page = try await store.append([ExtractedPage(number: 1, text: "One")], to: empty)
        func change(_ sql: String) throws {
            var connection: OpaquePointer?
            defer { sqlite3_close(connection) }
            try require(sqlite3_open_v2(page.databaseURL.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK && sqlite3_changes(connection) == 1,
                        "Could not set up the saved page totals")
        }
        func update(_ values: String) throws {
            try change("UPDATE revisions SET \(values) WHERE revision='\(page.revision)'")
        }
        for fault in ["count=1.5", "count='x'", "bytes=3.5", "bytes='x'", "readable=2", "readable=0.5",
                      "count=0", "bytes=0", "count=2", "count=\(Int.max)"] {
            try update(fault)
            do {
                _ = try await store.snapshot(revision: page.revision)
                throw Failure(description: "Accepted a damaged saved page total: \(fault)")
            } catch PageTextError.invalidCheckpoint {}
            try update("count=1,bytes=3,readable=1")
        }
        let restored = try await store.snapshot(revision: page.revision)
        let zero = try await store.snapshot(revision: empty.revision)
        try require(restored?.count == 1 && restored?.textBytes == 3 && restored?.hasReadableText == true &&
                    zero?.count == 0, "Valid page totals did not reopen")

        try change("UPDATE pages SET number=10000 WHERE number=1")
        try update("count=10000")
        guard let sparse = try await store.snapshot(revision: page.revision) else {
            throw Failure(description: "Missing synthetic Find fixture")
        }
        do {
            _ = try await PDFPassageFinder().matchCounts(snapshot: sparse, query: "One")
            throw Failure(description: "Find reported counts over missing pages")
        } catch PageTextError.invalidCheckpoint {}
        print("PASS: saved page totals reject wrong types, impossible sizes and missing last pages, and Find rejects gaps")
    }

    private static func resumeRequiresEverySavedPage(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func change(_ database: URL, _ sql: String) throws {
            var connection: OpaquePointer?
            defer { sqlite3_close(connection) }
            try require(sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK && sqlite3_changes(connection) == 1,
                        "Could not change the synthetic page mapping")
        }
        func count(_ database: URL, _ table: String) throws -> Int64 {
            var connection: OpaquePointer?, statement: OpaquePointer?
            defer { sqlite3_finalize(statement); sqlite3_close(connection) }
            try require(sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK &&
                        sqlite3_prepare_v2(connection, "SELECT COUNT(*) FROM \(table)", -1, &statement, nil) == SQLITE_OK &&
                        sqlite3_step(statement) == SQLITE_ROW, "Could not count stored \(table)")
            return sqlite3_column_int64(statement, 0)
        }

        let faults = ["number=7", "number=0", "number=1.5", "digest='missing'"]
        for (index, fault) in faults.enumerated() {
            let store = PageTextStore(url: root.appendingPathComponent("Pages\(index).sqlite"))
            let pages = (1...3).map { ExtractedPage(number: $0, text: "Page \($0)") }
            let source = try await store.append(pages, to: store.begin(from: nil))
            let database = source.databaseURL
            try change(database, "UPDATE pages SET \(fault) WHERE number=2")
            let revisions = try count(database, "revisions")
            do {
                _ = try await store.begin(from: source)
                throw Failure(description: "Resumed after a missing page with \(fault)")
            } catch PageTextError.invalidCheckpoint {}
            let reader = try PageTextReader(source)
            let first = try reader.page(1)
            do {
                _ = try reader.page(2)
                throw Failure(description: "A missing page returned a row from a previous lookup")
            } catch PageTextError.invalidCheckpoint {}
            let last = try reader.page(3), again = try reader.page(1)
            try require(first == again && last.number == 3, "A failed lookup affected later reads")
            try require(try count(database, "revisions") == revisions && count(database, "pages") == 3 &&
                        first.text == "Page 1" && last.text == "Page 3", "An incomplete copy left changes")
        }

        // A shorter checkpoint can share a generation with later pages, and bodies can repeat.
        let store = PageTextStore(url: root.appendingPathComponent("Shared.sqlite"))
        let empty = try await store.begin(from: nil)
        let pages = ["", "Same", "Same"].enumerated().map { ExtractedPage(number: $0.offset + 1, text: $0.element) }
        let prefix = try await store.append(pages, to: empty)
        _ = try await store.append([ExtractedPage(number: 4, text: "Later")], to: prefix)
        let zero = try await store.begin(from: empty)
        let copy = try await store.begin(from: prefix)
        let saved = try PageTextReader(copy).window(startingAt: 0)
        try require(zero.count == 0 && saved.map(\.text) == ["", "Same", "Same"],
                    "Resuming an earlier checkpoint changed the saved prefix")
        print("PASS: resuming requires every saved page and body and preserves valid earlier checkpoints")
    }

    private static func savedTextFollowsLiveContents(root: URL) async throws {
        let suite = "Sheaf.TextOwnership." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (store, indexer) = try open(root, suite: suite)
        indexer.pause()
        let pages = PageTextStore(url: root.appendingPathComponent("PageText.sqlite"))
        func file(_ hash: String) throws -> PDFFileObservation {
            try PDFFileObservation(relativePath: "Saved.pdf", sha256: String(repeating: hash, count: 64), byteCount: 32)
        }
        store.reconcile(observed: [try file("a")], scanIsComplete: true)
        guard let document = store.documents.first else { throw Failure(description: "No saved-text PDF") }
        let first = try await pages.append([ExtractedPage(number: 1, text: "One")], to: pages.begin(from: nil))
        let next = try await pages.append([ExtractedPage(number: 2, text: "Two")], to: first)
        func install(_ revision: String) throws {
            try require(store.saveProcessing(progressOf: document, textRevision: revision, message: "Reading"),
                        "Could not save the text revision")
        }

        // Start on the main actor up to the database hop. Change the record before this
        // actor can resume the read. No timing or fake database is involved.
        try install(first.revision)
        let advancing = Task.immediate { try await indexer.textSnapshot(for: document) }
        try install(next.revision)
        let result = try await advancing.value
        try require(result?.revision == next.revision && result?.count == 2, "An append returned an obsolete snapshot")

        let replacing = Task.immediate { try await indexer.textSnapshot(for: document) }
        store.reconcile(observed: [try file("b")], scanIsComplete: true)
        try require(document.textRevision == nil && document.sha256 == String(repeating: "b", count: 64),
                    "The replacement did not invalidate the old text")
        try require(try await replacing.value == nil, "A replacement PDF received its predecessor’s text")

        try install("absent")
        let cancelled = Task.immediate { try await indexer.textSnapshot(for: document) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw Failure(description: "A cancelled page lookup finished normally")
        } catch is CancellationError {}
        try require(document.textRevision == "absent", "A cancelled lookup changed the PDF")
        let missing = try await indexer.textSnapshot(for: document)
        try require(missing == nil && document.textRevision == nil && document.processingState == .queued,
                    "A genuine missing revision did not queue the PDF")

        await indexer.stop()
        store.reconcile(observed: [], scanIsComplete: true)
        try require(await store.removeMissing() == 1, "The test PDF was not forgotten")
        try require(try await indexer.textSnapshot(for: document) == nil, "A forgotten PDF still supplied text")
        print("PASS: page lookups follow appends, reject replacement and forgotten PDFs, and recover only live missing text")
    }

    private static func verifiedPageDigests(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = PageTextStore(url: root.appendingPathComponent("Source.sqlite"))
        let samples = ["plain text", "", "e\u{301}", "é", "🍃\0Oak", "\u{FEFF}Willow", "\u{FEFF}"]
        let pages = samples.enumerated().map { ExtractedPage(number: $0.offset + 1, text: $0.element) }
        let saved = try await store.append(pages, to: store.begin(from: nil))
        let reader = try PageTextReader(saved)
        let digest = String(repeating: "a", count: 64)
        let evidence = [(1, "plain"), (1, "text"), (4, "é"), (1, "plain text")].map { number, quote in
            KeywordEvidence(term: quote, label: quote, score: 1, pageNumber: number, snippet: quote, source: "text")
        }
        var insights = DocumentInsights(originalSHA256: digest, keywords: evidence, sampledPages: 2, totalPages: samples.count)
        try reader.validate(insights, originalSHA256: digest)
        insights.keywords[1].snippet = "é"
        do {
            try reader.validate(insights, originalSHA256: digest)
            try require(false, "An invalid second quote on the same page was accepted")
        } catch SyncRecordError.invalidRecord { }
        insights.keywords = evidence
        try reader.validate(insights, originalSHA256: digest)
        print("PASS: every keyword quote is checked against its own saved page, including repeated pages")
        for number in 1...samples.count {
            let (page, digest) = try reader.verifiedPage(number)
            let plain = try reader.page(number)
            try require(page.number == number && page.text.utf8.elementsEqual(plain.text.utf8) &&
                        (digest == nil || digest == PDFPassageFinder.digest(plain.text)), "The reader returned an unrelated digest")
            if number == 1 { try require(digest != nil, "A plain page was verified but its digest was lost") }
        }
        let index = PersistentSearchIndex(url: root.appendingPathComponent("Search.sqlite"))
        let pdf = SearchDocument(id: UUID(), title: "Tree", context: "", tags: [], kind: .pdf, pages: [], capturedAt: .now)
        try await index.update(id: pdf.id, revision: "json", encodedPages: JSONEncoder().encode(pages))
        try await index.update(id: pdf.id, snapshot: saved)
        let hits = try await index.search("oak", metadata: [pdf], expectedRevisions: [pdf.id: saved.revision])
        try require(hits.first?.pageNumber == 5 && hits.first?.excerpt == samples[4], "A verified update changed the source page")
        print("PASS: a saved page shares a digest only for the exact text read by search")
    }

    private static func savedPageDigestFormat() throws {
        // Previous versions formatted each byte separately, including leading zeroes.
        let samples = ["", "e\u{301} 🗺️", "é", "one\0two\r\n"] + (0..<256).map { "Page \($0)" }
        var leadingZero = false
        for text in samples {
            let data = Data(text.utf8)
            let saved = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            leadingZero = leadingZero || saved.hasPrefix("0")
            try require(PageTextDigest.hex(data) == saved && PDFPassageFinder.digest(text) == saved,
                        "A page no longer has the digest saved by earlier versions")
        }
        try require(leadingZero, "The page fixtures did not cover a leading zero")
        print("PASS: page storage and Find retain the saved lowercase digest format for exact UTF-8 bytes")
    }

    private static func matchedPageText(root: URL) async throws {
        let store = PageTextStore(url: root.appendingPathComponent("MatchedPage.sqlite"))
        let finder = PDFPassageFinder()
        let prefix = "Orchard\n" + String(repeating: "A long line before the match.\n", count: 50)
        let line = "🌳 Orchard 4826\nApril 18, 2026"
        let body = prefix + line
        func snapshot(_ text: String) async throws -> PageTextSnapshot {
            let pages = [ExtractedPage(number: 1, text: "Another page"), ExtractedPage(number: 2, text: text)]
            return try await store.migrate(revision: UUID().uuidString, encodedPages: JSONEncoder().encode(pages))
        }
        let original = try await snapshot(body)
        guard let first = try await finder.find(snapshot: original, query: "orchard", startingPage: 1,
                                                after: nil, direction: .forward),
              let second = try await finder.find(snapshot: original, query: "orchard", startingPage: 1,
                                                 after: first.cursor, direction: .forward) else {
            throw Failure(description: "The two reference lines were not found")
        }
        let page = try await finder.pageText(for: second, snapshot: original)
        try require(page.text == body && page.passage.cursor.page == 2 &&
                    page.passage.cursor.range.location == (prefix + "🌳 ").utf16.count,
                    "Page text lost the line breaks, page or exact occurrence")
        let selection = (body as NSString).range(of: line)
        let caret = NSRange(location: selection.location, length: 0)
        let sourceTitle = "Trees & fruit — Étude"
        let citation = "\n\n— Trees & fruit — Étude, p. 2"
        try require(page.quote(selection: selection) == line && page.copyText(selection: selection) == line &&
                    page.copyText(selection: selection, sourceTitle: sourceTitle) == line + citation,
                    "Saving or copying changed the selected lines, title or page number")
        try require(page.quote(selection: caret) == second.excerpt && page.copyText(selection: caret) == second.excerpt &&
                    page.copyText(selection: caret, sourceTitle: sourceTitle) == second.excerpt + citation,
                    "Without a selection, saving and copying must use Find’s excerpt")
        let broken = NSRange(location: selection.location + 1, length: 1)
        try require(page.quote(selection: broken) == nil && page.copyText(selection: broken) == nil &&
                    page.copyText(selection: broken, sourceTitle: sourceTitle) == nil,
                    "A partial surrogate pair was saved or copied")
        // A replacement with the same page number, length, term and offset is still a different page.
        let changed = try await snapshot(prefix + line.replacingOccurrences(of: "4826", with: "4827"))
        do {
            _ = try await finder.pageText(for: second, snapshot: changed)
            throw Failure(description: "A match from a different page revision was accepted")
        } catch PageTextError.superseded {}
        let wrapped = try await finder.find(snapshot: original, query: "orchard", startingPage: 2,
                                            after: second.cursor, direction: .forward, wraps: true)
        try require(wrapped?.cursor == first.cursor && wrapped?.wrapped == true, "Comparison changed Find's cursor")
        print("PASS: Find verifies the page, preserves quotes with or without a citation and rejects same-length replacements")
    }

    /// Find's excerpt is a slice of the page that begins and ends with whole words, and saving or
    /// copying with nothing selected uses it. A match longer than the excerpt is quoted whole.
    private static func findExcerptKeepsWholeWords(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Six-letter words and single spaces: the match is 140 characters in, and each cut, 80
        // characters before the match and 400 in all, falls inside a word ("word|09" and "word6|6").
        let words = (1...80).map { $0 == 21 ? "quince" : String(format: "word%02d", $0) }
        let text = words.joined(separator: " ")
        let snapshot = try await PageTextStore(url: root.appendingPathComponent("FindExcerpt.sqlite"))
            .migrate(revision: UUID().uuidString, encodedPages: JSONEncoder().encode([ExtractedPage(number: 1, text: text)]))
        let finder = PDFPassageFinder()
        guard let passage = try await finder.find(snapshot: snapshot, query: "quince", startingPage: 1,
                                                  after: nil, direction: .forward) else {
            throw Failure(description: "Find did not find the word")
        }
        let expected = words[9...64].joined(separator: " ")
        try require(passage.excerpt == expected, "Find's excerpt did not begin and end with whole words: \(passage.excerpt)")
        try require(text.contains(" " + passage.excerpt + " ") && passage.excerpt.contains(passage.matchedText),
                    "Find's excerpt was not a slice of the page holding the match")
        let page = try await finder.pageText(for: passage, snapshot: snapshot)
        let caret = NSRange(location: passage.cursor.range.location, length: 0)
        try require(page.quote(selection: caret) == expected && page.copyText(selection: caret) == expected &&
                    page.copyText(selection: caret, sourceTitle: "Orchard") == expected + "\n\n— Orchard, p. 1",
                    "Without a selection, saving and copying did not use Find's whole-word excerpt")
        // A quoted match of 356 characters runs past the end of the 400-character excerpt, which
        // stays bounded, so saving and copying quote the match itself.
        let phrase = words[9...59].joined(separator: " ")
        guard let long = try await finder.find(snapshot: snapshot, query: "\"\(phrase)\"", startingPage: 1,
                                               after: nil, direction: .forward) else {
            throw Failure(description: "Find did not find the long quoted phrase")
        }
        let longPage = try await finder.pageText(for: long, snapshot: snapshot)
        let longCaret = NSRange(location: long.cursor.range.location, length: 0)
        try require(long.matchedText == phrase && long.excerpt.count <= 400 && text.hasPrefix(long.excerpt) &&
                    longPage.quote(selection: longCaret) == phrase,
                    "A match longer than Find's excerpt was not quoted whole, or the excerpt grew past 400 characters")
        print("PASS: Find's excerpt begins and ends with whole words, and saving or copying with nothing selected uses it")
    }

    private static func findContinuesAcrossTheEnds(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pages = [ExtractedPage(number: 1, text: "Opening page about lighthouse keepers."),
                     ExtractedPage(number: 2, text: "Middle page about tidal charts and a harbour."),
                     ExtractedPage(number: 3, text: "Closing page about tidal currents.")]
        let snapshot = try await PageTextStore(url: root.appendingPathComponent("FindText.sqlite"))
            .migrate(revision: UUID().uuidString, encodedPages: JSONEncoder().encode(pages))
        let finder = PDFPassageFinder()
        let wrapped = try await finder.find(snapshot: snapshot, query: "lighthouse", startingPage: 3, after: nil,
                                            direction: .forward, wraps: true)
        try require(wrapped?.cursor.page == 1 && wrapped?.wrapped == true,
                    "Find from page 3 did not continue from the beginning: \(String(describing: wrapped?.cursor))")
        let unwrapped = try await finder.find(snapshot: snapshot, query: "lighthouse", startingPage: 3, after: nil,
                                              direction: .forward, wraps: false)
        try require(unwrapped == nil, "Find without wrapping searched before its starting page")
        let nowhere = try await finder.find(snapshot: snapshot, query: "zeppelin", startingPage: 2, after: nil,
                                            direction: .forward, wraps: true)
        try require(nowhere == nil, "A word on no page matched after wrapping")
        let onStart = try await finder.find(snapshot: snapshot, query: "tidal", startingPage: 2, after: nil,
                                            direction: .forward, wraps: true)
        try require(onStart?.cursor.page == 2 && onStart?.wrapped == false, "A match on the starting page was marked wrapped")
        let last = try await finder.find(snapshot: snapshot, query: "tidal", startingPage: 2, after: onStart?.cursor,
                                         direction: .forward, wraps: true)
        try require(last?.cursor.page == 3 && last?.wrapped == false, "Next did not reach the last match")
        let again = try await finder.find(snapshot: snapshot, query: "tidal", startingPage: 3, after: last?.cursor,
                                          direction: .forward, wraps: true)
        try require(again?.cursor == onStart?.cursor && again?.wrapped == true,
                    "Next after the last match did not return the first, marked wrapped")
        let backward = try await finder.find(snapshot: snapshot, query: "tidal", startingPage: 2, after: onStart?.cursor,
                                             direction: .backward, wraps: true)
        try require(backward?.cursor == last?.cursor && backward?.wrapped == true,
                    "Previous before the first match did not continue from the end")
        guard let only = try await finder.find(snapshot: snapshot, query: "harbour", startingPage: 1, after: nil,
                                               direction: .forward, wraps: true) else {
            throw Failure(description: "The only match was not found")
        }
        let same = try await finder.find(snapshot: snapshot, query: "harbour", startingPage: 2, after: only.cursor,
                                         direction: .forward, wraps: true)
        try require(only.cursor.page == 2 && !only.wrapped && same?.cursor == only.cursor && same?.wrapped == true,
                    "Next on the only match did not return that same match, marked wrapped")
        let sameBackward = try await finder.find(snapshot: snapshot, query: "harbour", startingPage: 2, after: only.cursor,
                                                 direction: .backward, wraps: true)
        try require(sameBackward?.cursor == only.cursor && sameBackward?.wrapped == true,
                    "Previous on the only match did not return that same match, marked wrapped")
        let stopsAtEnd = try await finder.find(snapshot: snapshot, query: "harbour", startingPage: 2, after: only.cursor,
                                               direction: .forward, wraps: false)
        try require(stopsAtEnd == nil, "Find without wrapping continued past the last page")
        print("PASS: find in a PDF continues from the beginning or the end, reports when it wrapped, and stops after one full pass")
    }

    /// A scan that cannot read a subfolder never marks a PDF missing, so a queued
    /// PDF that was taken out of the folder stays queued. Reading it may ask for
    /// one scan, not one after every scan.
    private static func vanishedQueuedPDFDoesNotRepeatScans(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let locked = files.appendingPathComponent("Locked"), outside = root.appendingPathComponent("Outside.pdf")
        let suite = "Sheaf.VanishedIndexerChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write("Open text. Open text.", to: files.appendingPathComponent("Open.pdf"))
        try write("Locked text. Locked text.", to: locked.appendingPathComponent("Private.pdf"))
        let (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files) && store.documents.count == 2, "Vanished-PDF fixtures were not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        guard getuid() != 0 else {
            await indexer.stop()
            print("SKIP: vanished-queued-PDF check needs a non-root user")
            return
        }
        indexer.pause()
        await indexer.waitUntilIdle()
        try write("Gone text. Gone text.", to: files.appendingPathComponent("Gone.pdf"))
        await store.scanFolder()
        guard let gone = store.documents.first(where: { $0.relativePath == "Gone.pdf" }) else {
            throw Failure(description: "Gone.pdf got no record")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        // Moving keeps the file's date, so putting it back later restores the same file.
        try FileManager.default.moveItem(at: files.appendingPathComponent("Gone.pdf"), to: outside)
        await store.scanFolder()
        try require(store.folderIssues.map(\.relativePath) == ["Locked"] && !gone.isMissing &&
                    gone.processingState == .queued, "The incomplete scan did not leave the vanished PDF queued")
        var scans = 0
        let forward = store.onScan
        store.onScan = { scans += 1; forward?() }
        indexer.resume()
        try await Task.sleep(for: .seconds(2))
        let scansInWindow = scans
        try require(scansInWindow >= 1, "A queued PDF that disappeared did not make the indexer ask for a scan")
        try require(scansInWindow <= 2, "A queued PDF that disappeared caused \(scansInWindow) scans in two seconds")
        try require(gone.processingState == .queued && gone.processingMessage == PDFFolder.FolderError.notAPDF.localizedDescription,
                    "The vanished PDF was not set aside: \(gone.processingState) \(gone.processingMessage ?? "nil")")
        // Set aside is not given up: after a later scan the PDF is tried again.
        try FileManager.default.moveItem(at: outside, to: files.appendingPathComponent("Gone.pdf"))
        await store.scanFolder()
        await indexer.waitUntilIdle()
        try require(gone.processingState == .ready && gone.textRevision != nil,
                    "A set-aside PDF was not tried again after a later scan: \(gone.processingState)")
        await indexer.stop()
        print("PASS: a queued PDF that disappeared does not cause repeated scans, and is tried again after a later scan")
    }

    private static func collectionsAppearDuringExtraction(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.ProgressiveIndexerChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for name in ["A", "B", "C"] {
            try write("Machine learning improves retrieval. Machine learning improves retrieval.",
                      to: files.appendingPathComponent(name + ".pdf"))
        }
        // Keep a distinct fourth document so the organizer's intentional
        // nearly-universal-vocabulary filter does not discard this topic.
        try write("Gardening compost planting. Gardening compost planting.", to: files.appendingPathComponent("D.pdf"))
        let store = try PDFLibraryStore(storageDirectory: library)
        let extractor = ProgressiveFixtureExtractor()
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
            workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
            extractor: extractor, batchPause: .milliseconds(1))
        indexer.pause()
        try require(await store.connectFolder(files), "Progressive indexing fixtures were not scanned")
        await indexer.waitUntilIdle()
        indexer.resume()
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await extractor.waitingForThird), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let waiting = await extractor.waitingForThird
        try require(waiting && indexer.pendingCount == 2 && indexer.isRunning,
                    "The progressive fixture did not keep its third PDF in extraction")
        let firstTwo = Set(store.documents.filter { ["A.pdf", "B.pdf"].contains($0.relativePath) }.map(\.id))
        // Regrouping can be scheduled after extraction starts. Keep C blocked
        // and require the topic to appear within the same ten-second deadline.
        while !indexer.smartCollections.contains(where: { $0.id == "machine learning" }),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let learning = indexer.smartCollections.first { $0.id == "machine learning" }
        try require(indexer.pendingCount == 2 && indexer.isRunning && learning.map { Set($0.members.keys) } == firstTwo,
                    "Automatic collections waited for the entire extraction backlog")
        try require(store.documents.filter { firstTwo.contains($0.id) }.allSatisfy(\.hasCurrentInsights),
                    "Completed PDFs lacked keyword analysis while another PDF was being read")
        let search = await indexer.search("retrieval")
        try require(Set(search.map(\.id)) == firstTwo && search.allSatisfy { $0.pageNumber == 1 },
                    "Completed PDFs were not searchable with page evidence during extraction")
        indexer.pause()
        await indexer.waitUntilIdle()
        try require(indexer.pendingCount == 2 && indexer.smartCollections.first { $0.id == "machine learning" }?.members.count == 2,
                    "Pausing discarded the incremental collection")
        await extractor.releaseThird()
        indexer.resume()
        await indexer.waitUntilIdle()
        try require(indexer.pendingCount == 0 && indexer.smartCollections.first { $0.id == "machine learning" }?.members.count == 3,
                    "Resuming did not extend the collection with the remaining PDF")
        await indexer.stop()
        print("PASS: automatic collections and searchable page evidence appear before the extraction backlog finishes, survive pause, and extend on resume")
    }

    private static func backgroundReadingNeverRequestsDownload(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.NoDownloadChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write("Cloud text. Cloud text.", to: files.appendingPathComponent("Cloud.pdf"))
        let downloaded = OSAllocatedUnfairLock(initialState: true)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        var services = PDFFolderFileServices.system
        services.isDownloaded = { _ in downloaded.withLock { $0 } }
        services.requestDownload = { _ in requests.withLock { $0 += 1 } }
        let store = try PDFLibraryStore(storageDirectory: library, fileServices: services)
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
            workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
            extractor: FixtureExtractor(), batchPause: .milliseconds(1))
        indexer.pause()
        try require(await store.connectFolder(files), "The download fixture was not scanned")
        await indexer.waitUntilIdle()
        try require(store.documents.contains { $0.relativePath == "Cloud.pdf" }, "The download fixture got no record")
        downloaded.withLock { $0 = false }
        indexer.resume()
        await indexer.waitUntilIdle()
        try require(requests.withLock { $0 } == 0, "Background reading asked for a download")
        let message = store.documents.first { $0.relativePath == "Cloud.pdf" }?.processingMessage
        try require(message == "Not on this device yet. Open it to download it from iCloud.",
                    "The PDF was not set aside with the not-on-this-device message: \(message ?? "nil")")
        do {
            _ = try await store.folder.open(relativePath: "Cloud.pdf")
            throw Failure(description: "Opening an undownloaded PDF did not fail")
        } catch PDFFolder.FolderError.notDownloaded {}
        try require(requests.withLock { $0 } == 1, "Opening from the reader did not request the download")
        await indexer.stop()
        print("PASS: background reading never asks for a download")
    }

    private static func reviewSurvivesWaitingForDownload(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.WaitingReview." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write("Recovered\u{0C}Banyan", to: files.appendingPathComponent("Cloud.pdf"))
        let downloaded = OSAllocatedUnfairLock(initialState: true)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        var services = PDFFolderFileServices.system
        services.isDownloaded = { _ in downloaded.withLock { $0 } }
        services.requestDownload = { _ in requests.withLock { $0 += 1 } }
        let warning = "Page 1 could not be read for search. The other pages can be searched."
        var revision = ""

        // Wait twice across launches, then finish from the saved page.
        for attempt in 0..<3 {
            downloaded.withLock { $0 = true }
            let store = try PDFLibraryStore(storageDirectory: library, fileServices: services)
            let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
                workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
                extractor: FixtureExtractor(), batchPause: .milliseconds(1))
            indexer.pause()
            try require(await store.connectFolder(files), "The review fixture was not scanned")
            await indexer.waitUntilIdle()
            guard let book = store.documents.first else { throw Failure(description: "No review fixture") }
            if attempt == 0 {
                let text = PageTextStore(url: library.appendingPathComponent("PageText.sqlite"))
                let saved = try await text.append([ExtractedPage(number: 1, text: "")], to: text.begin(from: nil))
                revision = saved.revision
                try require(store.saveProcessing(progressOf: book, textRevision: revision,
                                                  message: "Read 1 of 2 pages… Needs review: " + warning),
                            "The page needing review could not be saved")
            }
            downloaded.withLock { $0 = attempt == 2 }
            indexer.resume()
            await indexer.waitUntilIdle()
            try require(requests.withLock { $0 } == 0, "Resuming requested a download")
            if attempt < 2 {
                try require(book.processingState == .queued && book.textRevision == revision &&
                            book.processingMessage == "Not on this device yet. Open it to download it from iCloud. Needs review: " + warning,
                            "A wait dropped or repeated the saved review notice")
            } else {
                guard let snapshot = try await indexer.textSnapshot(for: book) else {
                    throw Failure(description: "Resuming lost the saved pages")
                }
                let reader = try PageTextReader(snapshot)
                let first = try reader.page(1), second = try reader.page(2)
                try require(snapshot.count == 2 && first.text.isEmpty && second.text == "Banyan" &&
                            book.processingState == .review && book.processingMessage == warning,
                            "Resuming reread the first page or forgot it needed review")
                indexer.retry(book)
                await indexer.waitUntilIdle()
                try require(book.processingState == .ready && book.processingMessage == nil,
                            "A complete reread kept an obsolete review notice")
            }
            await indexer.stop()
        }
        print("PASS: unreadable-page notices survive repeated waits and relaunch, and clear on a clean reread")
    }

    /// A PDF set aside until the next scan is waiting, not being read, so the
    /// reading count leaves it out and the waiting count names it.
    private static func readingCountLeavesOutSetAsidePDFs(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.WaitingCountChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write("Local text. Local text.", to: files.appendingPathComponent("Local.pdf"))
        try write("Cloud text. Cloud text.", to: files.appendingPathComponent("Cloud.pdf"))
        let cloudDownloaded = OSAllocatedUnfairLock(initialState: true)
        var services = PDFFolderFileServices.system
        services.isDownloaded = { url in url.lastPathComponent != "Cloud.pdf" || cloudDownloaded.withLock { $0 } }
        services.requestDownload = { _ in }
        let store = try PDFLibraryStore(storageDirectory: library, fileServices: services)
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
            workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
            extractor: FixtureExtractor(), batchPause: .milliseconds(1))
        indexer.pause()
        try require(await store.connectFolder(files) && store.documents.count == 2, "The waiting-count fixtures were not scanned")
        await indexer.waitUntilIdle()
        try require(indexer.pendingCount == 2 && indexer.waitingCount == 0,
                    "Before reading, both PDFs were not counted as to be read: \(indexer.pendingCount) \(indexer.waitingCount)")
        guard let cloud = store.documents.first(where: { $0.relativePath == "Cloud.pdf" }),
              let local = store.documents.first(where: { $0.relativePath == "Local.pdf" }) else {
            throw Failure(description: "The waiting-count fixtures got no records")
        }
        cloudDownloaded.withLock { $0 = false }
        indexer.resume()
        await indexer.waitUntilIdle()
        try require(local.processingState == .ready && cloud.processingState == .queued,
                    "The fixtures did not end read and set aside: \(local.processingState) \(cloud.processingState)")
        try require(indexer.pendingCount == 0 && indexer.waitingCount == 1,
                    "An idle indexer counted a set-aside PDF as being read: pending \(indexer.pendingCount), waiting \(indexer.waitingCount)")
        // A scan clears the set-aside list, and the counts follow it.
        cloudDownloaded.withLock { $0 = true }
        indexer.pause()
        await indexer.waitUntilIdle()
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = indexer.waitingCount } onChange: { changed.withLock { $0 = true } }
        await store.scanFolder()
        try require(changed.withLock { $0 }, "Clearing the set-aside list after a scan did not refresh the waiting count")
        try require(indexer.pendingCount == 1 && indexer.waitingCount == 0,
                    "After a scan the set-aside PDF was not counted as to be read: pending \(indexer.pendingCount), waiting \(indexer.waitingCount)")
        indexer.resume()
        await indexer.waitUntilIdle()
        try require(cloud.processingState == .ready && cloud.textRevision != nil,
                    "A downloaded PDF was not read after a scan: \(cloud.processingState)")
        try require(indexer.pendingCount == 0 && indexer.waitingCount == 0,
                    "Counts were not zero once every PDF was read: pending \(indexer.pendingCount), waiting \(indexer.waitingCount)")
        await indexer.stop()
        print("PASS: the reading count leaves out PDFs that are set aside until the next scan, and counts them as waiting")
    }

    /// Search, grouping, the sidebar's counts, and the sidebar's outline are each asked for far
    /// more often than the library changes: for every letter typed, every tap, every redraw.
    /// Each used to read every record each time, and search and grouping also decoded every
    /// PDF's saved keywords each time, all on the main thread. What is counted is the work, not
    /// the time: keywords are decoded once for each PDF, the counts and the outline read the
    /// library once for each saved change, and a change is never missed, so a rejected keyword
    /// is gone from what search and grouping are given.
    private static func libraryIsNotReadAgainForEveryQuestion(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.AskedOftenChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for name in ["A", "B", "C"] {
            try write("Machine learning improves retrieval. Machine learning improves retrieval.",
                      to: files.appendingPathComponent(name + ".pdf"))
        }
        try write("Gardening compost planting. Gardening compost planting.", to: files.appendingPathComponent("D.pdf"))
        let (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files) && store.documents.count == 4, "The fixtures were not scanned")
        await indexer.waitUntilIdle()
        try require(indexer.isSettled && store.documents.allSatisfy(\.hasCurrentInsights), "The fixtures were not read and grouped")
        let keywords = store.suggestedKeywords
        try require(keywords.decodeCount == 4,
                    "Reading and grouping 4 PDFs decoded saved keywords \(keywords.decodeCount) times, not once for each PDF")

        // Changing the query reuses both metadata and page revisions.
        let catalogs = indexer.searchCatalogBuilds
        for _ in 0..<3 {
            let hits = await indexer.search("machine learning")
            try require(hits.count == 3, "A search found \(hits.count) of the 3 PDFs about machine learning")
        }
        try require(keywords.decodeCount == 4, "Three searches decoded saved keywords again: \(keywords.decodeCount) decodes for 4 PDFs")
        let gardening = await indexer.search("gardening")
        try require(gardening.count == 1 && gardening.first?.pageNumber == 1 && indexer.searchCatalogBuilds == catalogs + 1,
                    "Repeated searches rebuilt the catalog or lost the new query's evidence")

        // The counts read the library once however often they are asked for.
        func counts() -> [Int] {
            [indexer.pendingCount, indexer.waitingCount, indexer.unreadCount, indexer.searchCacheMissingCount, indexer.isSettled ? 1 : 0]
        }
        _ = counts()
        let surveys = indexer.surveyCount
        for _ in 0..<50 { _ = counts() }
        try require(indexer.surveyCount == surveys && counts() == [0, 0, 0, 0, 1],
                    "Asking for the counts 50 times read the library \(indexer.surveyCount - surveys) more times, or gave \(counts())")

        // The outline is built once, for the sidebar and the covers beside it together.
        let memo = SheafOutlineMemo()
        for sort in [SheafSort.newest, .newest, .newest] {
            try require(memo.outline(store: store, indexer: indexer, sort: sort).members(of: .all).count == 4,
                        "The outline did not list the 4 PDFs")
        }
        try require(memo.buildCount == 1, "Asking for the same outline three times built it \(memo.buildCount) times")
        try require(memo.outline(store: store, indexer: indexer, sort: .title).members(of: .all).count == 4 && memo.buildCount == 2,
                    "Changing the sort did not build the outline again")

        // Recently changed and Largest first list the same PDFs in their own order, ties
        // in the order Newest first has them, and read each record once.
        func reference(_ before: (PDFRecord, PDFRecord) -> Bool?) -> [UUID] {
            let listed = store.documents.filter { !$0.isHidden }
            return listed.indices.sorted { before(listed[$0], listed[$1]) ?? ($0 < $1) }.map { listed[$0].id }
        }
        let bySize = SheafOutline(documents: store.documents, collections: store.activeCollections,
                                  topics: indexer.smartCollections, sort: .size, now: .now)
        try require(bySize.members(of: .all).map(\.id) == reference { $0.byteCount == $1.byteCount ? nil : $0.byteCount > $1.byteCount }
                    && bySize.recordReads == store.documents.count,
                    "Largest first listed \(bySize.members(of: .all).map(\.byteCount)) with \(bySize.recordReads) reads")
        let byChange = SheafOutline(documents: store.documents, collections: store.activeCollections,
                                    topics: indexer.smartCollections, sort: .modified, now: .now)
        try require(byChange.members(of: .all).map(\.id) == reference {
            let left = $0.fileModifiedAt ?? .distantPast, right = $1.fileModifiedAt ?? .distantPast
            return left == right ? nil : left > right
        } && byChange.recordReads == store.documents.count, "Recently changed listed the PDFs in the wrong order")
        // The search results are headed by their number once a search has returned.
        try require([nil, 0, 1, 12, 1_234].map(SheafOutline.searchResultsTitle) ==
                    ["Search results", "No results", "1 result", "12 results", "\(1_234.formatted()) results"],
                    "The search heading reads \([nil, 0, 1, 12].map(SheafOutline.searchResultsTitle))")
        // A list says beside each PDF the value it is sorted by.
        let added = Date(timeIntervalSince1970: 1_780_000_000), changed = Date(timeIntervalSince1970: 1_790_000_000)
        let day = Date.FormatStyle.dateTime.day().month(.abbreviated).year()
        func detail(_ sort: SheafSort, modifiedAt: Date? = changed) -> String {
            sort.listDetail(byteCount: 2_048_000, addedAt: added, modifiedAt: modifiedAt)
        }
        try require(detail(.size) == ByteCountFormatter.string(fromByteCount: 2_048_000, countStyle: .file)
                    && detail(.modified) == changed.formatted(day) && detail(.modified, modifiedAt: nil) == "No date"
                    && detail(.newest) == added.formatted(day) && detail(.title) == added.formatted(day)
                    && added.formatted(day) != changed.formatted(day),
                    "A list's detail does not follow its sort: \(SheafSort.allCases.map { detail($0) })")
        try require(Set(bySize.members(of: .all).map(\.byteCount)).count > 1,
                    "The PDFs here are all one size, so Largest first was not checked")

        // A saved change is never missed. Rejecting a keyword takes it out of what search and
        // grouping are given, and decodes that one PDF's keywords again, no other's.
        guard let paper = store.documents.first(where: { $0.relativePath == "A.pdf" }),
              let keyword = keywords.insights(for: paper)?.keywords.first(where: { AutomaticTags.normalize($0.term) == "machine learning" }) else {
            throw Failure(description: "A.pdf has no suggested keyword for machine learning")
        }
        try require(store.dismissKeyword(keyword, for: paper), "The keyword could not be rejected")
        try require(keywords.insights(for: paper)?.keywords.contains { $0.term == keyword.term } == false && keywords.decodeCount == 5,
                    "A rejected keyword was still given for its PDF, or other PDFs were decoded again: \(keywords.decodeCount) decodes")
        await indexer.waitUntilIdle()
        try require(indexer.smartCollections.first { $0.id == "machine learning" }?.members.keys.contains(paper.id) != true,
                    "A PDF stayed in an automatic collection after its keyword was rejected")
        try require(keywords.decodeCount == 5, "Regrouping decoded saved keywords again: \(keywords.decodeCount) decodes")
        try require(memo.outline(store: store, indexer: indexer, sort: .title).members(of: .hidden).isEmpty && memo.buildCount == 3,
                    "A saved change did not build the outline again")

        // Hiding a PDF is seen by the outline and by search at once.
        _ = await indexer.search("machine learning")
        let beforeHide = indexer.searchCatalogBuilds
        try require(store.hide(paper), "The PDF could not be hidden")
        let outline = memo.outline(store: store, indexer: indexer, sort: .title)
        try require(outline.members(of: .hidden).map(\.id) == [paper.id] && outline.members(of: .all).count == 3,
                    "The outline still listed a hidden PDF in the Library")
        let hits = await indexer.search("machine learning")
        try require(!hits.contains { $0.id == paper.id } && indexer.searchCatalogBuilds == beforeHide + 1,
                    "Search did not refresh its catalog after Hide")

        // A PDF sent back to be read is counted at once.
        guard let other = store.documents.first(where: { $0.relativePath == "D.pdf" }) else { throw Failure(description: "D.pdf is gone") }
        indexer.pause()
        let beforeRetry = indexer.searchCatalogBuilds
        indexer.retry(other)
        let retried = await indexer.search("gardening")
        try require(retried.isEmpty && indexer.searchCatalogBuilds == beforeRetry + 1,
                    "A processing change reused outdated page revisions")
        try require(indexer.unreadCount == 1 && indexer.pendingCount == 1 && !indexer.isSettled,
                    "A PDF waiting to be read again was not counted: \(counts())")
        indexer.resume()
        await indexer.waitUntilIdle()
        try require(counts() == [0, 0, 0, 0, 1] && other.hasCurrentInsights, "The PDF was not read again: \(counts())")
        print("PASS: the library is not read again for every question (keywords decoded once for each PDF across grouping and searches; counts and outline read once for each saved change; a rejected keyword, a hidden PDF, and a PDF queued again are seen at once)")
    }

    /// A PDF is read a few pages at a time, 2 on iPhone and iPad and 8 on the Mac, and its pages are
    /// saved after each batch. Such a save changes only that PDF's saved text and its "Read N of M
    /// pages…" message. The sidebar's outline and counts show neither, so neither may read the library
    /// again for it: each goes through every record on the main thread, and the outline sorts them, so
    /// in a large library every batch of a folder's first read would cost that. A save that changes what
    /// they show must still be seen at once: here the PDF fails part-way and is listed under Needs
    /// attention. What is counted is the work, not the time.
    private static func batchesOfPagesReadDoNotRebuildTheOutline(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.ReadingBatchChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write("A census of oystercatchers. A census of oystercatchers.", to: files.appendingPathComponent("Shore.pdf"))
        try write("Notes on eelgrass meadows. Notes on eelgrass meadows.", to: files.appendingPathComponent("Meadow.pdf"))
        let store = try PDFLibraryStore(storageDirectory: library)
        let extractor = GatedFixtureExtractor()
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
            workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
            extractor: extractor, batchPause: .milliseconds(1))
        var states: String {
            store.documents.map {
                "\($0.relativePath)=\($0.processingState) \($0.textRevision == nil ? "no text" : "text") \($0.processingMessage ?? "nil")"
            }.sorted().joined(separator: ", ")
        }
        /// Waits for reading to get somewhere. The limit only stops a broken check from hanging the others.
        func wait(until what: String, _ reached: () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !(await reached()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let done = await reached()
            try require(done, "Reading never got as far as \(what): \(states)")
        }

        // Two short PDFs are read and grouped first, so the outline lists more than the PDF being read.
        try require(await store.connectFolder(files) && store.documents.count == 2, "The reading-batch fixtures were not scanned")
        await indexer.waitUntilIdle()
        try require(store.documents.allSatisfy { $0.processingState == .ready } && indexer.isSettled,
                    "The short reading-batch fixtures were not read: \(states)")

        // An eight-page PDF arrives while reading is paused. It is read two pages at a time.
        indexer.pause()
        await indexer.waitUntilIdle()
        try write((1...8).map { "Page \($0) of a voyage logbook." }.joined(separator: "\u{0C}"),
                  to: files.appendingPathComponent("Voyage.pdf"))
        await store.scanFolder()
        await indexer.waitUntilIdle()
        guard let voyage = store.documents.first(where: { $0.relativePath == "Voyage.pdf" }) else {
            throw Failure(description: "Voyage.pdf got no record")
        }
        try require(voyage.processingState == .queued && voyage.textRevision == nil, "Voyage.pdf was read while paused: \(states)")

        // Its first two pages are read and saved; the batch after them is held.
        await extractor.hold(at: 2)
        indexer.resume()
        try await wait(until: "the second batch of Voyage.pdf") { await extractor.holding && voyage.processingState == .indexing }
        try require(voyage.textRevision != nil && voyage.processingMessage == "Read 2 of 8 pages…",
                    "The first batch of Voyage.pdf was not saved: \(states)")
        // The sidebar draws the outline and asks for the counts. The hour stays the same throughout,
        // so Recent is never worked out again.
        let memo = SheafOutlineMemo(), now = Date.now
        func counts() -> [Int] {
            [indexer.pendingCount, indexer.waitingCount, indexer.unreadCount, indexer.searchCacheMissingCount, indexer.isSettled ? 1 : 0]
        }
        let reading = memo.outline(store: store, indexer: indexer, sort: .newest, now: now)
        let whileReading = counts()
        try require(reading.members(of: .all).count == 3 && reading.members(of: .needsAttention).isEmpty && whileReading == [1, 0, 1, 0, 0],
                    "While Voyage.pdf was read, the outline listed \(reading.members(of: .all).count) PDFs with \(reading.members(of: .needsAttention).count) needing attention, and the counts were \(whileReading)")
        let builds = memo.buildCount, surveys = indexer.surveyCount

        // Two more batches are read and saved. Each changes only Voyage.pdf's saved text and its message.
        for page in [4, 6] {
            let text = voyage.textRevision, saves = store.processingRevision
            await extractor.hold(at: page)
            try await wait(until: "the batch of Voyage.pdf after page \(page)") { await extractor.holding && voyage.textRevision != text }
            try require(voyage.processingState == .indexing && voyage.processingMessage == "Read \(page) of 8 pages…" &&
                        store.processingRevision == saves + 1,
                        "Pages \(page - 1) and \(page) of Voyage.pdf were not saved in one save: \(store.processingRevision - saves) saves; \(states)")
            let outline = memo.outline(store: store, indexer: indexer, sort: .newest, now: now)
            let asked = counts()
            try require(memo.buildCount == builds && indexer.surveyCount == surveys,
                        "Saving pages \(page - 1) and \(page) of Voyage.pdf built the outline \(memo.buildCount - builds) more times and read the library for the counts \(indexer.surveyCount - surveys) more times, though neither shows anything that changed")
            try require(outline.members(of: .all).count == 3 && outline.members(of: .needsAttention).isEmpty && asked == whileReading,
                        "After pages \(page - 1) and \(page) of Voyage.pdf were saved, the outline listed \(outline.members(of: .all).count) PDFs with \(outline.members(of: .needsAttention).count) needing attention, and the counts were \(asked)")
        }

        // The batch after page 6 cannot be read, so Voyage.pdf fails, which the outline and the counts show.
        await extractor.fail(at: 6)
        await extractor.hold(at: nil)
        try await wait(until: "Voyage.pdf failing") { voyage.processingState == .failed }
        await indexer.waitUntilIdle()
        let failed = memo.outline(store: store, indexer: indexer, sort: .newest, now: now)
        let afterFailing = counts()
        try require(voyage.processingMessage == "This fixture cannot be read." &&
                    failed.members(of: .needsAttention).map(\.id) == [voyage.id] && failed.members(of: .all).count == 3,
                    "Voyage.pdf failing part-way did not list it under Needs attention: \(failed.members(of: .needsAttention).map(\.relativePath)); \(states)")
        try require(memo.buildCount == builds + 1 && indexer.surveyCount == surveys + 1,
                    "Voyage.pdf failing built the outline \(memo.buildCount - builds) times and read the library for the counts \(indexer.surveyCount - surveys) times, not once each")
        try require(afterFailing == [0, 0, 0, 0, 1], "Once Voyage.pdf failed, the counts were \(afterFailing)")
        await indexer.stop()
        print("PASS: saving a batch of pages while a PDF is read builds no outline and reads the library for no counts (two batches of an eight-page PDF); the PDF failing part-way builds each once and lists it under Needs attention")
    }

    /// Reads like `FixtureExtractor`, and notes every batch it is asked for as the file's name and
    /// the index of the batch's first page. The batch named in `hold(_:at:)` waits until the check
    /// moves or lifts the hold, or the read is cancelled.
    private actor ReadingOrderExtractor: TextExtracting {
        private var gate: String?
        private(set) var holding = false
        private(set) var batches: [String] = []

        func hold(_ filename: String?, at page: Int = 0) { gate = filename.map { "\($0) \(page)" }; holding = false }

        func extract(url: URL, kind: DocumentKind, startingAt: Int, indexedTextBytes: Int) async throws -> ExtractionResult {
            let batch = "\(url.lastPathComponent) \(startingAt)"
            batches.append(batch)
            while batch == gate {
                holding = true
                try await Task.sleep(for: .milliseconds(20))
            }
            return try await FixtureExtractor().extract(url: url, kind: kind, startingAt: startingAt,
                                                         indexedTextBytes: indexedTextBytes)
        }
    }

    /// FUNC-2: a PDF open in the reader is read before every other PDF waiting to be read. A first
    /// scan gives every PDF one date, so the rest are read by path, and each used to be read to its
    /// last page before the next was begun: a PDF the user opened could wait behind a long scan, with
    /// Find saying its text had not been read yet and search missing it. The PDF being read waits
    /// after its current batch, with the pages read so far, and is read on from there in the same
    /// run, no page twice. The rest keep the library's order. With two readers, as in two windows,
    /// the PDF opened last goes first, and the other is not given up for it after each batch.
    private static func pdfInTheReaderIsReadFirst(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.ReaderFirstChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let atlasPages = ["Page 1 of a coastal atlas, which begins at the harbour."]
            + (2...39).map { "Page \($0) of a coastal atlas." } + ["Page 40 of a coastal atlas, which ends at the lighthouse."]
        try write(atlasPages.joined(separator: "\u{0C}"), to: files.appendingPathComponent("Atlas.pdf"))
        try write("A census of mosses on the north wall.", to: files.appendingPathComponent("Moss.pdf"))
        try write("A note about lichens on the sea wall.", to: files.appendingPathComponent("Note.pdf"))
        let store = try PDFLibraryStore(storageDirectory: library)
        let extractor = ReadingOrderExtractor()
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
            workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
            extractor: extractor, batchPause: .milliseconds(1))
        func states() async -> String {
            let batches = await extractor.batches
            return store.documents.map {
                "\($0.relativePath)=\($0.processingState) \($0.textRevision == nil ? "no text" : "text") \($0.processingMessage ?? "nil")"
            }.joined(separator: ", ") + "; batches read: " + batches.joined(separator: ", ")
        }
        /// Waits for reading to get somewhere. The limit only stops a broken check from hanging the others.
        func wait(until what: String, _ reached: () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !(await reached()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let done = await reached()
            try require(done, "Reading never got as far as \(what): \(await states())")
        }

        indexer.pause()
        try require(await store.connectFolder(files) && store.documents.count == 3, "The reading-order fixtures were not scanned")
        await indexer.waitUntilIdle()
        guard let atlas = store.documents.first(where: { $0.relativePath == "Atlas.pdf" }),
              let moss = store.documents.first(where: { $0.relativePath == "Moss.pdf" }),
              let note = store.documents.first(where: { $0.relativePath == "Note.pdf" }) else {
            throw Failure(description: "The reading-order fixtures got no records")
        }
        try require(store.documents.map(\.id) == [atlas.id, moss.id, note.id],
                    "One scan did not list its PDFs by path: \(store.documents.map(\.relativePath))")

        // Atlas.pdf is read first, two pages at a time. Its sixth batch, pages 11 and 12, is held.
        await extractor.hold("Atlas.pdf", at: 10)
        indexer.resume()
        try await wait(until: "pages 11 and 12 of Atlas.pdf") { await extractor.holding && atlas.processingState == .indexing }
        try require(atlas.processingMessage == "Read 10 of 40 pages…", "Atlas.pdf had not saved its first ten pages: \(await states())")

        // Note.pdf is opened in the reader while that batch is being read. Its page is held when it is read.
        indexer.prefer(note.id)
        await extractor.hold("Note.pdf")
        try await wait(until: "Note.pdf") { await extractor.holding && note.processingState == .indexing }
        let atlasMeanwhile = await indexer.search("harbour")
        try require(atlas.processingState == .queued && atlas.processingMessage == "Read 12 of 40 pages…" && atlas.textRevision != nil,
                    "Atlas.pdf was not waiting, with the pages read so far, while Note.pdf, open in the reader, was read: \(await states())")
        try require(atlasMeanwhile.map(\.id) == [atlas.id] && atlasMeanwhile.first?.pageNumber == 1,
                    "The pages of Atlas.pdf read so far were not found while it waited: \(atlasMeanwhile)")

        // Note.pdf's page is read and found. Atlas.pdf is read on, before Moss.pdf; its next batch is held.
        await extractor.hold("Atlas.pdf", at: 12)
        try await wait(until: "Atlas.pdf after Note.pdf") { await extractor.holding && atlas.processingState == .indexing }
        let noteText = try await indexer.textSnapshot(for: note), noteHits = await indexer.search("lichens")
        try require(note.processingState == .ready && noteText?.count == 1 && noteHits.map(\.id) == [note.id] && noteHits.first?.pageNumber == 1,
                    "Note.pdf, open in the reader, was not read and found before Atlas.pdf was read on: \(noteHits); \(await states())")
        try require(moss.processingState == .queued && moss.textRevision == nil, "Moss.pdf was read before Atlas.pdf: \(await states())")

        // The hold is lifted. Atlas.pdf is read to its last page in this run, and Moss.pdf after it.
        await extractor.hold(nil)
        await indexer.waitUntilIdle()
        let batches = await extractor.batches
        let expected = (0..<6).map { "Atlas.pdf \($0 * 2)" } + ["Note.pdf 0"] + (6..<20).map { "Atlas.pdf \($0 * 2)" } + ["Moss.pdf 0"]
        try require(store.documents.allSatisfy { $0.processingState == .ready } && batches == expected,
                    "The PDFs were not each read once, Note.pdf first and the rest in the library's order: \(await states())")
        let atlasText = try await indexer.textSnapshot(for: atlas)
        let first = await indexer.search("harbour"), last = await indexer.search("lighthouse")
        try require(atlasText?.count == 40 && first.map(\.id) == [atlas.id] && first.first?.pageNumber == 1 &&
                    last.map(\.id) == [atlas.id] && last.first?.pageNumber == 40,
                    "Atlas.pdf's text did not keep the pages read before Note.pdf: \(atlasText?.count ?? 0) pages, \(first) \(last)")
        indexer.stopPreferring(note.id)

        // Two readers: Bay.pdf is opened, then Cove.pdf in another window. Cove.pdf is read first,
        // then Bay.pdf, though Bay.pdf comes first in the library's order. Nothing goes before
        // Cove.pdf, so it is not put back to waiting after a batch, which would put the pages read
        // so far into the search cache again each time; its second batch is held to see that.
        indexer.pause()
        await indexer.waitUntilIdle()
        try write((1...4).map { "Page \($0) about eelgrass." }.joined(separator: "\u{0C}"), to: files.appendingPathComponent("Bay.pdf"))
        try write((1...4).map { "Page \($0) about kelp." }.joined(separator: "\u{0C}"), to: files.appendingPathComponent("Cove.pdf"))
        await store.scanFolder()
        await indexer.waitUntilIdle()
        guard let bay = store.documents.first(where: { $0.relativePath == "Bay.pdf" }),
              let cove = store.documents.first(where: { $0.relativePath == "Cove.pdf" }) else {
            throw Failure(description: "Bay.pdf and Cove.pdf got no records")
        }
        try require(store.documents.prefix(2).map(\.id) == [bay.id, cove.id],
                    "The newest PDFs were not listed first, by path: \(store.documents.map(\.relativePath))")
        indexer.prefer(bay.id)
        indexer.prefer(cove.id)
        await extractor.hold("Cove.pdf", at: 2)
        let readBefore = await extractor.batches.count, statusBefore = store.processingStatusRevision
        indexer.resume()
        try await wait(until: "the second batch of Cove.pdf") { await extractor.holding && cove.processingState == .indexing }
        try require(store.processingStatusRevision == statusBefore + 1,
                    "Cove.pdf, open in the reader opened last, was put back to waiting after a batch though nothing goes before it: its state was saved \(store.processingStatusRevision - statusBefore) times, not once: \(await states())")
        await extractor.hold(nil)
        await indexer.waitUntilIdle()
        let twoReaders = Array(await extractor.batches.dropFirst(readBefore))
        try require(bay.processingState == .ready && cove.processingState == .ready &&
                    twoReaders == ["Cove.pdf 0", "Cove.pdf 2", "Bay.pdf 0", "Bay.pdf 2"],
                    "With two readers, the PDF opened last was not read first, then the other: \(await states())")
        indexer.stopPreferring(cove.id)
        indexer.stopPreferring(bay.id)
        await indexer.stop()
        print("PASS: a PDF open in the reader is read before the rest; the PDF being read waits with its pages saved and is read on from there in the same run, no page twice, and the rest keep the library's order; with two readers the one opened last goes first")
    }

    /// The reader going quiet after its pages were scrolled starts a run, and so does every folder
    /// scan. When no PDF has changed since the last run, that run must not group the library again
    /// or look for unused page text: each is a pass over every PDF on the main thread. A change to
    /// a PDF must still do both, and restoring hidden topics, which changes no PDF, must still regroup.
    /// What is counted is the work, not the time: `organizationRevision` advances with every regroup,
    /// and page text that no PDF names, put there by the check, is gone after any look for unused text.
    private static func quietRunsDoNotRegroup(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.QuietRunChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for name in ["A", "B", "C"] {
            try write("Machine learning improves retrieval. Machine learning improves retrieval.",
                      to: files.appendingPathComponent(name + ".pdf"))
        }
        // A fourth PDF about something else, so the shared keyword is not in nearly every PDF.
        try write("Gardening compost planting. Gardening compost planting.", to: files.appendingPathComponent("D.pdf"))
        let store = try PDFLibraryStore(storageDirectory: library)
        let budget = BackgroundWorkBudget(monitorsSystem: false)
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library, workBudget: budget,
                                        preferences: UserDefaults(suiteName: suite)!, extractor: FixtureExtractor(),
                                        batchPause: .milliseconds(1))
        try require(await store.connectFolder(files) && store.documents.count == 4, "The quiet-run fixtures were not scanned")
        await indexer.waitUntilIdle()
        func members() -> Set<UUID>? {
            indexer.smartCollections.first { $0.id == "machine learning" }.map { Set($0.members.keys) }
        }
        let sharing = Set(store.documents.filter { $0.relativePath != "D.pdf" }.map(\.id))
        try require(indexer.isSettled && store.documents.allSatisfy { $0.processingState == .ready && $0.hasCurrentInsights } &&
                    members() == sharing,
                    "The quiet-run fixtures were not read and grouped: \(indexer.smartCollections.map(\.id))")

        // Page text that no PDF names. Nothing holds it, so the next look for unused text removes it.
        let pageText = PageTextStore(url: library.appendingPathComponent("PageText.sqlite"))
        let unused = "unused-" + UUID().uuidString
        _ = try await pageText.migrate(revision: unused,
                                       encodedPages: JSONEncoder().encode([ExtractedPage(number: 1, text: "Text that no PDF names.")]))
        func unusedTextIsKept() async throws -> Bool { try await pageText.snapshot(revision: unused) != nil }
        try require(await unusedTextIsKept(), "The check's unused page text was not saved")

        // Three reader pauses and a scan that finds nothing new. Each starts a run; no PDF changes.
        let grouped = indexer.organizationRevision
        let saved = (store.revision, store.processingRevision)
        let scrolling = UUID()
        for pause in 1...3 {
            budget.setPDFInteraction(scrolling, active: true)
            try require(!indexer.isRunning, "A run started while the reader was being scrolled (pause \(pause))")
            budget.setPDFInteraction(scrolling, active: false)
            try require(indexer.isRunning, "The reader going quiet did not start a run (pause \(pause))")
            await indexer.waitUntilIdle()
        }
        let afterPauses = indexer.organizationRevision - grouped
        let keptAfterPauses = try await unusedTextIsKept()
        var scans = 0
        let forward = store.onScan
        store.onScan = { scans += 1; forward?() }
        await store.scanFolder()
        await indexer.waitUntilIdle()
        store.onScan = forward
        let afterScan = indexer.organizationRevision - grouped - afterPauses
        let keptAfterScan = try await unusedTextIsKept()
        try require(scans == 1 && saved == (store.revision, store.processingRevision) && members() == sharing,
                    "The reader pauses or the scan changed a PDF, so they did not show what a run with nothing changed does")
        try require(afterPauses == 0 && afterScan == 0 && keptAfterPauses && keptAfterScan,
                    "With no PDF changed, three reader pauses regrouped the library \(afterPauses) times and a folder scan that found nothing new \(afterScan) times; unused page text was \(keptAfterPauses ? "left alone" : "looked for") after the pauses and \(keptAfterScan ? "left alone" : "looked for") after the scan")

        // A rejected keyword changes a PDF. The library is regrouped once, without that PDF in
        // the collection, and unused page text is looked for again.
        guard let first = store.documents.first(where: { $0.relativePath == "A.pdf" }),
              let keyword = first.automaticTags.first(where: { $0.term == "machine learning" }) else {
            throw Failure(description: "A.pdf or its machine learning keyword is missing")
        }
        try require(store.dismissKeyword(keyword, for: first), "Dismiss failed")
        await indexer.waitUntilIdle()
        let remaining = sharing.subtracting([first.id])
        try require(indexer.organizationRevision == grouped + 1 && members() == remaining,
                    "Rejecting a keyword regrouped the library \(indexer.organizationRevision - grouped) times, not once, or kept its PDF in the collection: \(members().map { $0.count } ?? 0) members")
        try require(!(try await unusedTextIsKept()), "Unused page text was not looked for after a PDF changed")

        // Restoring hidden topics changes no PDF, and must still list the collection again.
        indexer.hideTopic("machine learning")
        try require(members() == nil, "A hidden topic was still listed")
        let hidden = indexer.organizationRevision
        indexer.restoreHiddenTopics()
        await indexer.waitUntilIdle()
        try require(indexer.hiddenTopics.isEmpty && indexer.organizationRevision > hidden && members() == remaining,
                    "Restoring hidden topics did not list the collection again: \(indexer.smartCollections.map(\.id))")
        await indexer.stop()
        print("PASS: a run that finds nothing changed does not regroup, and a change still regroups (unused page text is not looked for either until a PDF changes, and restoring hidden topics regroups)")
    }

    private static func forgottenSearchRows(root: URL) async throws {
        let files = root.appendingPathComponent("Files"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.Forget." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let gone = files.appendingPathComponent("Gone.pdf"), kept = files.appendingPathComponent("Kept.pdf")
        try write("apricots and pears", to: gone)
        try write("blueberry muffin", to: kept)
        let (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files), "Connect forget fixture")
        await indexer.waitUntilIdle()
        let db = PDFLibraryIndexer.searchCacheURL(in: library)
        func rows(_ expected: Set<UUID>) throws {
            var handle: OpaquePointer?
            defer { sqlite3_close(handle) }
            try require(sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "Read search cache")
            for (table, key) in [("documents", "id"), ("page_keys", "document"), ("pages", "document")] {
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                try require(sqlite3_prepare_v2(handle, "SELECT \(key) FROM \(table)", -1, &statement, nil) == SQLITE_OK,
                            "Inspect \(table)")
                var ids = Set<String>()
                var status = sqlite3_step(statement)
                while status == SQLITE_ROW {
                    ids.insert(String(cString: sqlite3_column_text(statement, 0)))
                    status = sqlite3_step(statement)
                }
                try require(status == SQLITE_DONE && ids == Set(expected.map(\.uuidString)), "Unexpected IDs in \(table)")
            }
        }
        let original = Set(store.documents.map(\.id))
        guard original.count == 2, let keep = store.documents.first(where: { $0.relativePath == "Kept.pdf" })
        else { throw Failure(description: "Missing forget fixture") }
        try rows(original)
        let cache = PersistentSearchIndex(url: db)
        do {
            _ = try await cache.prune(candidates: original) { throw CocoaError(.fileReadUnknown) }
            throw Failure(description: "A failed catalog read succeeded")
        } catch is CocoaError {}
        let cancelled = Task {
            try await cache.prune(candidates: original) {
                withUnsafeCurrentTask { $0?.cancel() }
                return []
            }
        }
        do {
            _ = try await cancelled.value
            throw Failure(description: "Cancelled pruning succeeded")
        } catch is CancellationError {}
        try rows(original)
        // Interrupt the last of the three deletes and check rollback of the first two.
        func execute(_ sql: String) throws {
            var handle: OpaquePointer?
            defer { sqlite3_close(handle) }
            try require(sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, "Open cache")
            try require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "Install or remove failure trigger")
        }
        try execute("CREATE TRIGGER failPrune BEFORE DELETE ON documents BEGIN SELECT RAISE(ABORT, 'test'); END")
        do {
            _ = try await cache.prune(candidates: original) { [] }
            throw Failure(description: "Pruning ignored a failed delete")
        } catch is SearchIndexError {}
        try rows(original)
        try execute("DROP TRIGGER failPrune")
        try require(store.hide(keep), "Hide the retained fixture")
        try FileManager.default.removeItem(at: gone)
        await store.scanFolder()
        await indexer.waitUntilIdle()
        try rows(original)
        await indexer.stop()
        try require(await store.removeMissing() == 1, "Forget only the missing fixture")
        indexer.start()
        await indexer.waitUntilIdle()
        try rows([keep.id])
        try require(store.unhide(keep), "Show the retained fixture")
        await indexer.waitUntilIdle()
        try require(await indexer.search("blueberry").map(\.id) == [keep.id], "Retained text no longer searchable")
        await indexer.stop()
        indexer.pause()
        try FileManager.default.removeItem(at: kept)
        try require(await store.startOver(), "Clear records with no remaining files")
        await indexer.waitUntilIdle()
        let (reopened, next) = try open(library, suite: suite)
        try require(reopened.documents.isEmpty, "Reset did not persist")
        next.resume()
        await next.waitUntilIdle()
        try rows([])
    }

    private static func searchRefreshIsAtomic(root: URL) async throws {
        let url = root.appendingPathComponent("Refresh.sqlite")
        let index = PersistentSearchIndex(url: url)
        let paper = SearchDocument(id: UUID(), title: "Paper", context: "", tags: [], kind: .pdf, pages: [], capturedAt: .now)
        let other = SearchDocument(id: UUID(), title: "Book", context: "", tags: [], kind: .pdf, pages: [], capturedAt: .now)
        func update(_ pdf: SearchDocument, _ revision: String, _ text: [String]) async throws {
            let pages = text.enumerated().map { ExtractedPage(number: $0.offset + 1, text: $0.element) }
            try await index.update(id: pdf.id, revision: revision, encodedPages: JSONEncoder().encode(pages))
        }
        func execute(_ sql: String) throws {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            try require(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "Could not configure the search refresh fixture")
        }
        try await update(paper, "one", ["Aspen", "Beech", "Cedar", "Dogwood", "Elm"])
        try await update(other, "book", ["Birch"])
        let revised = ["Fir", "", "Cedar", "Ginkgo"]
        try execute("""
            CREATE TRIGGER fail_late BEFORE INSERT ON page_keys WHEN NEW.number=4
            BEGIN SELECT RAISE(ABORT,'Late key failure'); END;
            """)
        do {
            try await update(paper, "two", revised)
            throw Failure(description: "A failed key write changed the search revision")
        } catch SearchIndexError.unavailable {}
        try execute("DROP TRIGGER fail_late")
        let before = [paper.id: "one", other.id: "book"]
        try require(try await index.revisions() == before, "A partial refresh changed committed revisions")
        let original = try await index.search("aspen", metadata: [paper], expectedRevisions: before)
        try require(original.first?.pageNumber == 1 && original.first?.excerpt == "Aspen", "Rollback lost the original page")

        try await update(paper, "two", revised)
        let after = [paper.id: "two", other.id: "book"]
        try require(try await index.revisions() == after, "Retry did not save both revisions")
        for term in ["aspen", "beech", "dogwood", "elm"] {
            let hits = try await index.search(term, metadata: [paper, other], expectedRevisions: after)
            try require(hits.isEmpty, "An edited, emptied or removed page stayed searchable")
        }
        for (text, id, page) in [("Fir", paper.id, 1), ("Cedar", paper.id, 3), ("Ginkgo", paper.id, 4), ("Birch", other.id, 1)] {
            let hits = try await index.search(text, metadata: [paper, other], expectedRevisions: after)
            try require(hits.count == 1 && hits[0].id == id && hits[0].pageNumber == page && hits[0].excerpt == text,
                        "A search key points to the wrong page after retry")
        }
        print("PASS: refresh rolls back a late key failure and preserves exact page hits on retry")
    }

    private static func refreshSkipsDamagedText(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.SearchRecovery." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for number in 1...3 {
            try write("Alder\u{0C}Watercress \(number)", to: files.appendingPathComponent("Book\(number).pdf"))
        }
        var (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files), "Could not scan the search recovery fixtures")
        indexer.start()
        await indexer.waitUntilIdle()
        indexer.pause()
        await indexer.stop()

        func change(_ url: URL, _ sql: String, rows: Int32) throws {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            try require(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK && sqlite3_changes(db) == rows,
                        "Could not prepare the search recovery fixture")
        }
        let cache = PDFLibraryIndexer.searchCacheURL(in: library)
        try change(cache, "UPDATE documents SET revision='stale'", rows: 3)
        (store, indexer) = try open(library, suite: suite)
        await store.scanFolder()
        await indexer.waitUntilIdle()
        guard let damaged = store.documents.first, let revision = damaged.textRevision else {
            throw Failure(description: "No saved text to damage")
        }
        try change(library.appendingPathComponent("PageText.leased-v2.sqlite"), """
            UPDATE bodies SET body=x'626164' WHERE digest=(
                SELECT digest FROM pages WHERE number=2 AND generation=(
                    SELECT generation FROM revisions WHERE revision='\(revision)'))
            """, rows: 1)
        indexer.resume()
        await indexer.waitUntilIdle()
        let hits = await indexer.search("watercress")
        let revisions = try await PersistentSearchIndex(url: cache).revisions()
        try require(revisions[damaged.id] == "stale" && indexer.searchCacheMissingCount == 1 &&
                    indexer.searchIndexError == PageTextError.invalidCheckpoint.localizedDescription &&
                    hits.count == 2 && hits.allSatisfy { $0.id != damaged.id && $0.pageNumber == 2 },
                    "Damaged saved text blocked healthy page hits, exposed stale text or lost its warning")

        indexer.retry(damaged)
        await indexer.waitUntilIdle()
        let restored = await indexer.search("watercress")
        try require(restored.count == 3 && restored.allSatisfy { $0.pageNumber == 2 } &&
                    indexer.searchCacheMissingCount == 0 && indexer.searchIndexError == nil,
                    "A successful reread left search incomplete")
        await indexer.stop()
        print("PASS: damaged text leaves only that PDF missing from search until a successful reread")
    }

    private static func searchWithEmbeddedZero(root: URL) async throws {
        let index = PersistentSearchIndex(url: root.appendingPathComponent("Search.sqlite"))
        let pages = [ExtractedPage(number: 1, text: "Prefix\0Suffix and more"), ExtractedPage(number: 2, text: "Suffix")]
        let encoded = try JSONEncoder().encode(pages)
        var current = SearchDocument(id: UUID(), title: "Paper", context: "", tags: ["map"],
                                     kind: .pdf, pages: [], capturedAt: .now)
        var stale = current
        stale.id = UUID()
        let metadata = [current, stale]
        for pdf in metadata { try await index.update(id: pdf.id, revision: "one", encodedPages: encoded) }
        let revisions = [current.id: "one", stale.id: "two"]
        current.pages = pages
        for query in ["prefix\0suffix", "prefix\0absent", "\"Prefix\0Suffix and\"", "#map \0suffix",
                      "prefix\0", "x\0", "\0", "prefix", "su", "suffix"] {
            let expected = SearchEngine.search(query, in: [current, stale])
            let actual = try await index.search(query, metadata: metadata, expectedRevisions: revisions)
            try require(actual.count == expected.count && zip(actual, expected).allSatisfy { hit, direct in
                hit.id == direct.id && hit.pageNumber == direct.pageNumber && hit.excerpt.utf8.elementsEqual(direct.excerpt.utf8) &&
                hit.score == direct.score && hit.reason == direct.reason && hit.sheafReason == direct.sheafReason
            }, "Embedded zero changed page evidence for \(query.debugDescription)")
        }
        print("PASS: search keeps the first page and original text for terms containing or following a zero byte")
    }

    private static func trigramEvidenceAcrossDocuments(root: URL) async throws {
        let url = root.appendingPathComponent("search.sqlite")
        let index = PersistentSearchIndex(url: url)
        var metadata: [SearchDocument] = [], reference: [SearchDocument] = []
        var revisions: [UUID: String] = [:]
        for number in 1...64 {
            var pdf = SearchDocument(id: UUID(), title: "Book \(number)", context: "",
                                     tags: number.isMultiple(of: 2) ? ["kept"] : [], kind: .pdf,
                                     pages: [], capturedAt: Date(timeIntervalSince1970: Double(number)))
            let pages = [
                ExtractedPage(number: 1, text: "Report \(number) भारतीय लोग"),
                ExtractedPage(number: 2, text: "Another report \(number) भारतीय लोग"),
                ExtractedPage(number: 4, text: "भारत \(number) quick notes"),
                ExtractedPage(number: 8, text: "भारत \(number) quick notes appendix")
            ]
            metadata.append(pdf)
            try await index.update(id: pdf.id, revision: "current", encodedPages: JSONEncoder().encode(Array(pages.reversed())))
            let eligible = !number.isMultiple(of: 5)
            revisions[pdf.id] = eligible ? "current" : "replaced"
            if eligible { pdf.pages = pages }
            reference.append(pdf)
        }
        for query in ["report", "भारत", "#kept भारत", "\"quick notes\" report", "absent", "भारत appendix", "xy report",
                      "appendix report appendix", "rt appendix", "appendix rt", "book report", "report absent"] {
            let expected = SearchEngine.search(query, in: reference)
            let actual = try await index.search(query, metadata: metadata, expectedRevisions: revisions)
            try require(actual.count == expected.count && zip(actual, expected).allSatisfy { left, right in
                left.id == right.id && left.pageNumber == right.pageNumber && left.excerpt == right.excerpt &&
                left.score == right.score && left.reason == right.reason && left.sheafReason == right.sheafReason
            }, "The full-text reader changed ranking or page evidence for \(query)")
        }
        let cancelled = Task { [metadata, revisions] in
            try await index.search("report", metadata: metadata, expectedRevisions: revisions) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await cancelled.value
            throw Failure(description: "The broad full-text query ignored cancellation")
        } catch is CancellationError {}
        let next = try await index.search("#kept भारत", metadata: metadata, expectedRevisions: revisions)
        try require(next.count == 26 && next.allSatisfy { $0.pageNumber == 4 && $0.excerpt.contains("भारत") },
                    "A cancelled query or earlier partial letter lost the next search’s evidence")

        // Commit on a second WAL connection once the revision checks have
        // finished. A deferred excerpt must still see its original page.
        let cleared = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let inFlight = try await index.search("report", metadata: metadata, expectedRevisions: revisions) { _ in
            cleared.withLock { result in
                guard result == nil else { return }
                var writer: OpaquePointer?
                defer { sqlite3_close(writer) }
                result = sqlite3_open_v2(url.path, &writer, SQLITE_OPEN_READWRITE, nil)
                guard result == SQLITE_OK else { return }
                result = sqlite3_exec(writer, """
                    BEGIN IMMEDIATE;
                    DELETE FROM pages;
                    DELETE FROM page_keys;
                    DELETE FROM documents;
                    COMMIT;
                    """, nil, nil, nil)
            }
        }
        let expected = SearchEngine.search("report", in: reference)
        try require(cleared.withLock { $0 } == SQLITE_OK && inFlight.map(\.id) == expected.map(\.id)
                    && inFlight.map(\.excerpt) == expected.map(\.excerpt),
                    "A second connection changed the pages of a search already in progress")
        let following = try await index.search("report", metadata: metadata, expectedRevisions: revisions)
        try require(following.isEmpty, "The following search reused an earlier SQLite snapshot")
        print("PASS: full-text lookups keep document order, revisions, whole-letter matches and exact original excerpts")
    }

    private static func shortSearchStopsAtTheFirstPage(root: URL) async throws {
        let url = root.appendingPathComponent("pages.sqlite")
        let pdf = SearchDocument(id: UUID(), title: "Paper", context: "", tags: ["kept"],
                                 kind: .pdf, pages: [], capturedAt: .now)
        let pages = (1...512).reversed().map {
            ExtractedPage(number: $0, text: "xy 日本 notes \($0)" + ($0 == 512 ? " zz" : ""))
        }
        let revision = [pdf.id: "one"]
        let seed = PersistentSearchIndex(url: url)
        try await seed.update(id: pdf.id, revision: "one", encodedPages: JSONEncoder().encode(pages))

        // Open a populated version-seven cache that has only the old document index.
        var db: OpaquePointer?
        try require(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, "Open test cache")
        let changed = sqlite3_exec(db, """
            CREATE INDEX IF NOT EXISTS page_documents ON page_keys(document);
            DROP INDEX IF EXISTS page_document_order;
            """, nil, nil, nil)
        sqlite3_close(db)
        try require(changed == SQLITE_OK, "Prepare the earlier page index")
        let cache = PersistentSearchIndex(url: url)
        try require(try await cache.revisions() == revision, "Adding page order discarded existing text")
        let early = OSAllocatedUnfairLock(initialState: 0), late = OSAllocatedUnfairLock(initialState: 0)
        let first = try await cache.search("xy", metadata: [pdf], expectedRevisions: revision) { _ in
            early.withLock { $0 += 1 }
        }
        let last = try await cache.search("zz", metadata: [pdf], expectedRevisions: revision) { _ in
            late.withLock { $0 += 1 }
        }
        let firstWork = early.withLock { $0 }, lastWork = late.withLock { $0 }
        try require(first.count == 1 && first[0].pageNumber == 1 && first[0].excerpt.contains("notes 1")
                    && last.count == 1 && last[0].pageNumber == 512, "Short search ignored page order or evidence")
        try require(firstWork < lastWork && lastWork > 0,
                    "The first match scanned the tail: \(firstWork) progress callbacks, last page \(lastWork)")
        let stale = try await cache.search("日", metadata: [pdf], expectedRevisions: [pdf.id: "old"])
        let excluded = try await cache.search("#other 日", metadata: [pdf], expectedRevisions: revision)
        try require(stale.isEmpty && excluded.isEmpty, "A short term crossed revision or filter boundaries")

        let cancelled = Task {
            try await cache.search("qz", metadata: [pdf], expectedRevisions: revision) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await cancelled.value
            throw Failure(description: "Cancellation did not interrupt the short scan")
        } catch is CancellationError {}
        let again = try await cache.search("#kept 日 zz", metadata: [pdf], expectedRevisions: revision)
        try require(again.count == 1 && again[0].id == pdf.id && again[0].pageNumber == 1,
                    "Cancellation or another short term lost the first matching page")
        print("PASS: short searches stop at the first eligible page, preserve earlier caches and survive cancellation")

        // A common trigram has the same candidate pages in both searches. Only a
        // current second PDF without a match should require stepping through all rows.
        let other = SearchDocument(id: UUID(), title: "Letter", context: "", tags: [],
                                   kind: .pdf, pages: [], capturedAt: .now)
        try await cache.update(id: other.id, revision: "two",
            encodedPages: JSONEncoder().encode([ExtractedPage(number: 1, text: "A letter")]))
        var replaced = pdf
        replaced.title = "Notes"
        replaced.pages = [ExtractedPage(number: 5, text: "notes appendix")]
        let work = OSAllocatedUnfairLock(initialState: 0)
        let title = try await cache.search("#kept notes", metadata: [replaced, other],
            expectedRevisions: [pdf.id: "old", other.id: "two"]) { _ in work.withLock { $0 += 1 } }
        let missing = try await cache.search("notes appendix", metadata: [replaced],
            expectedRevisions: [:]) { _ in work.withLock { $0 += 1 } }
        try require(title.count == 1 && title[0].id == pdf.id && title[0].pageNumber == nil &&
                    title[0].score == 12 && title[0].reason == "Matched tags, title" && title[0].excerpt.isEmpty &&
                    missing.isEmpty && work.withLock { $0 } == 0,
                    "A search without current text scanned stale pages or changed a metadata hit")

        let scoped = OSAllocatedUnfairLock(initialState: 0), all = OSAllocatedUnfairLock(initialState: 0)
        let limited = try await cache.search("notes", metadata: [pdf, other],
            expectedRevisions: [pdf.id: "one", other.id: "stale"]) { _ in scoped.withLock { $0 += 1 } }
        let exhaustive = try await cache.search("notes", metadata: [pdf, other],
            expectedRevisions: [pdf.id: "one", other.id: "two"]) { _ in all.withLock { $0 += 1 } }
        try require([limited, exhaustive].allSatisfy {
            $0.count == 1 && $0.first?.id == pdf.id && $0.first?.pageNumber == 1 && $0.first?.excerpt == "xy 日本 notes 1"
        }, "A common term changed its first page or excerpt with the revision scope")
        let scopedWork = scoped.withLock { $0 }, fullWork = all.withLock { $0 }
        try require(scopedWork < fullWork, "Full-text search kept stepping after all matches: \(scopedWork) vs \(fullWork)")
        print("PASS: a common term stops after the first verified page for every eligible PDF")
    }

    static func run(root: URL) async throws {
        try savedPageDigestFormat()
        try await verifiedPageDigests(root: root.appendingPathComponent("VerifiedDigest"))
        try await batchWritesAreAtomic(root: root.appendingPathComponent("BatchWrites"))
        try await rereadRepairsSharedText(root: root.appendingPathComponent("RereadText"))
        try await savedPageTotalsMustBeValid(root: root.appendingPathComponent("SavedPageTotals"))
        try await resumeRequiresEverySavedPage(root: root.appendingPathComponent("ResumePrefix"))
        try await cacheFileBoundaries(root: root.appendingPathComponent("CacheFileBoundaries"))
        try await incrementalIndexing(root: root.appendingPathComponent("IncrementalIndexing"))
        try await searchRefreshIsAtomic(root: root.appendingPathComponent("SearchRefresh"))
        try await refreshSkipsDamagedText(root: root.appendingPathComponent("SearchRecovery"))
        try await trigramEvidenceAcrossDocuments(root: root.appendingPathComponent("TrigramSearch"))
        try await searchWithEmbeddedZero(root: root.appendingPathComponent("EmbeddedZero"))
        try await shortSearchStopsAtTheFirstPage(root: root.appendingPathComponent("ShortSearch"))
        try await forgottenSearchRows(root: root.appendingPathComponent("ForgetSearch"))
        try await backgroundReadingNeverRequestsDownload(root: root.appendingPathComponent("NoDownloadIndexer"))
        try await reviewSurvivesWaitingForDownload(root: root.appendingPathComponent("WaitingReview"))
        try await readingCountLeavesOutSetAsidePDFs(root: root.appendingPathComponent("WaitingCountIndexer"))
        try await collectionsAppearDuringExtraction(root: root.appendingPathComponent("ProgressiveIndexer"))
        try await quietRunsDoNotRegroup(root: root.appendingPathComponent("QuietRuns"))
        try await libraryIsNotReadAgainForEveryQuestion(root: root.appendingPathComponent("AskedOften"))
        try await batchesOfPagesReadDoNotRebuildTheOutline(root: root.appendingPathComponent("ReadingBatches"))
        try await pdfInTheReaderIsReadFirst(root: root.appendingPathComponent("ReaderFirst"))
        try await vanishedQueuedPDFDoesNotRepeatScans(root: root.appendingPathComponent("VanishedIndexer"))
        let area = root.appendingPathComponent("Indexer"), files = area.appendingPathComponent("Papers")
        let library = area.appendingPathComponent("Library")
        let suite = "Sheaf.IndexerChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try await findContinuesAcrossTheEnds(root: root.appendingPathComponent("FindWraps"))
        try await savedTextFollowsLiveContents(root: root.appendingPathComponent("LiveText"))
        try await matchedPageText(root: root)
        try await findExcerptKeepsWholeWords(root: root.appendingPathComponent("FindExcerpt"))
        let machine = "Machine learning and LLMs. Machine learning and LLMs improve retrieval. Leica photography. Leica photography."
        try write(machine + "\u{0C}An appendix about quarterly zucchini yields.\u{0C}Closing notes.", to: files.appendingPathComponent("Models.pdf"))
        try write("Large language models use machine learning. Large language models use machine learning.", to: files.appendingPathComponent("Language.pdf"))
        try write("Leica photography with portrait lighting. Leica photography with portrait lighting.", to: files.appendingPathComponent("Portraits.pdf"))
        try write("Gardening compost planting. Gardening compost planting.", to: files.appendingPathComponent("Garden.pdf"))
        try write("UNREADABLE", to: files.appendingPathComponent("Broken.pdf"))

        var (store, indexer) = try open(library, suite: suite)
        indexer.pause()
        try require(await store.connectFolder(files) && store.documents.count == 5, "Fixtures were not scanned")
        await indexer.waitUntilIdle()
        try require(store.documents.allSatisfy { $0.processingState == .queued && $0.textRevision == nil } && indexer.pendingCount == 5,
                    "A paused library read text")

        indexer.resume()
        await indexer.waitUntilIdle()
        func record(_ name: String) throws -> PDFRecord {
            guard let record = store.documents.first(where: { $0.relativePath == name }) else { throw Failure(description: name + " missing") }
            return record
        }
        let models = try record("Models.pdf"), garden = try record("Garden.pdf"), broken = try record("Broken.pdf")
        try require(models.processingState == .ready && models.textRevision != nil && models.processingMessage == nil,
                    "A three-page PDF did not finish reading: \(models.processingState) \(models.processingMessage ?? "")")
        try require(broken.processingState == .failed && broken.processingMessage == "This fixture cannot be read." &&
                    indexer.failedDocuments.map(\.id) == [broken.id] && indexer.pendingCount == 0,
                    "An unreadable PDF was not reported as failed")
        guard let text = try await indexer.textSnapshot(for: models) else { throw Failure(description: "Saved text missing") }
        try require(text.count == 3 && text.hasReadableText, "Page text was not saved across checkpoints")

        // Search explains its matches and names the page.
        func found(_ query: String) async -> [UUID] { await indexer.search(query).map(\.id) }
        let hits = await indexer.search("zucchini")
        try require(hits.map(\.id) == [models.id] && hits.first?.pageNumber == 2, "Page text search did not find its page: \(hits)")
        try require(await found("zucchini type:pdf") == [models.id], "A type filter lost a match")
        try require(await found("nonexistentword").isEmpty, "A word that appears nowhere matched")
        try require(store.update(garden, title: "Allotment plan", context: "Spring beds", tags: ["outdoors"], collectionIDs: []), "Edit failed")
        try require(await found("allotment") == [garden.id], "Title search failed")
        try require(await found("#outdoors") == [garden.id], "Tag search failed")
        try require(await found("spring compost") == [garden.id], "Context and page text were not searched together")

        // PDFs that share keywords are grouped, and the grouping says why.
        await indexer.waitUntilIdle()
        try require(models.hasCurrentInsights && !models.automaticTags.isEmpty, "Keywords were not suggested")
        guard let learning = indexer.smartCollections.first(where: { $0.id == "machine learning" }),
              let leica = indexer.smartCollections.first(where: { $0.id == "leica" }) else {
            throw Failure(description: "Automatic collections missing: \(indexer.smartCollections.map(\.id))")
        }
        let language = try record("Language.pdf"), portraits = try record("Portraits.pdf")
        try require(Set(learning.members.keys) == [models.id, language.id] && Set(leica.members.keys) == [models.id, portraits.id],
                    "Automatic collections have the wrong members")
        try require(learning.members[models.id].map { machine.contains($0.snippet) } == true, "A grouping did not keep its source passage")
        try require(await indexer.relatedDocuments(for: language).contains { $0.id == models.id }, "Related PDFs were not suggested")

        // Hiding a PDF removes it from search and from groups. Rejecting a keyword ungroups it.
        try require(store.hide(portraits), "Hide failed")
        await indexer.waitUntilIdle()
        try require(!indexer.smartCollections.contains { $0.id == "leica" } && indexer.smartCollections.contains { $0.id == "machine learning" },
                    "A hidden PDF still formed a collection")
        try require(await found("portrait").isEmpty, "A hidden PDF was found by search")
        try require(store.unhide(portraits), "Unhide failed")
        guard let keyword = models.automaticTags.first(where: { $0.term == "leica" }) else { throw Failure(description: "Leica keyword missing") }
        try require(store.dismissKeyword(keyword, for: models), "Dismiss failed")
        await indexer.waitUntilIdle()
        try require(!indexer.smartCollections.contains { $0.id == "leica" } && !models.automaticTags.contains { $0.term == "leica" },
                    "A rejected keyword still grouped its PDF")
        try require(store.restoreDismissedKeywords(for: models) && store.acceptKeyword(keyword, for: models) && models.tags == [keyword.label],
                    "Accepting a keyword did not add the user's tag")
        await indexer.waitUntilIdle()
        indexer.hideTopic("leica")
        try require(!indexer.smartCollections.contains { $0.id == "leica" }, "A hidden topic was still listed")

        // A rewritten PDF is read again; search follows the new text. A fixed PDF recovers.
        let firstRevision = models.textRevision
        indexer.pause()
        await indexer.waitUntilIdle()
        try write("A completely new single page about marmalade recipes and nothing else at all.", to: files.appendingPathComponent("Models.pdf"))
        try write("Now readable text about lighthouses.", to: files.appendingPathComponent("Broken.pdf"))
        await store.scanFolder()
        let staleMatches = await found("zucchini")
        try require(models.textRevision == nil && staleMatches.isEmpty,
                    "A paused search returned pages from the replaced PDF")
        let metadataMatch = await indexer.search("models").first { $0.id == models.id }
        try require(metadataMatch?.reason.contains("title") == true && metadataMatch?.pageNumber == nil,
                    "A PDF awaiting extraction lost metadata search or retained stale page evidence")
        indexer.resume()
        await indexer.waitUntilIdle()
        try require(models.processingState == .ready && models.textRevision != firstRevision && models.tags == [keyword.label],
                    "A rewritten PDF was not read again with its tags kept")
        try require(await found("marmalade") == [models.id], "A rewritten PDF's new text is not searchable")
        try require(await found("zucchini").isEmpty, "Search kept the text of an earlier version")
        try require(broken.processingState == .ready && indexer.failedDocuments.isEmpty, "A repaired PDF stayed failed")
        try require(await found("lighthouses") == [broken.id], "A repaired PDF is not searchable")

        // Relaunch: saved text and search survive, nothing is read again, hidden topics stay hidden.
        let revisions = Dictionary(uniqueKeysWithValues: store.documents.map { ($0.id, $0.textRevision) })
        await indexer.stop()
        (store, indexer) = try open(library, suite: suite)
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        try require(store.documents.count == 5 && store.documents.allSatisfy { $0.textRevision == revisions[$0.id] ?? nil },
                    "A relaunch read saved text again")
        let afterRelaunch = await indexer.search("lighthouses").count + (await indexer.search("marmalade").count)
        try require(afterRelaunch == 2, "Search did not survive a relaunch")
        try require(!indexer.smartCollections.contains { $0.id == "leica" } && indexer.hiddenTopics == ["leica"], "A hidden topic returned after relaunch")
        indexer.restoreHiddenTopics()
        await indexer.waitUntilIdle()
        try require(indexer.hiddenTopics.isEmpty, "Hidden topics were not restored")
        // A run that finds nothing to read or group must not make a settled library look busy.
        try require(indexer.isSettled, "A library that was read and grouped did not count as settled")
        indexer.start()
        try require(indexer.isSettled, "Starting a run with nothing to do made the library look unsettled")
        await indexer.waitUntilIdle()
        await indexer.stop()
        print("PASS: text is read in checkpoints, searched with page evidence, analyzed, grouped, re-read after changes, and kept across launches")
        try await phraseFoundAcrossLineBreak(root: root.appendingPathComponent("WrappedPhrase"))
        try await curlyQuotesFoundThroughTheCache(root: root.appendingPathComponent("CurlyQuotes"))
        try await cacheFindsAWordPastAPageThatAddsAVowelSign(root: root.appendingPathComponent("VowelSigns"))
        try await damagedInterruptionCounts(root: root.appendingPathComponent("DamagedCounts"))
        try await readingThatEndsTheAppTwiceSetsThePDFAside(root: root.appendingPathComponent("InterruptedRead"))
        try await searchSaysWhenItsCacheIsBeingPrepared(root: root.appendingPathComponent("EmptiedSearchCache"))
        try await searchCacheIsReadAgainAfterAFailedRead(root: root.appendingPathComponent("UnreadableSearchCache"))
        try await searchErrorGoesAwayOncePagesAreFoundAgain(root: root.appendingPathComponent("SearchErrorCleared"))
        try await damagedSearchCacheIsRebuilt(root: root.appendingPathComponent("DamagedSearchCache"))
        try await searchCacheIsKeptOutOfBackups(root: root.appendingPathComponent("SearchCacheBackups"))
        try await pagesAlreadyReadStaySearchable(root: root.appendingPathComponent("PartlyReadSearch"))
        try await searchResultsArriveWhileTheLibraryKeepsChanging()
        try await openSearchFollowsKeywords(root: root.appendingPathComponent("KeywordSearchRefresh"))
        try await searchResultsFollowLivePDFs(root: root.appendingPathComponent("LivePDFSearch"))
        try await textStorageFaultLeavesPDFsWaiting(root: root.appendingPathComponent("UnavailablePageText"))
        try await textStorageFaultLeavesKeywordsForLater(root: root.appendingPathComponent("UnavailablePageTextKeywords"))
        try await damagedTextStoreIsSetAside(root: root.appendingPathComponent("DamagedPageText"))
        try await workBudgetStopsAndRestartsReading(root: root.appendingPathComponent("WorkBudget"))
        try await rewrittenPDFIsSetAsideUntilTheNextScan(root: root.appendingPathComponent("RewrittenWhileReading"))
    }

    /// A folder in iCloud Drive can rewrite a PDF after a scan and before its next batch is read, or
    /// while a batch is being read. Text of the new version must never be saved under the record the
    /// scan made for the old one, and pages of two versions must never be mixed: the PDF is set aside,
    /// and read again from its first page after the scan the indexer asks for. A second PDF, held at
    /// its first batch, keeps the run from reaching that scan while the set-aside PDF is checked.
    private static func rewrittenPDFIsSetAsideUntilTheNextScan(root: URL) async throws {
        let oldPages = ["A logbook about a kittiwake colony.", "Stores and ballast.", "A fulmar followed the boat.", "Weather notes."]
        let newPages = ["A logbook about a cormorant roost, written again.", "Stores.", "A skua overhead.", "Weather."]
        let oldText = oldPages.joined(separator: "\u{0C}"), newText = newPages.joined(separator: "\u{0C}")
        try require(oldText.utf8.count != newText.utf8.count, "The rewritten fixture has the same length as the original")
        var suites: [String] = []
        defer { for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) } }

        struct Run {
            let store: PDFLibraryStore, indexer: PDFLibraryIndexer, extractor: GatedFixtureExtractor
            let logbook: PDFRecord, tally: PDFRecord
            /// Logbook.pdf's saved text after its first batch, before the rewrite.
            let earlierRevision: String?
            /// Scans since the folder was connected, counted through `store.onScan`.
            let scans: () -> Int
            let states: () -> String
        }

        /// Reads the first batch of Logbook.pdf, then rewrites the file: while its second batch is being
        /// read when `whileReading`, otherwise after reading is paused, with no scan before reading resumes.
        /// Returns once Tally.pdf is held at its first batch.
        func readAndRewrite(_ name: String, whileReading: Bool) async throws -> Run {
            let area = root.appendingPathComponent(name)
            let files = area.appendingPathComponent("Papers"), library = area.appendingPathComponent("Library")
            let suite = "Sheaf.RewrittenWhileReadingChecks." + UUID().uuidString
            suites.append(suite)
            let logbookURL = files.appendingPathComponent("Logbook.pdf")
            try write(oldText, to: logbookURL)
            try write("A census of oystercatchers. A census of oystercatchers.", to: files.appendingPathComponent("Tally.pdf"))
            let store = try PDFLibraryStore(storageDirectory: library)
            let extractor = GatedFixtureExtractor()
            let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
                workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
                extractor: extractor, batchPause: .milliseconds(1))
            func states() -> String {
                store.documents.map {
                    "\($0.relativePath)=\($0.processingState) \($0.textRevision == nil ? "no text" : "text") \($0.processingMessage ?? "nil")"
                }.sorted().joined(separator: ", ")
            }
            /// Waits for reading to get somewhere. The limit only stops a broken check from hanging the others.
            func wait(until what: String, _ reached: () async -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(10)
                while !(await reached()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
                let done = await reached()
                try require(done, "\(name): reading never got as far as \(what): \(states())")
            }
            indexer.pause()
            try require(await store.connectFolder(files) && store.documents.count == 2, "\(name): the rewrite fixtures were not scanned")
            await indexer.waitUntilIdle()
            guard let logbook = store.documents.first(where: { $0.relativePath == "Logbook.pdf" }),
                  let tally = store.documents.first(where: { $0.relativePath == "Tally.pdf" }) else {
                throw Failure(description: "\(name): the rewrite fixtures got no records")
            }
            var scans = 0
            let forward = store.onScan
            store.onScan = { scans += 1; forward?() }

            // The first two pages are read and saved; the batch after them is held.
            await extractor.hold(at: 2)
            indexer.resume()
            try await wait(until: "the second batch of Logbook.pdf") { await extractor.holding && logbook.processingState == .indexing }
            let earlierRevision = logbook.textRevision
            try require(earlierRevision != nil && tally.processingState == .queued,
                        "\(name): the first batch of Logbook.pdf was not saved before the rewrite: \(states())")
            if whileReading {
                // The held batch, once let go, reads the rewritten file.
                try write(newText, to: logbookURL)
            } else {
                indexer.pause()
                await indexer.waitUntilIdle()
                try require(logbook.processingState == .queued && logbook.textRevision == earlierRevision,
                            "\(name): pausing did not keep the first batch of Logbook.pdf: \(states())")
                try write(newText, to: logbookURL)
            }
            await extractor.hold(at: 0)
            if !whileReading { indexer.resume() }
            try await wait(until: "Tally.pdf held at its first batch") { await extractor.holding && tally.processingState == .indexing }
            return Run(store: store, indexer: indexer, extractor: extractor, logbook: logbook, tally: tally,
                       earlierRevision: earlierRevision, scans: { scans }, states: states)
        }

        /// Lifts the hold. The run ends, asks for its one scan, and that scan has the new contents read from page 1.
        func finish(_ name: String, _ run: Run) async throws {
            await run.extractor.hold(at: nil)
            let deadline = ContinuousClock.now + .seconds(10)
            while !(run.logbook.processingState == .ready && run.tally.processingState == .ready), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            await run.indexer.waitUntilIdle()
            try require(run.logbook.processingState == .ready && run.tally.processingState == .ready,
                        "\(name): the set-aside PDF was not read again after the next scan: \(run.states())")
            try require(run.scans() == 1, "\(name): setting the PDF aside was followed by \(run.scans()) scans, not exactly one")
            let newHits = await run.indexer.search("cormorant"), oldHits = await run.indexer.search("kittiwake")
            try require(newHits.map(\.id) == [run.logbook.id] && newHits.first?.pageNumber == 1,
                        "\(name): the rewritten PDF's new contents were not found on page 1 after the scan: \(newHits)")
            try require(oldHits.isEmpty, "\(name): search kept a page of the file's earlier contents: \(oldHits)")
            await run.indexer.stop()
        }

        // Part one: rewritten after reading was paused, and reading resumed with no scan in between.
        let before = try await readAndRewrite("BeforeReading", whileReading: false)
        // Pages 1 and 2 were saved before the rewrite, so reading with no guard would go on at page 3
        // of the new file: `skua` is the word that would be found. `cormorant` is on its page 1.
        let beforeHits = await before.indexer.search("cormorant") + before.indexer.search("skua")
        try require(before.logbook.processingState == .queued &&
                    before.logbook.processingMessage == "Changed in the folder. Waiting for the next scan.",
                    "BeforeReading: a PDF rewritten before its next batch was not set aside until the next scan: \(before.states())")
        try require(before.logbook.textRevision == before.earlierRevision,
                    "BeforeReading: a PDF rewritten before its next batch had its saved text changed: \(before.states())")
        try require(beforeHits.isEmpty, "BeforeReading: the new contents were searchable before a scan identified them: \(beforeHits)")
        try require(before.scans() == 0, "BeforeReading: a scan ran while the second PDF was still being read: \(before.scans())")
        try await finish("BeforeReading", before)

        // Part two: rewritten while its second batch was being read.
        let during = try await readAndRewrite("DuringReading", whileReading: true)
        // The held batch is pages 3 and 4, so `skua` is the new word it could have saved.
        let duringOld = await during.indexer.search("kittiwake")
        let duringNew = await during.indexer.search("cormorant") + during.indexer.search("skua")
        try require(during.logbook.processingState == .queued &&
                    during.logbook.processingMessage == "Changed while being read. Waiting for the next scan.",
                    "DuringReading: a PDF rewritten while being read was not set aside until the next scan: \(during.states())")
        try require(during.logbook.textRevision == nil,
                    "DuringReading: a PDF rewritten while being read kept pages that may mix two versions: \(during.states())")
        try require(duringOld.isEmpty && duringNew.isEmpty,
                    "DuringReading: search showed pages of a PDF set aside for mixing versions: \(duringOld) \(duringNew)")
        try require(during.scans() == 0, "DuringReading: a scan ran while the second PDF was still being read: \(during.scans())")
        try await finish("DuringReading", during)
        print("PASS: a PDF rewritten before or during reading is set aside until the next scan, keeps no pages of two versions, and is read again from page 1 after that scan")
    }

    /// Low Power Mode, heat and page scrolling defer background reading (README.md). Reading must
    /// not start while any of them holds, must stop at the next batch when one begins, and must
    /// start again by itself when it ends, but never in a library the user paused.
    private static func workBudgetStopsAndRestartsReading(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.WorkBudgetChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write(["A logbook about a kittiwake colony.", "Stores and ballast.", "A fulmar followed the boat.",
                   "Weather notes.", "A guillemot ledge at dusk.", "Closing notes."].joined(separator: "\u{0C}"),
                  to: files.appendingPathComponent("Voyage.pdf"))
        try write("A census of oystercatchers. A census of oystercatchers.", to: files.appendingPathComponent("Shore.pdf"))
        try write("Notes on eelgrass meadows. Notes on eelgrass meadows.", to: files.appendingPathComponent("Meadow.pdf"))
        let store = try PDFLibraryStore(storageDirectory: library)
        let budget = BackgroundWorkBudget(monitorsSystem: false), extractor = GatedFixtureExtractor()
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library, workBudget: budget,
                                        preferences: UserDefaults(suiteName: suite)!, extractor: extractor,
                                        batchPause: .milliseconds(1))
        var states: String {
            store.documents.map {
                "\($0.relativePath)=\($0.processingState) \($0.textRevision == nil ? "no text" : "text") \($0.processingMessage ?? "nil")"
            }.sorted().joined(separator: ", ")
        }
        /// Waits for reading to get somewhere. The limit only stops a broken check from hanging the others.
        func wait(until what: String, _ reached: () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !(await reached()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let done = await reached()
            try require(done, "Reading never got as far as \(what): \(states)")
        }

        // Low Power Mode is on before the folder is connected. Nothing is read, even when asked.
        budget.setSystemState(thermal: .nominal, lowPower: true)
        try require(await store.connectFolder(files) && store.documents.count == 3, "The work-budget fixtures were not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        let lowPowerHits = await indexer.search("kittiwake")
        try require(store.documents.allSatisfy { $0.processingState == .queued && $0.textRevision == nil } && lowPowerHits.isEmpty,
                    "PDFs were read in Low Power Mode: \(states), \(lowPowerHits.count) search hits")
        guard let voyage = store.documents.first(where: { $0.relativePath == "Voyage.pdf" }) else {
            throw Failure(description: "Voyage.pdf got no record")
        }

        // Low Power Mode ends. With no start() call, reading begins and reaches the six-page PDF's second batch.
        await extractor.hold(at: 2)
        budget.setSystemState(thermal: .nominal, lowPower: false)
        try await wait(until: "the second batch of Voyage.pdf after Low Power Mode ended") {
            await extractor.holding && voyage.processingState == .indexing
        }

        // The reader is scrolled during that batch. The batch ends, and reading stops there with its pages kept.
        let scrolling = UUID()
        budget.setPDFInteraction(scrolling, active: true)
        await extractor.hold(at: nil)
        await indexer.waitUntilIdle()
        try require(voyage.processingState == .queued && voyage.textRevision != nil && indexer.failedDocuments.isEmpty,
                    "Scrolling a PDF did not stop reading with the pages read so far kept, not failed: \(states)")
        try require(voyage.processingMessage?.hasPrefix("Read 4 of 6 pages") == true && !indexer.isRunning,
                    "Reading went on past the batch under way when a PDF was scrolled: \(states)")

        // Scrolling ends. Reading starts again by itself and finishes every PDF.
        budget.setPDFInteraction(scrolling, active: false)
        try await wait(until: "every PDF read after scrolling ended") {
            store.documents.allSatisfy { $0.processingState == .ready }
        }
        await indexer.waitUntilIdle()
        let pageFive = await indexer.search("guillemot")
        try require(pageFive.map(\.id) == [voyage.id] && pageFive.first?.pageNumber == 5,
                    "Voyage.pdf was not searchable on page 5 after reading restarted: \(pageFive)")

        // The device grows hot. A PDF the next scan finds is not read, even when asked.
        budget.setSystemState(thermal: .serious, lowPower: false)
        try write("A tally of curlews. A tally of curlews.", to: files.appendingPathComponent("Curlew.pdf"))
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        guard let curlew = store.documents.first(where: { $0.relativePath == "Curlew.pdf" }) else {
            throw Failure(description: "Curlew.pdf got no record")
        }
        try require(curlew.processingState == .queued && curlew.textRevision == nil, "A PDF was read while the device was hot: \(states)")

        // The user pauses reading. The heat ending does not read anything.
        indexer.pause()
        budget.setSystemState(thermal: .nominal, lowPower: false)
        await indexer.waitUntilIdle()
        try require(!indexer.isRunning && curlew.processingState == .queued && curlew.textRevision == nil,
                    "The heat ending read a PDF in a library the user paused: \(states)")

        // Resuming reads it.
        indexer.resume()
        await indexer.waitUntilIdle()
        try require(curlew.processingState == .ready, "Resuming after the heat ended did not read the waiting PDF: \(states)")

        // The device grows hot again, in a library that is no longer paused. The next scan's PDF waits.
        budget.setSystemState(thermal: .serious, lowPower: false)
        try write("A tally of plovers. A tally of plovers.", to: files.appendingPathComponent("Plover.pdf"))
        await store.scanFolder()
        await indexer.waitUntilIdle()
        guard let plover = store.documents.first(where: { $0.relativePath == "Plover.pdf" }) else {
            throw Failure(description: "Plover.pdf got no record")
        }
        try require(plover.processingState == .queued && plover.textRevision == nil,
                    "A PDF was read while the device was hot for the second time: \(states)")

        // The heat ends. With no start() call, and nothing else changing, reading begins by itself.
        budget.setSystemState(thermal: .nominal, lowPower: false)
        try await wait(until: "Plover.pdf read after the heat ended") { plover.processingState == .ready }
        await indexer.waitUntilIdle()
        await indexer.stop()
        print("PASS: the work budget stops reading for Low Power Mode, heat and PDF scrolling, keeps the pages already read, starts again by itself when they end, and not in a paused library")
    }

    /// Sheaf's own page-text database cannot be opened, as when its file's permissions are wrong
    /// or the disk is full. That is no fault of any PDF, so every PDF read meanwhile must stay
    /// waiting, with the text already saved for it kept, and be read once the database can be used again.
    /// The message that says so must not outlast the PDFs it is about: it goes when nothing is left
    /// waiting to be read, however that came about. `textStorageFaultKeepsPagesAlreadySaved` is the
    /// part about saved text.
    private static func textStorageFaultLeavesPDFsWaiting(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.UnavailablePageTextChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write("A survey of salt marshes. A survey of salt marshes.", to: files.appendingPathComponent("First.pdf"))
        var (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files) && store.documents.count == 1, "The text-storage fixture was not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        try require(store.documents.first?.processingState == .ready, "The first text-storage fixture was not read")
        guard getuid() != 0 else {
            await indexer.stop()
            print("SKIP: text-storage fault check needs a non-root user")
            return
        }
        await indexer.stop()

        // Sheaf's page-text database cannot be opened at the next launch, which finds two new PDFs.
        let database = library.appendingPathComponent("PageText.leased-v2.sqlite").path
        guard let permissions = try FileManager.default.attributesOfItem(atPath: database)[.posixPermissions] else {
            throw Failure(description: "The page-text database's permissions could not be read")
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: database) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: database)
        try require(!FileManager.default.isReadableFile(atPath: database), "The page-text database could not be made unreadable for the check")
        try write("Notes on cordgrass spread.\u{0C}Notes on tidal creeks.", to: files.appendingPathComponent("Second.pdf"))
        try write("A count of wading birds.", to: files.appendingPathComponent("Third.pdf"))
        (store, indexer) = try open(library, suite: suite)
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        let added = store.documents.filter { ["Second.pdf", "Third.pdf"].contains($0.relativePath) }
        var states: String { store.documents.map { "\($0.relativePath)=\($0.processingState) \($0.processingMessage ?? "nil")" }.sorted().joined(separator: ", ") }
        try require(added.count == 2, "The two new PDFs got no records: \(states)")
        try require(!store.documents.contains { $0.processingState == .failed } && indexer.failedDocuments.isEmpty,
                    "A fault in Sheaf's own text storage marked PDFs as failed: \(states)")
        try require(added.allSatisfy { $0.processingState == .queued } && indexer.pendingCount == 2,
                    "PDFs read while Sheaf's own text storage failed were not left waiting to be read: \(states)")
        try require(store.errorMessage == nil, "A fault in Sheaf's own text storage was shown as an alert: \(store.errorMessage ?? "nil")")
        try require(indexer.readingError == PageTextError.unavailable.localizedDescription,
                    "Reading stopped for a fault in Sheaf's own text storage without saying so: \(indexer.readingError ?? "nil")")
        // Nothing is being read, so neither PDF's row may go on saying "Reading…".
        try require(added.allSatisfy { $0.processingMessage == nil },
                    "A PDF left waiting by a fault in Sheaf's own text storage still said it was being read: \(states)")

        // The cause clears. The next start reads both PDFs.
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: database)
        indexer.start()
        await indexer.waitUntilIdle()
        try require(added.allSatisfy { $0.processingState == .ready && $0.textRevision != nil } && indexer.pendingCount == 0,
                    "PDFs left waiting were not read once Sheaf's own text storage could be used again: \(states)")
        try require(indexer.readingError == nil, "The reading error stayed after pages were saved again: \(indexer.readingError ?? "nil")")
        let second = added.first { $0.relativePath == "Second.pdf" }
        let hits = await indexer.search("cordgrass")
        try require(hits.map(\.id) == second.map { [$0.id] } && hits.first?.pageNumber == 1,
                    "A PDF read once Sheaf's own text storage could be used again was not searchable on its page: \(hits)")
        await indexer.stop()

        // The fault is back at the next launch, which finds one new PDF. No page of that PDF is ever
        // saved: it is hidden, and once the cause clears it cannot be read for a fault of its own.
        // Each time nothing is left waiting to be read, so the message about Sheaf's storage must go.
        let unavailable = PageTextError.unavailable.localizedDescription
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: database)
        try write("UNREADABLE", to: files.appendingPathComponent("Sealed.pdf"))
        (store, indexer) = try open(library, suite: suite)
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        guard let sealed = store.documents.first(where: { $0.relativePath == "Sealed.pdf" }) else {
            throw Failure(description: "Sealed.pdf got no record: \(states)")
        }
        try require(sealed.processingState == .queued && indexer.pendingCount == 1 && indexer.readingError == unavailable,
                    "The fault in Sheaf's own text storage did not leave the new PDF waiting with the reason shown: \(states), \(indexer.readingError ?? "nil")")
        try require(store.hide(sealed), "Hide failed")
        await indexer.waitUntilIdle()
        try require(indexer.pendingCount == 0 && indexer.readingError == nil,
                    "Reading was still said to be stopped by Sheaf's own text storage after the only waiting PDF was hidden: \(indexer.pendingCount) waiting to be read, \(indexer.readingError ?? "nil")")
        try require(store.unhide(sealed), "Unhide failed")
        await indexer.waitUntilIdle()
        try require(sealed.processingState == .queued && indexer.pendingCount == 1 && indexer.readingError == unavailable,
                    "A PDF shown again while Sheaf's own text storage still failed was not left waiting with the reason shown: \(states), \(indexer.readingError ?? "nil")")
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: database)
        indexer.start()
        await indexer.waitUntilIdle()
        try require(sealed.processingState == .failed && sealed.processingMessage == "This fixture cannot be read." &&
                    indexer.pendingCount == 0,
                    "A PDF that cannot be read was not reported as failed for its own fault once Sheaf's text storage could be used again: \(states)")
        try require(indexer.readingError == nil,
                    "Reading was still said to be stopped by Sheaf's own text storage after the waiting PDF failed for a fault of its own: \(indexer.readingError ?? "nil")")
        await indexer.stop()

        try await textStorageFaultKeepsPagesAlreadySaved(root: root.appendingPathComponent("PartlyRead"))
        print("PASS: a fault in Sheaf's own text storage leaves PDFs waiting to be read, not failed, says so, and they are read once it clears (a waiting PDF does not say it is being read; the message goes when nothing is left waiting, and with the first pages saved; pages saved before the fault are kept, and reading goes on after them)")
    }

    /// The rest of `textStorageFaultLeavesPDFsWaiting`: a PDF with two of its six pages saved meets
    /// the fault. It must keep that saved text and its progress, and once the database can be used
    /// again reading must go on after those pages, not start over from page 1. The message must go
    /// with the first batch saved, while the PDF is still being read.
    private static func textStorageFaultKeepsPagesAlreadySaved(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.UnavailablePageTextChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write(["A logbook about a kittiwake colony.", "Stores and ballast.", "A fulmar followed the boat.",
                   "Weather notes.", "A guillemot ledge at dusk.", "Closing notes."].joined(separator: "\u{0C}"),
                  to: files.appendingPathComponent("Voyage.pdf"))
        let extractor = GatedFixtureExtractor()
        func launch() throws -> (PDFLibraryStore, PDFLibraryIndexer) {
            let store = try PDFLibraryStore(storageDirectory: library)
            let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
                workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
                extractor: extractor, batchPause: .milliseconds(1))
            return (store, indexer)
        }
        var (store, indexer) = try launch()
        var states: String {
            store.documents.map {
                "\($0.relativePath)=\($0.processingState) \($0.textRevision == nil ? "no text" : "text") \($0.processingMessage ?? "nil")"
            }.sorted().joined(separator: ", ")
        }
        /// Waits for the held batch. The limit only stops a broken check from hanging the others.
        func waitUntilHolding(_ what: String) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !(await extractor.holding), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let holding = await extractor.holding
            try require(holding, "Reading never got as far as \(what): \(states)")
        }

        // Two pages are read and saved. The user pauses during the next batch, and Sheaf is closed.
        indexer.pause()
        try require(await store.connectFolder(files) && store.documents.count == 1, "The partly read text-storage fixture was not scanned")
        await indexer.waitUntilIdle()
        await extractor.hold(at: 2)
        indexer.resume()
        try await waitUntilHolding("the second batch of Voyage.pdf")
        indexer.pause()
        await indexer.waitUntilIdle()
        let saved = store.documents.first?.textRevision
        try require(saved != nil && store.documents.first?.processingState == .queued,
                    "The first batch of Voyage.pdf was not saved before the pause: \(states)")
        await indexer.stop()

        // Sheaf's page-text database cannot be opened at the next launch, and the user resumes reading.
        let database = library.appendingPathComponent("PageText.leased-v2.sqlite").path
        guard let permissions = try FileManager.default.attributesOfItem(atPath: database)[.posixPermissions] else {
            throw Failure(description: "The page-text database's permissions could not be read")
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: database) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: database)
        try require(!FileManager.default.isReadableFile(atPath: database), "The page-text database could not be made unreadable for the check")
        (store, indexer) = try launch()
        await store.scanFolder()
        indexer.resume()
        await indexer.waitUntilIdle()
        guard let voyage = store.documents.first else { throw Failure(description: "Voyage.pdf got no record") }
        try require(voyage.processingState == .queued && indexer.failedDocuments.isEmpty && indexer.pendingCount == 1 &&
                    indexer.readingError == PageTextError.unavailable.localizedDescription,
                    "A partly read PDF was not left waiting, with the reason shown, by a fault in Sheaf's own text storage: \(states), \(indexer.readingError ?? "nil")")
        try require(voyage.textRevision == saved,
                    "A fault in Sheaf's own text storage dropped the pages already saved for a PDF: \(states)")
        try require(voyage.processingMessage?.hasPrefix("Read 2 of 6 pages") == true,
                    "A fault in Sheaf's own text storage lost a partly read PDF's progress: \(states)")

        // The cause clears. The batch after the saved pages is read and saved, which ends the
        // message while the last batch is still being read.
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: database)
        let readBefore = await extractor.starts.count
        await extractor.hold(at: 4)
        indexer.start()
        try await waitUntilHolding("the last batch of Voyage.pdf once the text storage could be used again")
        try require(voyage.processingState == .indexing && indexer.pendingCount == 1 && indexer.readingError == nil,
                    "The reading error stayed after pages were saved again, while the PDF was still being read: \(states), \(indexer.readingError ?? "nil")")
        await extractor.hold(at: nil)
        await indexer.waitUntilIdle()
        let starts = Array(await extractor.starts.dropFirst(readBefore))
        try require(voyage.processingState == .ready && starts == [2, 4],
                    "Reading did not go on after the pages saved before the fault (batches began at page indexes \(starts)): \(states)")
        await indexer.stop()
    }

    /// Suggests keywords as the app does, and holds the PDF with one file name until the check
    /// lifts the hold or the work is cancelled, so the check can look at the indexer while other
    /// PDFs still wait for their keywords. It can also find one PDF's saved text damaged.
    private actor GatedFixtureAnalyzer: InsightAnalyzing {
        private let intelligence = LibraryIntelligence()
        private var gate: String?
        private var damaged: String?
        private(set) var holding = false

        func hold(at filename: String?) { gate = filename; holding = false }
        func findDamaged(_ filename: String?) { damaged = filename }

        func analyze(digest: String, filename: String, snapshot: PageTextSnapshot) async throws -> DocumentInsights {
            while filename == gate {
                holding = true
                try await Task.sleep(for: .milliseconds(20))
            }
            guard filename != damaged else { throw PageTextError.invalidCheckpoint }
            return try await intelligence.analyze(digest: digest, filename: filename, snapshot: snapshot)
        }
    }

    /// Sheaf's own page-text database cannot be opened while PDFs that were already read wait for
    /// suggested keywords, as every PDF does once after an update that works keywords out differently.
    /// That is no fault of any PDF. None may be marked as a PDF whose keywords could not be worked
    /// out: the mark lasts until the PDF is read again, which Details offers only for a PDF that
    /// failed or needs review. The run must stop and say why, and the next start once the database
    /// can be used again must suggest keywords for every PDF. The message must go with the first
    /// keywords saved, while the other PDFs still wait for theirs.
    private static func textStorageFaultLeavesKeywordsForLater(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.UnavailablePageTextChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write("A survey of salt marshes. The marshes hold the spring tide.", to: files.appendingPathComponent("Marshes.pdf"))
        try write("Notes on cordgrass spread. The cordgrass holds the mud.", to: files.appendingPathComponent("Cordgrass.pdf"))
        try write("A count of curlews. The curlews feed on the mudflats.", to: files.appendingPathComponent("Curlews.pdf"))
        let analyzer = GatedFixtureAnalyzer()
        func launch() throws -> (PDFLibraryStore, PDFLibraryIndexer) {
            let store = try PDFLibraryStore(storageDirectory: library)
            let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
                workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
                extractor: FixtureExtractor(), analyzer: analyzer, batchPause: .milliseconds(1))
            return (store, indexer)
        }
        var (store, indexer) = try launch()
        var states: String {
            store.documents.map {
                "\($0.relativePath)=\($0.processingState) \($0.hasCurrentInsights ? "\($0.automaticTags.count) keywords" : "no current keywords") \($0.analysisFailedRevision == nil ? "not marked" : "marked")"
            }.sorted().joined(separator: ", ")
        }
        func everyPDFHasKeywords() -> Bool {
            store.documents.count == 3 && store.documents.allSatisfy {
                $0.processingState == .ready && $0.hasCurrentInsights && !$0.automaticTags.isEmpty && $0.analysisFailedRevision == nil
            }
        }
        try require(await store.connectFolder(files) && store.documents.count == 3, "The keyword fixtures were not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        try require(everyPDFHasKeywords(), "The keyword fixtures were not read and given keywords: \(states)")
        await indexer.stop()
        guard getuid() != 0 else {
            print("SKIP: text-storage fault check for suggested keywords needs a non-root user")
            return
        }

        // The keywords are out of date, as a build that works them out differently finds them.
        try require(store.saveProcessing {
            for document in store.documents { document.insightsVersion = DocumentInsights.currentVersion - 1 }
        }, "The fixtures' keywords could not be made out of date")
        try require(store.documents.allSatisfy { !$0.hasCurrentInsights && $0.automaticTags.isEmpty && $0.analysisFailedRevision == nil },
                    "The fixtures' keywords were not out of date before the fault: \(states)")

        // Sheaf's page-text database cannot be opened at the next launch.
        let database = library.appendingPathComponent("PageText.leased-v2.sqlite").path
        guard let permissions = try FileManager.default.attributesOfItem(atPath: database)[.posixPermissions] else {
            throw Failure(description: "The page-text database's permissions could not be read")
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: database) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: database)
        try require(!FileManager.default.isReadableFile(atPath: database), "The page-text database could not be made unreadable for the check")
        (store, indexer) = try launch()
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        try require(store.documents.count == 3 && store.documents.allSatisfy { $0.processingState == .ready && !$0.hasCurrentInsights } &&
                    indexer.failedDocuments.isEmpty,
                    "The fault in Sheaf's own text storage did not leave three read PDFs waiting for keywords: \(states)")
        let marked = store.documents.filter { $0.analysisFailedRevision != nil }.count
        try require(marked == 0,
                    "A fault in Sheaf's own text storage marked \(marked) of 3 PDFs as ones whose keywords could not be worked out, so they are never suggested: \(states)")
        try require(indexer.readingError == PageTextError.unavailable.localizedDescription,
                    "Working out keywords stopped for a fault in Sheaf's own text storage without saying so: \(indexer.readingError ?? "nil")")
        try require(store.errorMessage == nil, "A fault in Sheaf's own text storage was shown as an alert: \(store.errorMessage ?? "nil")")
        try require(!indexer.isSettled, "PDFs still waiting for keywords counted as a library with nothing left to do: \(states)")

        // The cause clears. The next start works out the keywords. The second PDF is held, so the
        // first has its keywords saved while the others still wait: the message must be gone by then.
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: database)
        await analyzer.hold(at: store.documents[1].filename)
        indexer.start()
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await analyzer.holding), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let holding = await analyzer.holding
        try require(holding, "Keywords were not worked out once Sheaf's own text storage could be used again: \(states)")
        let current = store.documents.filter(\.hasCurrentInsights).count
        try require(current == 1 && indexer.isRunning,
                    "The PDF before the held one did not have its keywords saved while the others waited (\(current) of 3 have keywords): \(states)")
        try require(indexer.readingError == nil,
                    "The reading error stayed after keywords were saved again, while other PDFs still waited for theirs: \(indexer.readingError ?? "nil")")
        await analyzer.hold(at: nil)
        await indexer.waitUntilIdle()
        try require(everyPDFHasKeywords(),
                    "PDFs left waiting for keywords did not get them once Sheaf's own text storage could be used again: \(states)")
        try require(indexer.readingError == nil && indexer.isSettled,
                    "The reading error stayed, or the library still looked busy, after every PDF had its keywords: \(indexer.readingError ?? "nil")")

        // A PDF whose own saved text is damaged is another matter, and is still marked: its fault
        // would be met again at every start, and the PDFs after it must not wait behind it.
        let damaged = store.documents[0]
        await analyzer.findDamaged(damaged.filename)
        try require(store.saveProcessing {
            for document in store.documents { document.insightsVersion = DocumentInsights.currentVersion - 1 }
        }, "The fixtures' keywords could not be made out of date a second time")
        indexer.start()
        await indexer.waitUntilIdle()
        try require(damaged.analysisFailedRevision != nil && damaged.analysisFailedRevision == damaged.textRevision && !damaged.hasCurrentInsights,
                    "A PDF whose own saved text is damaged was not marked as one whose keywords could not be worked out: \(states)")
        try require(store.documents.filter { $0 !== damaged }.allSatisfy { $0.hasCurrentInsights && $0.analysisFailedRevision == nil } &&
                    indexer.readingError == nil && indexer.isSettled,
                    "One PDF's damaged saved text kept the PDFs after it from their keywords, or was shown as a fault in Sheaf's own text storage: \(states), \(indexer.readingError ?? "nil")")
        await indexer.stop()
        print("PASS: a fault in Sheaf's own text storage leaves suggested keywords to be worked out later, marks no PDF, says so, and every PDF gets its keywords once it clears (the message goes with the first keywords saved, while other PDFs still wait; a PDF whose own saved text is damaged is still marked, and the PDFs after it get their keywords)")
    }

    /// What is wrong with Sheaf's saved page text at the launch `damagedTextStoreIsSetAside` checks.
    private enum TextStoreFault: String {
        case overwritten = "overwritten past its first pages"
        case noDatabase = "replaced by text that is no database"
        case cannotBeOpened = "not allowed to be opened"
    }

    /// Sheaf's saved page text is damaged on disk, as after a storage fault or a copy taken while it
    /// was being written. A file that cannot be opened may be usable again later; a damaged one never
    /// is, so left in place it would keep every new PDF unread at every launch. The damaged file must
    /// be set aside under one kept name, not deleted, and reading must go on in a fresh one. No file
    /// in the user's folder and nothing the user wrote may change, and a PDF read earlier is read
    /// again when its text is next asked for. A file that only cannot be opened is not damaged: it
    /// must stay where it is with all its text, and the new PDF must wait as before.
    private static func damagedTextStoreIsSetAside(root: URL) async throws {
        try await textStoreFault(.overwritten, root: root.appendingPathComponent("Overwritten"))
        try await textStoreFault(.noDatabase, root: root.appendingPathComponent("NoDatabase"))
        if getuid() != 0 {
            try await textStoreFault(.cannotBeOpened, root: root.appendingPathComponent("CannotBeOpened"))
        } else {
            print("SKIP: the part of the damaged-text-store check about a file that cannot be opened needs a non-root user")
        }
        try await textStoreIsSetAsideOnlyWhenDamaged(root: root.appendingPathComponent("StoreAlone"))
        try await soundTextStoreIsNotSetAside(root: root.appendingPathComponent("SoundStore"))
        print("PASS: a damaged text store is set aside and new PDFs are read (overwritten past its first pages, or replaced by text that is no database: the damaged file is kept as it was found under one name, the new PDF is read and found by search, no PDF is failed or marked, no file in the folder and nothing the user wrote changes, and a PDF read earlier is read again when its text is asked for; a file that only cannot be opened is left where it is with its text; a store SQLite finds sound, or whose text is in use, is never moved; a later damaged store takes the one kept name; a legacy file that is no database keeps its error and its place; and damage met again in the same launch leaves the PDF waiting with the reason shown)")
    }

    /// The rest of `damagedTextStoreIsSetAside`, asked of the page-text store itself. It moves a
    /// store only when SQLite finds that store damaged and none of its text is in use, and it
    /// keeps one damaged store: a later one takes the kept name.
    private static func textStoreIsSetAsideOnlyWhenDamaged(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pageText = PageTextStore(url: root.appendingPathComponent("PageText.sqlite"))
        let database = root.appendingPathComponent("PageText.leased-v2.sqlite")
        let aside = root.appendingPathComponent("PageText.leased-v2.damaged.sqlite")
        let pages = (1...40).map { ExtractedPage(number: $0, text: "Page \($0) of a logbook about a kittiwake colony.") }
        let encoded = try JSONEncoder().encode(pages)
        /// Every file kept from a damaged store.
        func kept() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("damaged") }.sorted()
        }
        func firstPage(_ revision: String) async throws -> String? {
            guard let snapshot = try await pageText.snapshot(revision: revision) else { return nil }
            return try PageTextReader(snapshot).page(1).text
        }
        /// Damages the store's file where it is, after all its text is in that one file, and
        /// returns the damaged file as it is then.
        func damage(_ fault: TextStoreFault) throws -> Data {
            var connection: OpaquePointer?
            defer { sqlite3_close(connection) }
            try require(sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_exec(connection, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK,
                        "The saved page text could not be checkpointed")
            let handle = try FileHandle(forWritingTo: database)
            defer { try? handle.close() }
            if fault == .overwritten {
                let size = try handle.seekToEnd()
                try require(size > 8_192, "The saved page text is too small to damage past its first pages: \(size) bytes")
                try handle.seek(toOffset: 8_192)
                try handle.write(contentsOf: Data(repeating: 0xFF, count: Int(size) - 8_192))
            } else {
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: Data("These are plain words, and no database.\n".utf8))
            }
            try handle.synchronize()
            return try Data(contentsOf: database)
        }

        // A sound store stays where it is, whether or not its text is in use.
        var held: PageTextSnapshot? = try await pageText.migrate(revision: "first", encodedPages: encoded)
        try require(held?.count == pages.count, "The store's fixture text was not saved")
        var moved = try await pageText.setAsideDamaged()
        // The snapshot is in use until here, whatever the compiler makes of its last reading.
        withExtendedLifetime(held) {}
        try require(!moved && kept().isEmpty, "A text store whose text was in use was not left alone")
        held = nil
        try require(try await pageText.setAsideDamaged() && kept().isEmpty, "A sound text store was set aside")
        try require(try await firstPage("first") == pages[0].text, "A sound text store lost its text when asked to set a damaged one aside")

        // Damaged while its text is in use: nothing moves until the text is let go.
        held = try await pageText.snapshot(revision: "first")
        try require(held != nil, "The store's fixture text could not be opened before the damage")
        let overwritten = try damage(.overwritten)
        moved = try await pageText.setAsideDamaged()
        withExtendedLifetime(held) {}
        try require(!moved && kept().isEmpty && Data(contentsOf: database) == overwritten,
                    "A damaged text store was moved while its text was in use")
        held = nil
        try require(try await pageText.setAsideDamaged(), "A damaged text store whose text was no longer in use was not set aside")
        // The store goes with its `-wal` and `-shm` files, and only its lock files stay behind.
        let name = aside.lastPathComponent
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.contains("damaged") }.sorted()
        try require(try kept() == [name, name + "-shm", name + "-wal"] && Data(contentsOf: aside) == overwritten,
                    "The damaged text store was not kept as it was found, with its own files, under its one name: \(try kept())")
        try require(left == ["PageText.leased-v2.sqlite.initializing", "PageText.leased-v2.sqlite.readers"],
                    "Setting a damaged text store aside left more than its lock files, or moved one: \(left)")
        try require(try await firstPage("first") == nil, "The fresh text store holds text of the damaged one")
        _ = try await pageText.migrate(revision: "second", encodedPages: encoded)
        try require(try await firstPage("second") == pages[0].text, "The fresh text store could not save and return text")

        // Damaged again, another way, and with no `-wal` or `-shm` file of its own, as a store put
        // back from a copy of its one file has none. The one kept name now holds the later damaged
        // store, and nothing is left there of the earlier one.
        let noDatabase = try damage(.noDatabase)
        for suffix in ["-wal", "-shm"] { try FileManager.default.removeItem(atPath: database.path + suffix) }
        try require(try await pageText.setAsideDamaged(), "A text store that is no database was not set aside")
        try require(try kept() == [name] && Data(contentsOf: aside) == noDatabase && noDatabase != overwritten,
                    "A later damaged text store did not take the one kept name, or files of the earlier one stayed: \(try kept())")
        _ = try await pageText.migrate(revision: "third", encodedPages: encoded)
        try require(try await firstPage("third") == pages[0].text, "The second fresh text store could not save and return text")
        try require(try await firstPage("second") == nil, "The second fresh text store holds text of a damaged one")

        // The legacy file beside the store is another matter. One that is no database keeps the
        // error it always had, is not called damaged, and stays as it is; nothing else moves either.
        let legacy = root.appendingPathComponent("PageText.sqlite")
        let unreadable = Data("These are plain words, and no database.\n".utf8)
        try unreadable.write(to: legacy)
        do {
            _ = try await pageText.snapshot(revision: "only in the legacy file")
            throw Failure(description: "A legacy text file that is no database was read")
        } catch let error as PageTextError {
            try require(error == .unavailable,
                        "A legacy text file that is no database was reported as \(error), not as storage that cannot be used")
        }
        try require(try await pageText.setAsideDamaged() && kept() == [name] && Data(contentsOf: aside) == noDatabase &&
                    Data(contentsOf: legacy) == unreadable,
                    "A legacy text file that is no database was moved or changed, or the store beside it was: \(try kept())")
        try require(try await firstPage("third") == pages[0].text, "The store beside a legacy file that is no database lost its text")
        try require(FileManager.default.fileExists(atPath: database.path + ".readers") &&
                    FileManager.default.fileExists(atPath: database.path + ".initializing"),
                    "Setting a damaged text store aside moved a lock file")
    }

    /// Says a PDF's saved page text is damaged, as SQLite would, however sound the store is.
    private actor DamageReportingAnalyzer: InsightAnalyzing {
        private(set) var calls = 0

        func analyze(digest: String, filename: String, snapshot: PageTextSnapshot) async throws -> DocumentInsights {
            calls += 1
            throw PageTextError.damaged
        }
    }

    /// The rest of `damagedTextStoreIsSetAside`, for damage that is reported while SQLite finds the
    /// store sound, and for damage met again after the one look a launch gets. Nothing may be
    /// moved, no text may be lost, and the work must stop with the PDF waiting and the reason
    /// shown, not go round for ever and not mark the PDF.
    private static func soundTextStoreIsNotSetAside(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.DamagedPageTextChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let pages = ["A survey of salt marshes.", "The marshes hold the spring tide."]
        try write(pages.joined(separator: "\u{0C}"), to: files.appendingPathComponent("Marshes.pdf"))
        let analyzer = DamageReportingAnalyzer()
        let store = try PDFLibraryStore(storageDirectory: library)
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
            workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
            extractor: FixtureExtractor(), analyzer: analyzer, batchPause: .milliseconds(1))
        var states: String {
            store.documents.map {
                "\($0.relativePath)=\($0.processingState) \($0.textRevision == nil ? "no text" : "text") \($0.analysisFailedRevision == nil ? "not marked" : "marked")"
            }.sorted().joined(separator: ", ") + "; reading error: \(indexer.readingError ?? "nil")"
        }
        func kept() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: library.path).filter { $0.contains("damaged") }
        }
        // One run, begun by the resume: the PDF is read, its keywords meet the report, the store is
        // looked at once and found sound, the keywords are tried once more, and the work stops.
        indexer.pause()
        try require(await store.connectFolder(files) && store.documents.count == 1, "The sound-store fixture was not scanned")
        await indexer.waitUntilIdle()
        indexer.resume()
        await indexer.waitUntilIdle()
        guard let marshes = store.documents.first else { throw Failure(description: "Marshes.pdf got no record") }
        let revision = marshes.textRevision
        var calls = await analyzer.calls
        try require(marshes.processingState == .ready && revision != nil && marshes.analysisFailedRevision == nil &&
                    indexer.failedDocuments.isEmpty && !indexer.isSettled,
                    "Damage reported in a sound text store failed or marked the PDF, or left nothing waiting: \(states)")
        try require(calls == 2, "Keywords were tried \(calls) times in one run after damage was reported, not once more after the one look: \(states)")
        try require(indexer.readingError == PageTextError.damaged.localizedDescription,
                    "The work stopped for damaged page text without saying so: \(states)")
        try require(try kept().isEmpty, "A text store that SQLite finds sound was set aside: \(try kept())")

        // A later start in the same launch tries the PDF again and does not look a second time.
        indexer.start()
        await indexer.waitUntilIdle()
        calls = await analyzer.calls
        try require(calls == 3 && indexer.readingError == PageTextError.damaged.localizedDescription && marshes.analysisFailedRevision == nil,
                    "A later start did not try the keywords once and stop again (\(calls) tries): \(states)")
        try require(try kept().isEmpty, "A text store that SQLite finds sound was set aside by a later start: \(try kept())")
        guard let snapshot = try await indexer.textSnapshot(for: marshes) else {
            throw Failure(description: "A sound text store lost a PDF's text after damage was reported: \(states)")
        }
        let reader = try PageTextReader(snapshot)
        try require(marshes.textRevision == revision && snapshot.count == pages.count &&
                    reader.page(1).text == pages[0] && reader.page(2).text == pages[1],
                    "A sound text store's pages changed after damage was reported: \(states)")
        await indexer.stop()
    }

    /// One launch of `damagedTextStoreIsSetAside`: two PDFs are read, Sheaf is closed, its saved
    /// page text meets `fault`, and the next launch finds a third PDF in the folder.
    private static func textStoreFault(_ fault: TextStoreFault, root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.DamagedPageTextChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let marshPages = ["A survey of salt marshes.", "The marshes hold the spring tide.", "Cordgrass spreads along the creeks.",
                          "Glasswort grows on the bare mud.", "Closing notes on the marshes."]
        let creekPages = ["Notes on tidal creeks.", "The creeks drain the marsh at the ebb.", "Closing notes on the creeks."]
        let curlewPages = ["A count of curlews.", "The curlews feed on the mudflats.", "Closing notes on the curlews."]
        try write(marshPages.joined(separator: "\u{0C}"), to: files.appendingPathComponent("Marshes.pdf"))
        try write(creekPages.joined(separator: "\u{0C}"), to: files.appendingPathComponent("Creeks.pdf"))
        let database = library.appendingPathComponent("PageText.leased-v2.sqlite")
        let aside = library.appendingPathComponent("PageText.leased-v2.damaged.sqlite")
        let title = "Marsh survey", notes = "For the spring walk."
        var tags: [String] = [], marshRevision: String?

        // Sheaf reads two PDFs, the user names one of them, and Sheaf is closed. The store and the
        // indexer are released with this block, so nothing of that launch holds the saved text.
        do {
            let (store, indexer) = try open(library, suite: suite)
            try require(await store.connectFolder(files) && store.documents.count == 2, "The damaged-text fixtures were not scanned")
            indexer.start()
            await indexer.waitUntilIdle()
            guard let marshes = store.documents.first(where: { $0.relativePath == "Marshes.pdf" }) else {
                throw Failure(description: "Marshes.pdf got no record")
            }
            try require(store.documents.allSatisfy { $0.processingState == .ready && $0.textRevision != nil },
                        "The damaged-text fixtures were not read before the fault")
            try require(store.update(marshes, title: title, context: notes, tags: ["fieldwork"], collectionIDs: []), "Edit failed")
            tags = marshes.tags
            marshRevision = marshes.textRevision
            await indexer.waitUntilIdle()
            await indexer.stop()
        }

        // All the saved text is in the one file before the fault, as after an ordinary quit.
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        try require(sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                    sqlite3_exec(connection, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK,
                    "The saved page text could not be checkpointed")
        sqlite3_close(connection)
        connection = nil
        let sound = try Data(contentsOf: database)
        guard let permissions = try FileManager.default.attributesOfItem(atPath: database.path)[.posixPermissions] else {
            throw Failure(description: "The page-text database's permissions could not be read")
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: database.path) }
        switch fault {
        case .overwritten:
            try require(sound.count > 8_192, "The saved page text is too small to damage past its first pages: \(sound.count) bytes")
            let handle = try FileHandle(forWritingTo: database)
            try handle.seek(toOffset: 8_192)
            try handle.write(contentsOf: Data(repeating: 0xFF, count: sound.count - 8_192))
            try handle.close()
        case .noDatabase:
            try Data("These are plain words, and no database.\n".utf8).write(to: database)
        case .cannotBeOpened:
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: database.path)
            try require(!FileManager.default.isReadableFile(atPath: database.path),
                        "The page-text database could not be made unreadable for the check")
        }
        let found = fault == .cannotBeOpened ? sound : try Data(contentsOf: database)
        try require(fault == .cannotBeOpened || found != sound, "The check did not damage the saved page text")

        // The next launch finds a third PDF in the folder.
        try write(curlewPages.joined(separator: "\u{0C}"), to: files.appendingPathComponent("Curlews.pdf"))
        func folder() throws -> [String: Data] {
            var contents: [String: Data] = [:]
            for name in try FileManager.default.contentsOfDirectory(atPath: files.path) {
                contents[name] = try Data(contentsOf: files.appendingPathComponent(name))
            }
            return contents
        }
        let folderBefore = try folder()
        let (store, indexer) = try open(library, suite: suite)
        var states: String {
            store.documents.map {
                "\($0.relativePath)=\($0.processingState) \($0.textRevision == nil ? "no text" : "text") \($0.analysisFailedRevision == nil ? "not marked" : "marked") \($0.processingMessage ?? "nil")"
            }.sorted().joined(separator: ", ") + "; reading error: \(indexer.readingError ?? "nil")"
        }
        func pages(of document: PDFRecord) async throws -> [String]? {
            guard let snapshot = try await indexer.textSnapshot(for: document) else { return nil }
            let reader = try PageTextReader(snapshot)
            return try (1...max(1, snapshot.count)).filter { $0 <= snapshot.count }.map { try reader.page($0).text }
        }
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        guard let curlews = store.documents.first(where: { $0.relativePath == "Curlews.pdf" }),
              let marshes = store.documents.first(where: { $0.relativePath == "Marshes.pdf" }) else {
            throw Failure(description: "The PDFs of the damaged-text check have no records: \(states)")
        }
        try require(store.documents.count == 3 && !store.documents.contains { $0.processingState == .failed } &&
                    indexer.failedDocuments.isEmpty,
                    "Saved page text that was \(fault.rawValue) marked PDFs as failed: \(states)")
        try require(!store.documents.contains { $0.analysisFailedRevision != nil },
                    "Saved page text that was \(fault.rawValue) marked PDFs as ones whose keywords could not be worked out: \(states)")
        try require(store.errorMessage == nil, "Saved page text that was \(fault.rawValue) was shown as an alert: \(store.errorMessage ?? "nil")")

        if fault == .cannotBeOpened {
            // Not damage: nothing is set aside, the new PDF waits, and the text is all still there
            // once the file can be opened again.
            try require(curlews.processingState == .queued && indexer.pendingCount == 1 &&
                        indexer.readingError == PageTextError.unavailable.localizedDescription,
                        "A text store that could not be opened did not leave the new PDF waiting with the reason shown: \(states)")
            try require(!FileManager.default.fileExists(atPath: aside.path) && FileManager.default.fileExists(atPath: database.path),
                        "A text store that only could not be opened was set aside")
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: database.path)
            try require(try Data(contentsOf: database) == sound, "A text store that could not be opened was changed meanwhile")
            indexer.start()
            await indexer.waitUntilIdle()
            try require(curlews.processingState == .ready && indexer.readingError == nil && !FileManager.default.fileExists(atPath: aside.path),
                        "The new PDF was not read once the text store could be opened again, or the store was set aside: \(states)")
            let kept = try await pages(of: marshes)
            try require(marshes.textRevision == marshRevision && kept == marshPages && marshes.processingState == .ready,
                        "A text store that only could not be opened lost the text of a PDF read earlier: \(states)")
            try require(try await pages(of: curlews) == curlewPages, "The new PDF's pages were not saved: \(states)")
            try require(try folder() == folderBefore, "A file in the user's folder changed")
            await indexer.stop()
            return
        }

        // The damaged file is set aside as it was found, and the new PDF is read into a fresh one.
        try require(curlews.processingState == .ready && indexer.pendingCount == 0,
                    "A PDF added after Sheaf's saved page text was \(fault.rawValue) was left unread: \(states)")
        try require(indexer.readingError == nil,
                    "Reading was still said to be stopped after saved page text that was \(fault.rawValue): \(states)")
        try require(FileManager.default.fileExists(atPath: aside.path),
                    "Saved page text that was \(fault.rawValue) was not kept under its set-aside name")
        try require(try Data(contentsOf: aside) == found, "The file set aside is not the damaged file as it was found")
        try require(FileManager.default.fileExists(atPath: database.path + ".readers") &&
                    FileManager.default.fileExists(atPath: database.path + ".initializing"),
                    "Setting the damaged page text aside moved a lock file")
        try require(try await pages(of: curlews) == curlewPages,
                    "The new PDF's pages were not saved after the damaged page text was set aside: \(states)")
        let hits = await indexer.search("mudflats")
        try require(hits.map(\.id) == [curlews.id] && hits.first?.pageNumber == 2,
                    "The new PDF was not found on its page after the damaged page text was set aside: \(hits)")

        // Nothing in the folder and nothing the user wrote has changed.
        try require(try folder() == folderBefore, "Setting the damaged page text aside changed a file in the user's folder")
        try require(marshes.title == title && marshes.context == notes && marshes.tags == tags && !tags.isEmpty,
                    "Setting the damaged page text aside changed the user's title, notes or tags: \(marshes.title), \(marshes.context), \(marshes.tags)")

        // A PDF read earlier has no saved text now. Asking for it, as Find does, queues the PDF, and
        // it is read again from the file in the folder.
        try require(try await pages(of: marshes) == nil && marshes.processingState == .queued,
                    "A PDF whose saved text went with the damaged store was not queued to be read again: \(states)")
        indexer.start()
        await indexer.waitUntilIdle()
        try require(marshes.processingState == .ready && indexer.pendingCount == 0 && indexer.readingError == nil,
                    "A PDF read earlier was not read again after the damaged page text was set aside: \(states)")
        try require(try await pages(of: marshes) == marshPages, "A PDF read again has other pages than its file: \(states)")
        try require(marshes.title == title && marshes.context == notes && marshes.tags == tags,
                    "Reading a PDF again changed the user's title, notes or tags")
        try require(try folder() == folderBefore, "Reading a PDF again changed a file in the user's folder")
        await indexer.stop()
    }

    /// Analysis can be the last change of a run. Neither the query nor the
    /// text index needs to change for the same search to gain or lose a hit.
    private static func openSearchFollowsKeywords(root: URL) async throws {
        let suite = "Sheaf.KeywordSearch." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (store, indexer) = try open(root, suite: suite)
        indexer.pause()
        let file = try PDFFileObservation(relativePath: "Ocean.pdf", sha256: String(repeating: "a", count: 64), byteCount: 32)
        store.reconcile(observed: [file], scanIsComplete: true)
        guard let paper = store.documents.first else { throw Failure(description: "No keyword fixture") }
        let search = LibrarySearch(settle: .zero)
        let query = "#tides", original = store.revision
        await search.run(query) { await indexer.search($0) }
        try require(search.hits?.isEmpty == true, "Keyword matched before analysis")
        var notifications: [UUID] = []
        store.onSuggestedKeywordsChange = { notifications.append($0) }

        func observe() -> OSAllocatedUnfairLock<Bool> {
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = indexer.searchRevision } onChange: { changed.withLock { $0 = true } }
            return changed
        }
        let added = observe(), before = indexer.searchRevision
        let evidence = KeywordEvidence(term: "tides", label: "Tides", score: 9, pageNumber: 3,
                                       snippet: "Rising tides", source: "text")
        try require(store.saveProcessing(changingKeywordsOf: paper) {
            paper.insights = DocumentInsights(originalSHA256: paper.sha256, keywords: [evidence], sampledPages: 3, totalPages: 3)
        }, "Saving the suggestion failed")
        try require(added.withLock { $0 } && indexer.searchRevision == before + 1, "A new keyword did not refresh search")
        search.libraryChanged()
        await search.run(query) { await indexer.search($0) }
        try require(search.hits?.map(\.id) == [paper.id] && search.hits?.first?.pageNumber == 3,
                    "The unchanged query did not gain its suggested keyword and page")

        let cleared = observe(), current = indexer.searchRevision
        try require(store.saveProcessing(changingKeywordsOf: paper) {} &&
                    store.saveProcessing { paper.processingMessage = "Reading" }, "Could not save progress")
        try require(!cleared.withLock { $0 } && indexer.searchRevision == current, "Unchanged evidence refreshed search")
        indexer.retry(paper)
        try require(cleared.withLock { $0 } && indexer.searchRevision == current + 1, "Removed keywords stayed in search")
        search.libraryChanged()
        await search.run(query) { await indexer.search($0) }
        try require(search.hits?.isEmpty == true && notifications == [paper.id, paper.id] && store.revision == original,
                    "Clearing the suggestion left a hit, lost a Spotlight update or reloaded the library")
        await indexer.stop()
        print("PASS: an open keyword search follows saved suggestions and their pages without reacting to unrelated progress")
    }

    private static func searchResultsFollowLivePDFs(root: URL) async throws {
        let suite = "Sheaf.LivePDFSearch." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let (store, indexer) = try open(root, suite: suite)
        indexer.pause()
        func file(_ name: String, _ key: String) throws -> PDFFileObservation {
            try PDFFileObservation(relativePath: name + ".pdf", sha256: String(repeating: key, count: 64), byteCount: 32)
        }
        let a = try file("A", "a"), b = try file("B", "b"), c = try file("C", "c"), d = try file("D", "d")
        store.reconcile(observed: [a, b, c, d], scanIsComplete: true)
        let ids = Dictionary(uniqueKeysWithValues: store.documents.map { ($0.filename, $0.id) })
        guard let hidden = ids["A.pdf"], let changed = ids["B.pdf"], let kept = ids["C.pdf"],
              let missing = ids["D.pdf"], let paper = store.document(hidden) else {
            throw Failure(description: "Missing search fixture")
        }
        for pdf in store.documents {
            let keyword = KeywordEvidence(term: "tides", label: "Tides", score: 9, pageNumber: 3,
                                          snippet: "Rising tides", source: "text")
            try require(store.saveProcessing(changingKeywordsOf: pdf) {
                pdf.insights = DocumentInsights(originalSHA256: pdf.sha256, keywords: [keyword], sampledPages: 3, totalPages: 3)
            }, "Could not save search evidence")
        }
        let query = "#tides", search = LibrarySearch(settle: .zero)
        let original = await indexer.search(query)
        await search.run(query) { _ in original }
        try require(search.results(for: query, in: store)?.hits.count == 4, "The initial search missed a document")
        try require(store.hide(paper), "Could not hide the search fixture")
        store.reconcile(observed: [a, try file("B", "e"), c], scanIsComplete: true)
        try require(store.document(changed)?.sha256 == String(repeating: "e", count: 64) &&
                    store.document(missing)?.isMissing == true, "The search fixtures lost their identities")
        let expected = original.filter { $0.id == kept || $0.id == missing }
        func check(_ result: LibrarySearch.Results?) throws {
            try require(result?.hits.map(\.id) == expected.map(\.id) && result?[hidden] == nil && result?[changed] == nil,
                        "A stale hit was counted or selectable, or the remaining results changed order")
            try require(result?[missing]?.pageNumber == 3 && result?[kept]?.excerpt == "Rising tides" &&
                        result?[kept]?.reason == original.first { $0.id == kept }?.reason,
                        "A current or missing PDF lost its evidence")
        }
        try check(search.results(for: query, in: store))
        try require(search.results(for: "#other", in: store) == nil, "A previous query remained selectable")
        // Simulate a late response captured before the change, then the
        // follow-up search that runs for the same query.
        var late: LibrarySearch.Results?
        var calls = 0
        await search.run(query) { _ in
            calls += 1
            if calls == 1 { search.libraryChanged(); return original }
            late = search.results(for: query, in: store)
            return await indexer.search(query)
        }
        try check(late)
        try check(search.results(for: query, in: store))
        await indexer.stop()
        try require(await store.removeMissing(only: [missing]) == [missing], "Could not forget the missing fixture")
        try require(search.results(for: query, in: store)?.hits.map(\.id) == [kept], "A forgotten result stayed selectable")
        print("PASS: stale search rows drop hidden, replaced and forgotten PDFs while retaining valid page evidence")
    }

    /// A search function the check holds: every call waits until the check lets it return.
    @MainActor private final class HeldSearch {
        /// The query of every call so far, in order.
        private(set) var calls: [String] = []
        private var held: [CheckedContinuation<[SearchHit], Never>] = []
        /// Calls that have not been let go yet.
        var waiting: Int { held.count }

        func find(_ query: String) async -> [SearchHit] {
            calls.append(query)
            return await withCheckedContinuation { held.append($0) }
        }

        /// Lets the call that has waited longest return these hits.
        func release(_ hits: [SearchHit]) { held.removeFirst().resume(returning: hits) }
    }

    /// Stands in for the library view, which no check compiles. Like the view's `.task(id:)`,
    /// it keeps one search task whose identity is the query and the search's refresh request,
    /// and cancels the earlier task when that identity changes. Like the view's `onChange`,
    /// it reports every change to the library.
    @MainActor private final class SearchingView {
        let search: LibrarySearch
        let held = HeldSearch()
        /// Search tasks started so far, and how many of them have ended.
        private(set) var started = 0, ended = 0
        private var task: Task<Void, Never>?
        private var identity: (query: String, refresh: Int)?
        var query = "" { didSet { update() } }

        /// `settle` is how long each search waits before it searches: no time at all, or far
        /// longer than a check runs, so that no check depends on how long a wait took.
        init(settle: Duration = .zero) {
            search = LibrarySearch(settle: settle)
        }

        func libraryChanged() {
            search.libraryChanged()
            update()
        }

        /// The view goes away, and its search task is cancelled as the view's `.task(id:)` is.
        func disappear() { task?.cancel() }

        private func update() {
            let next = (query: query, refresh: search.refresh)
            if let identity, identity == next { return }
            identity = next
            task?.cancel()
            started += 1
            task = Task { [query] in
                await self.search.run(query) { await self.held.find($0) }
                self.ended += 1
            }
        }
    }

    /// Reading a folder changes the library once for every PDF. When each change restarted the
    /// search, a query typed while PDFs were being read could show nothing until reading ended.
    /// A search that is waiting or running must be left alone, its hits must be shown, and one
    /// more search must follow for what changed meanwhile. No time is measured: the check holds
    /// every search until it lets it return, and the wait before a search is either no time at
    /// all or an hour that the check ends itself.
    private static func searchResultsArriveWhileTheLibraryKeepsChanging() async throws {
        func hits(_ title: String, count: Int) -> [SearchHit] {
            SearchEngine.search(title, in: (0..<count).map { _ in
                SearchDocument(id: UUID(), title: title, context: "", tags: [], kind: .pdf, pages: [], capturedAt: .now)
            })
        }
        let view = SearchingView()
        let search = view.search, held = view.held
        var shown: [UUID]? { search.hits?.map(\.id) }
        var state: String {
            "searches \(held.calls), \(held.waiting) held, \(view.started) search tasks started and \(view.ended) ended, " +
            "showing \(shown.map { "\($0.count) hits" } ?? "no hits") for “\(search.queryForHits)”"
        }
        /// Waits for the search to get somewhere. The limit only stops a broken search from hanging the checks.
        func wait(until what: String, _ reached: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !reached(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try require(reached(), "The library search never got as far as \(what): \(state)")
        }
        let first = hits("heron", count: 1), afterReading = hits("heron", count: 2), late = hits("heron", count: 3)
        let egrets = hits("egret", count: 1)
        try require(first.count == 1 && afterReading.count == 2 && late.count == 3 && egrets.count == 1,
                    "The search fixtures did not match their own titles")

        // A new query shows nothing until its search returns.
        view.query = "heron"
        try await wait(until: "the first search") { held.waiting == 1 }
        try require(held.calls == ["heron"] && search.hits == nil && search.queryForHits == "heron",
                    "A new query did not start one search and show nothing meanwhile: \(state)")

        // Five PDFs are read while that search runs. None of the changes restarts it.
        for _ in 1...5 { view.libraryChanged() }
        try require(view.started == 1 && held.calls == ["heron"],
                    "Library changes during a search restarted it. After five changes: \(state)")

        // The search returns. Its hits are shown, and one more search follows for what changed.
        held.release(first)
        try await wait(until: "the search that follows the changes") { held.waiting == 1 }
        try require(shown == first.map(\.id) && search.queryForHits == "heron",
                    "The hits of a search that ran while the library changed were not shown: \(state)")
        held.release(afterReading)
        try await wait(until: "the end of the first query's search task, or a further search") { view.ended == 1 || held.waiting > 0 }
        try require(view.ended == 1 && view.started == 1 && held.calls == ["heron", "heron"],
                    "Five library changes during one search were not followed by exactly one more search: \(state)")
        try require(shown == afterReading.map(\.id), "The search that followed the changes did not show its hits, in its order: \(state)")

        // A change with no search waiting or running asks for one, and the hits shown stay meanwhile.
        view.libraryChanged()
        try require(view.started == 2, "A library change after the search had finished did not ask for another search: \(state)")
        try await wait(until: "the search after a later change") { held.waiting == 1 }
        try require(held.calls == ["heron", "heron", "heron"] && shown == afterReading.map(\.id),
                    "The hits for a query were taken away while the same query was searched again: \(state)")

        // A second query starts while that search runs. Whatever the earlier search returns is never shown.
        view.query = "egret"
        try await wait(until: "the second query's search") { held.waiting == 2 }
        try require(search.hits == nil && search.queryForHits == "egret", "A new query went on showing the earlier query's hits: \(state)")
        held.release(late)
        try await wait(until: "the end of the earlier query's search task, or a further search") { view.ended == 2 || held.waiting > 1 }
        try require(view.ended == 2 && held.waiting == 1 && search.hits == nil && search.queryForHits == "egret",
                    "A search for an earlier query showed its hits under the new query, or searched again: \(state)")
        held.release(egrets)
        try await wait(until: "the end of the second query's search task, or a further search") { view.ended == 3 || held.waiting > 0 }
        try require(view.ended == 3 && view.started == 3 && shown == egrets.map(\.id) &&
                    held.calls == ["heron", "heron", "heron", "egret"],
                    "The second query did not end with its own hits after one search: \(state)")
        try await libraryChangesLeaveAWaitingSearchAlone()
        print("PASS: search results arrive while the library keeps changing (a search that is waiting or running is not restarted, its hits are shown, exactly one more search follows, and an earlier query's hits are never shown under a new one)")
    }

    /// The waiting half of the case above. Before it searches, a search waits for typing to
    /// settle, and while a folder is read most changes arrive during that wait: a PDF is read
    /// about every 200 ms and the wait is 250 ms. A change that started the wait again would
    /// keep the search from ever beginning. Here the wait is an hour, so the search is still
    /// waiting when the changes come however busy the Mac is, and the check ends the search
    /// itself instead of waiting it out.
    private static func libraryChangesLeaveAWaitingSearchAlone() async throws {
        let view = SearchingView(settle: .seconds(3600))
        let search = view.search, held = view.held
        var state: String {
            "searches \(held.calls), \(view.started) search tasks started and \(view.ended) ended, " +
            "\(search.refresh) more searches asked for, query “\(search.queryForHits)”"
        }
        /// The limit only stops a broken search from hanging the checks.
        func wait(until what: String, _ reached: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !reached(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try require(reached(), "The waiting library search never got as far as \(what): \(state)")
        }

        // The search takes up its query, then waits. Nothing is searched yet.
        view.query = "heron"
        try await wait(until: "taking up its query") { search.queryForHits == "heron" }
        try require(view.started == 1 && held.calls.isEmpty && search.hits == nil,
                    "A search did not wait for typing to settle before it searched: \(state)")

        // Five PDFs are read during the wait. None of the changes starts the wait again.
        for _ in 1...5 { view.libraryChanged() }
        try require(view.started == 1 && search.refresh == 0 && held.calls.isEmpty,
                    "Library changes while a search waited for typing to settle restarted it. After five changes: \(state)")

        // The library view goes away. The search ends without ever having searched.
        view.disappear()
        try await wait(until: "the end of its search task") { view.ended == 1 }
        try require(view.started == 1 && held.calls.isEmpty && search.hits == nil,
                    "A search that was cancelled while it waited searched all the same: \(state)")
    }

    /// Holds the batch that starts at one page until the check moves or lifts the hold, or the
    /// read is cancelled, so the check can search while a PDF is partly read. Notes the page
    /// index every batch started at. A batch that starts at the page the check names in
    /// `fail(at:)` cannot be read once it is not held.
    private actor GatedFixtureExtractor: TextExtracting {
        private var gate: Int?
        private var failure: Int?
        private(set) var holding = false
        private(set) var starts: [Int] = []

        func hold(at page: Int?) { gate = page; holding = false }
        func fail(at page: Int?) { failure = page }

        func extract(url: URL, kind: DocumentKind, startingAt: Int, indexedTextBytes: Int) async throws -> ExtractionResult {
            starts.append(startingAt)
            while startingAt == gate {
                holding = true
                try await Task.sleep(for: .milliseconds(20))
            }
            if startingAt == failure { throw FixtureExtractor.Unreadable() }
            return try await FixtureExtractor().extract(url: url, kind: kind, startingAt: startingAt,
                                                         indexedTextBytes: indexedTextBytes)
        }
    }

    /// A long PDF is read a few pages at a time. The search cache takes its text when reading
    /// starts again and when the whole PDF is read, not after each batch. So after a pause the
    /// next batch gives the record saved text the cache does not hold yet. The pages cached
    /// before must stay searchable meanwhile, and must never be pages of other contents of the file.
    private static func pagesAlreadyReadStaySearchable(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.PartlyReadSearchChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let voyage = files.appendingPathComponent("Voyage.pdf")
        try write(["A logbook about a kittiwake colony.", "Stores and ballast.", "A fulmar followed the boat.",
                   "Weather notes.", "A guillemot ledge at dusk.", "Closing notes."].joined(separator: "\u{0C}"), to: voyage)
        let store = try PDFLibraryStore(storageDirectory: library)
        let extractor = GatedFixtureExtractor()
        let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
            workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
            extractor: extractor, batchPause: .milliseconds(1))
        indexer.pause()
        try require(await store.connectFolder(files) && store.documents.count == 1, "The partly-read fixture was not scanned")
        await indexer.waitUntilIdle()
        guard let record = store.documents.first else { throw Failure(description: "Voyage.pdf got no record") }
        try require(record.processingState == .queued && record.textRevision == nil, "Voyage.pdf was read while paused")
        /// Resumes reading and waits until the batch that starts after `page` pages is being read and held.
        func readUntilHolding(after page: Int) async throws {
            await extractor.hold(at: page)
            indexer.resume()
            let deadline = ContinuousClock.now + .seconds(10)
            while !(await extractor.holding), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let holding = await extractor.holding
            try require(holding && record.processingState == .indexing,
                        "Reading did not reach the batch after page \(page): \(record.processingState) \(record.processingMessage ?? "nil")")
        }
        func pauseReading() async {
            indexer.pause()
            await indexer.waitUntilIdle()
        }
        func onPageOne(_ hits: [SearchHit]) -> Bool { hits.map(\.id) == [record.id] && hits.first?.pageNumber == 1 }

        // Two pages are read and saved; the user pauses during the next batch.
        try await readUntilHolding(after: 2)
        await pauseReading()
        let firstBatch = record.textRevision
        try require(firstBatch != nil && record.processingState == .queued, "The first batch was not saved before the pause")

        // Reading starts again. The cache takes the two saved pages, the next batch is saved as
        // new text, and the batch after that one is still being read.
        try await readUntilHolding(after: 4)
        let secondBatch = record.textRevision
        try require(secondBatch != nil && secondBatch != firstBatch, "The batch read after the pause was not saved as new text")
        var hits = await indexer.search("kittiwake")
        try require(onPageOne(hits),
                    "A page read before the pause dropped out of search while the rest of the PDF was being read: \(hits)")
        // The PDF counts as not read yet, and only as that.
        try require(indexer.pendingCount == 1 && indexer.searchCacheMissingCount == 0,
                    "A PDF still being read was not counted as unread only: \(indexer.pendingCount) unread, \(indexer.searchCacheMissingCount) missing from the search cache")

        // Paused again part-way: the PDF is still unread, and its first pages are still found.
        await pauseReading()
        hits = await indexer.search("kittiwake")
        try require(record.processingState == .queued && record.textRevision == secondBatch && onPageOne(hits),
                    "A page read before the pause dropped out of search when reading was paused again: \(hits)")

        // The file is rewritten. Pages of its earlier contents are never shown again: not while
        // the new contents wait to be read, and not while they are being read.
        try write(["A logbook about a cormorant roost.", "Stores.", "A skua overhead.", "Weather.",
                   "A petrel burrow at dawn.", "Closing."].joined(separator: "\u{0C}"), to: voyage)
        await store.scanFolder()
        try require(record.textRevision == nil && record.processingState == .queued,
                    "The scan did not queue the rewritten PDF from its first page: \(record.processingState)")
        let whileWaiting = await indexer.search("kittiwake")
        try require(whileWaiting.isEmpty, "Search showed a page of the file's earlier contents before the new ones were read: \(whileWaiting)")
        try await readUntilHolding(after: 2)
        let rewrittenBatch = record.textRevision
        try require(rewrittenBatch != nil, "The first batch of the rewritten PDF was not saved")
        let whileReading = await indexer.search("kittiwake")
        try require(whileReading.isEmpty, "Search showed a page of the file's earlier contents while the new ones were being read: \(whileReading)")

        // The new contents get the same treatment after a pause, and still show nothing of the old.
        await pauseReading()
        try await readUntilHolding(after: 4)
        try require(record.textRevision != rewrittenBatch, "The rewritten PDF's batch after the pause was not saved as new text")
        hits = await indexer.search("cormorant")
        try require(onPageOne(hits), "A page of the rewritten PDF read before the pause dropped out of search: \(hits)")
        let afterResume = await indexer.search("kittiwake")
        try require(afterResume.isEmpty, "Search showed a page of the file's earlier contents after reading resumed: \(afterResume)")

        // The hold is lifted. The whole PDF is read, and every page is found.
        await extractor.hold(at: nil)
        await indexer.waitUntilIdle()
        try require(record.processingState == .ready && indexer.pendingCount == 0 && indexer.searchCacheMissingCount == 0,
                    "The rewritten PDF was not read to the end: \(record.processingState), \(indexer.searchCacheMissingCount) missing from the search cache")
        hits = await indexer.search("cormorant")
        let last = await indexer.search("petrel"), old = await indexer.search("kittiwake")
        try require(onPageOne(hits) && last.map(\.id) == [record.id] && last.first?.pageNumber == 5 && old.isEmpty,
                    "The finished PDF was not searchable on every page, or kept its earlier contents: \(hits) \(last) \(old)")
        await indexer.stop()
        print("PASS: pages already read stay searchable while a PDF is still being read, after a pause and a resume, and a rewritten PDF never shows pages of its earlier contents")
    }

    private static func cacheFileBoundaries(root: URL) async throws {
        let manager = FileManager.default
        let cache = PDFLibraryIndexer.searchCacheURL(in: root)
        let legacy = root.appendingPathComponent("Search.sqlite")
        let preserved = legacy.appendingPathComponent("Keep.txt")
        try write("Keep this directory.", to: preserved)
        let index = PersistentSearchIndex(url: cache, legacyURL: legacy)
        _ = try await index.revisions()
        try require(try String(contentsOf: preserved, encoding: .utf8) == "Keep this directory.",
                    "Cache migration removed a directory at the old database name")

        let other = root.appendingPathComponent("Other")
        let original = other.appendingPathComponent("Search.sqlite")
        try write("Unrelated file", to: original)
        let directory = cache.deletingLastPathComponent()
        try manager.moveItem(at: directory, to: root.appendingPathComponent("OriginalCache"))
        try manager.createSymbolicLink(at: directory, withDestinationURL: other)
        do {
            try await index.rebuild()
            throw Failure(description: "Rebuilding followed a redirected search directory")
        } catch SearchIndexError.unavailable {}
        try manager.removeItem(at: directory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let link = directory.appendingPathComponent("Search.sqlite" + suffix)
            try manager.createSymbolicLink(at: link, withDestinationURL: original)
            do {
                _ = try await index.revisions()
                throw Failure(description: "Search opened a linked database or sidecar")
            } catch SearchIndexError.unavailable {}
            try manager.removeItem(at: link)
        }
        try manager.linkItem(at: original, to: cache)
        do {
            try await index.rebuild()
            throw Failure(description: "Search rebuilt a linked cache")
        } catch SearchIndexError.unavailable {}
        try manager.removeItem(at: cache)
        let nested = cache.appendingPathComponent("Keep.txt")
        try write("Keep this too.", to: nested)
        do {
            try await index.rebuild()
            throw Failure(description: "Search replaced a directory at its database name")
        } catch SearchIndexError.unavailable {}
        let pageText = PageTextStore(url: root.appendingPathComponent("PageText.sqlite"))
        let linked = root.appendingPathComponent("PageText.leased-v2.sqlite")
        try manager.createSymbolicLink(at: linked, withDestinationURL: original)
        do {
            _ = try await pageText.begin(from: nil)
            throw Failure(description: "Page storage opened a linked database")
        } catch PageTextError.unavailable {}
        try require(try String(contentsOf: original, encoding: .utf8) == "Unrelated file" &&
                    String(contentsOf: nested, encoding: .utf8) == "Keep this too.",
                    "Search or page storage changed an unrelated file")
        print("PASS: local text storage rejects links and leaves unexpected directories intact")
    }

    private static func incrementalIndexing(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.IncrementalIndexing." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let count = 32
        for i in 1...count {
            try write("Sample \(i)\u{0C}Rockpools near the headland.", to: files.appendingPathComponent("Paper \(i).pdf"))
        }
        let (store, indexer) = try open(library, suite: suite)
        indexer.pause()
        try require(await store.connectFolder(files) && store.documents.count == count, "Missing indexing fixtures")
        await indexer.waitUntilIdle()
        indexer.resume()
        await indexer.waitUntilIdle()
        let hits = await indexer.search("rockpools")
        try require(hits.count == count && hits.allSatisfy { $0.pageNumber == 2 } &&
                    store.documents.allSatisfy(\.hasCurrentInsights), "Incremental indexing lost pages or keywords")
        try require(indexer.searchRevisionChecks <= count * 2 && indexer.queueRecordChecks <= count * 6,
                    "Indexing repeatedly scanned the catalog: \(indexer.searchRevisionChecks) revisions, \(indexer.queueRecordChecks) queue checks")
        let builds = indexer.searchCatalogBuilds
        indexer.releaseMemory()
        let restored = await indexer.search("rockpools")
        try require(indexer.searchCatalogBuilds == builds + 1 && hits.map(\.id) == restored.map(\.id) &&
                    restored.allSatisfy { $0.pageNumber == 2 }, "Releasing search memory changed page matches")
        print("PASS: \(count) PDFs indexed with \(indexer.searchRevisionChecks) revision and \(indexer.queueRecordChecks) queue checks")
        await indexer.stop()
    }

    /// The search cache cannot be opened for a moment at launch, as when the disk is full. With
    /// reading paused nothing rebuilds it, so it must be read again once it can be: a search
    /// that finds every page must not go on saying that search is still being prepared.
    private static func searchCacheIsReadAgainAfterAFailedRead(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.UnreadableSearchCacheChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let names = ["Estuaries", "Saltmarsh", "Mudflats"]
        for name in names {
            try write("A survey of \(name.lowercased()).\u{0C}Notes on cordgrass spread.", to: files.appendingPathComponent(name + ".pdf"))
        }
        var (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files) && store.documents.count == names.count, "Unreadable-cache fixtures were not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        let read = store.documents.filter { $0.processingState == .ready && $0.textRevision != nil }.count
        try require(read == names.count, "The unreadable-cache fixtures were not read: \(read)")
        let before = await indexer.search("cordgrass")
        try require(before.count == read && before.allSatisfy { $0.pageNumber == 2 } && indexer.searchCacheMissingCount == 0,
                    "A library that was read was not searchable before its cache became unreadable: \(before)")

        // The user pauses reading. At the next launch the cache cannot be opened. It is made
        // unreadable before that launch, whose folder scan already starts the indexer.
        indexer.pause()
        await indexer.stop()
        let cache = PDFLibraryIndexer.searchCacheURL(in: library).path
        guard let permissions = try FileManager.default.attributesOfItem(atPath: cache)[.posixPermissions] else {
            throw Failure(description: "The search cache's permissions could not be read")
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: cache) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: cache)
        try require(!FileManager.default.isReadableFile(atPath: cache), "The search cache could not be made unreadable for the check")
        (store, indexer) = try open(library, suite: suite)
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        try require(indexer.isPaused && !indexer.isRunning, "The pause was not kept across the launch")
        let unreadable = await indexer.search("cordgrass")
        try require(unreadable.isEmpty && indexer.searchIndexError != nil,
                    "A search cache that could not be opened returned page hits, or reported no error: \(unreadable)")
        try require(indexer.searchCacheMissingCount == read,
                    "A paused library whose search cache could not be read did not count its PDFs as missing from it: \(indexer.searchCacheMissingCount) of \(read)")
        // Reading the cache again while it still cannot be opened keeps the count, and titles still match.
        try require(await indexer.search("estuaries").map(\.pageNumber) == [nil] && indexer.searchCacheMissingCount == read,
                    "A title stopped matching, or the count changed, while the search cache still could not be read: \(indexer.searchCacheMissingCount)")

        // The cause clears. Reading stays paused, so nothing rebuilds or refills the cache.
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: cache)
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = indexer.searchCacheMissingCount } onChange: { changed.withLock { $0 = true } }
        let revision = indexer.searchRevision
        let found = await indexer.search("cordgrass")
        try require(indexer.isPaused && !indexer.isRunning && indexer.searchRevision == revision,
                    "A paused library refilled its search cache after a failed read")
        try require(found.count == read && found.allSatisfy { $0.pageNumber == 2 },
                    "Page text was not found once the search cache could be opened again: \(found)")
        try require(indexer.searchCacheMissingCount == 0 && changed.withLock { $0 },
                    "A paused library went on counting \(indexer.searchCacheMissingCount) of \(read) PDFs as missing from the search cache while search found their pages")

        // Resuming finds nothing left to refill and keeps the pages searchable.
        indexer.resume()
        await indexer.waitUntilIdle()
        let after = await indexer.search("cordgrass")
        try require(indexer.searchCacheMissingCount == 0 && after.count == read && after.allSatisfy { $0.pageNumber == 2 },
                    "Resuming after a failed read of the search cache lost page hits: \(after), \(indexer.searchCacheMissingCount) missing")
        await indexer.stop()

        // The same failure with indexing enabled must not unlink a healthy
        // database, even though its parent directory is still writable.
        let original = try FileManager.default.attributesOfItem(atPath: cache)[.systemFileNumber] as? NSNumber
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: cache)
        (store, indexer) = try open(library, suite: suite)
        indexer.start()
        await indexer.waitUntilIdle()
        let current = try FileManager.default.attributesOfItem(atPath: cache)[.systemFileNumber] as? NSNumber
        try require(original != nil && current == original && !FileManager.default.isReadableFile(atPath: cache)
                    && indexer.searchIndexError != nil, "Indexing replaced a temporarily unreadable search cache")
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: cache)
        indexer.start()
        await indexer.waitUntilIdle()
        let restored = await indexer.search("cordgrass")
        try require(indexer.searchIndexError == nil && indexer.searchCacheMissingCount == 0 && restored.count == read &&
                    restored.allSatisfy { $0.pageNumber == 2 }, "Temporary cache failure did not recover in place")
        await indexer.stop()
        print("PASS: a search cache that could not be read once is read again, so a paused library stops counting PDFs as missing from it once search finds their pages")
    }

    /// A search that cannot open the search cache says so, and Settings shows it under Reading and
    /// search. Only an update of the cache that had text to add took the message away, so it stayed
    /// until the next launch or the next PDF read, however many pages search found meanwhile. A
    /// search for a word that finds a page has opened and searched the cache, so it ends the message
    /// a search set. A search that shows nothing about the cache ends nothing: one that finds no
    /// page, and one of filters alone, which never opens the cache even when a suggested keyword
    /// gives its hit a page. A message set by a failed update stays until an update succeeds,
    /// whether the searches made meanwhile find pages or fail.
    private static func searchErrorGoesAwayOncePagesAreFoundAgain(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.SearchErrorChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let names = ["Estuaries", "Saltmarsh", "Mudflats"]
        for name in names {
            try write("A survey of \(name.lowercased()).\u{0C}Notes on cordgrass spread.", to: files.appendingPathComponent(name + ".pdf"))
        }
        func onPageTwo(_ hits: [SearchHit], of count: Int) -> Bool {
            hits.count == count && hits.allSatisfy { $0.pageNumber == 2 }
        }
        var (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files) && store.documents.count == names.count, "The search-error fixtures were not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        let read = store.documents.filter { $0.processingState == .ready && $0.textRevision != nil }.count
        try require(read == names.count, "The search-error fixtures were not read: \(read)")
        let before = await indexer.search("cordgrass")
        try require(onPageTwo(before, of: read) && indexer.searchCacheMissingCount == 0 && indexer.searchIndexError == nil,
                    "A library that was read was not searchable before its cache became unreadable: \(before)")
        // A keyword Sheaf suggested for one PDF, with the page it was found on. A search for the
        // keyword alone is a filter: it never opens the cache, and its hit still names that page.
        guard let keyword = store.documents.first(where: { $0.relativePath == "Estuaries.pdf" })?.automaticTags
            .first(where: { $0.pageNumber != nil && !$0.term.contains(" ") }) else {
            throw Failure(description: "No keyword with a page was suggested for the search-error check")
        }

        let cache = PDFLibraryIndexer.searchCacheURL(in: library).path
        guard let permissions = try FileManager.default.attributesOfItem(atPath: cache)[.posixPermissions] else {
            throw Failure(description: "The search cache's permissions could not be read")
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: cache) }
        func makeUnreadable() throws {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: cache)
            try require(!FileManager.default.isReadableFile(atPath: cache), "The search cache could not be made unreadable for the check")
        }
        func makeReadable() throws {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: cache)
        }
        /// Makes the cache refuse new page text while it still answers searches, as a full disk
        /// does, or accept it again. Done with a trigger, through a connection of the check's own.
        func refuseNewText(_ refuse: Bool) throws {
            var connection: OpaquePointer?
            defer { sqlite3_close(connection) }
            let sql = refuse
                ? "CREATE TRIGGER refuse_new_text BEFORE INSERT ON page_keys BEGIN SELECT RAISE(ABORT, 'refused for the check'); END"
                : "DROP TRIGGER refuse_new_text"
            try require(sqlite3_open_v2(cache, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_busy_timeout(connection, 3_000) == SQLITE_OK && sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK,
                        "The search cache could not be made to refuse new text, or to accept it again, for the check")
        }
        /// Takes away the table every search for a word reads, so that the next one fails as it
        /// does when SQLite refuses it, or puts the table back. No update of the cache is asked
        /// for by such a failure. Done through a connection of the check's own.
        func losePageTable(_ lose: Bool) throws {
            var connection: OpaquePointer?
            defer { sqlite3_close(connection) }
            let sql = lose ? "ALTER TABLE page_keys RENAME TO page_keys_away" : "ALTER TABLE page_keys_away RENAME TO page_keys"
            try require(sqlite3_open_v2(cache, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_busy_timeout(connection, 3_000) == SQLITE_OK && sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK,
                        "The search cache's page table could not be taken away, or put back, for the check")
        }
        func state() -> String {
            "\(indexer.searchCacheMissingCount) missing from the search cache; search error: \(indexer.searchIndexError ?? "nil")"
        }

        let sidebar = LibrarySearch(settle: .zero)
        func search(_ text: String) async -> LibrarySearch.Results? {
            await sidebar.runWithCoverage(text) { await indexer.searchWithCoverage($0) }
            return sidebar.results(for: text, in: store)
        }
        try losePageTable(true)
        let pageOnly = await search("cordgrass")
        let titleOnly = await search("estuaries")
        try require(indexer.searchCacheMissingCount == 0 && pageOnly?.pageSearchFailed == true &&
                    pageOnly?.hits.isEmpty == true && titleOnly?.pageSearchFailed == true &&
                    titleOnly?.hits.map(\.pageNumber) == [nil], "A warm query concealed a page lookup failure")
        let tagsOnly = await search("#" + keyword.term)
        try require(tagsOnly?.pageSearchFailed == false && tagsOnly?.hits.first?.pageNumber == keyword.pageNumber,
                    "An unrelated filter inherited the page warning or lost its evidence")
        _ = await search("cordgrass")
        try losePageTable(false)
        sidebar.libraryChanged()
        let retry = await search("cordgrass")
        try require(retry?.pageSearchFailed == false && onPageTwo(retry?.hits ?? [], of: read),
                    "Retry failed to restore verified page hits")

        // The user pauses reading. At the next launch the cache cannot be opened, as when the disk
        // is full, and nothing says so until a search for a word needs it.
        indexer.pause()
        await indexer.stop()
        try makeUnreadable()
        (store, indexer) = try open(library, suite: suite)
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        try require(indexer.isPaused && !indexer.isRunning && indexer.searchIndexError == nil,
                    "The pause was not kept across the launch, or an error was reported before any search: \(state())")
        let unreadable = await indexer.search("cordgrass")
        try require(unreadable.isEmpty && indexer.searchIndexError != nil,
                    "A search cache that could not be opened returned page hits, or reported no error: \(unreadable); \(state())")
        let title = await indexer.search("estuaries")
        try require(title.map(\.pageNumber) == [nil] && indexer.searchIndexError != nil,
                    "A title stopped matching, or the error went away, while the search cache still could not be opened: \(title); \(state())")
        let byKeyword = await indexer.search("#" + keyword.term)
        try require(byKeyword.map(\.pageNumber) == [keyword.pageNumber] && indexer.searchIndexError != nil,
                    "A search for a suggested keyword alone lost its page, or ended the error of a cache it never opened: \(byKeyword); \(state())")

        // The cause clears. Reading stays paused, so no update of the cache can end the error.
        // Searches that show nothing about the cache leave it: no words, a keyword alone, and a
        // word that is on no page.
        try makeReadable()
        let everything = await indexer.search("")
        try require(everything.count == read && everything.allSatisfy { $0.pageNumber == nil } && indexer.searchIndexError != nil,
                    "A search with no words, which never opens the search cache, ended its error: \(everything); \(state())")
        let filtered = await indexer.search("#" + keyword.term)
        try require(filtered.map(\.pageNumber) == [keyword.pageNumber] && indexer.searchIndexError != nil,
                    "A search for a suggested keyword alone, which never opens the search cache, ended its error: \(filtered); \(state())")
        let nowhere = await indexer.search("glasswort")
        try require(nowhere.isEmpty && indexer.searchIndexError != nil,
                    "A search that found no page ended the search cache's error: \(nowhere); \(state())")
        // The first search that finds pages ends it, with reading still paused.
        let found = await indexer.search("cordgrass")
        try require(onPageTwo(found, of: read),
                    "Page text was not found once the search cache could be opened again: \(found); \(state())")
        try require(indexer.searchIndexError == nil,
                    "Sheaf went on saying it couldn't update its search cache after a search found page 2 of every PDF: \(state())")
        try require(indexer.isPaused && !indexer.isRunning, "A paused library started work for a search")
        indexer.resume()
        await indexer.waitUntilIdle()
        let after = await indexer.search("cordgrass")
        try require(onPageTwo(after, of: read) && indexer.searchIndexError == nil && indexer.searchCacheMissingCount == 0,
                    "Resuming after the search error had gone lost page hits, or brought the error back: \(after); \(state())")

        // The launch after that is paused too and cannot open the cache either: a search says so.
        // Then the cache can be opened, but refuses new text. Resume reads a fourth PDF, and adding
        // its pages to the cache fails: that error is the update's. A search that finds the pages
        // of the first three does not end it; the update that succeeds does.
        indexer.pause()
        await indexer.stop()
        try refuseNewText(true)
        try write("A survey of creeks.\u{0C}Notes on cordgrass spread.", to: files.appendingPathComponent("Creeks.pdf"))
        try makeUnreadable()
        (store, indexer) = try open(library, suite: suite)
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        try require(indexer.isPaused && !indexer.isRunning && store.documents.count == read + 1 && indexer.pendingCount == 1,
                    "A paused library read the new PDF, or did not list it: \(state())")
        let again = await indexer.search("cordgrass")
        try require(again.isEmpty && indexer.searchIndexError != nil,
                    "A search cache that could not be opened returned page hits, or reported no error: \(again); \(state())")
        try makeReadable()
        indexer.resume()
        await indexer.waitUntilIdle()
        try require(store.documents.allSatisfy { $0.processingState == .ready && $0.textRevision != nil } && indexer.failedDocuments.isEmpty,
                    "The new PDF was not read beside a search cache that refuses new text")
        try require(indexer.searchCacheMissingCount == 1 && indexer.searchIndexError != nil,
                    "The check's search cache did not refuse the new PDF's text, or the failed update reported no error: \(state())")
        let earlier = await indexer.search("cordgrass")
        try require(onPageTwo(earlier, of: read),
                    "The pages already in a search cache that refuses new text were not found: \(earlier); \(state())")
        try require(indexer.searchIndexError != nil && indexer.searchCacheMissingCount == 1,
                    "A search that found pages ended the error of a failed update of the search cache: \(state())")
        // A search that fails while the update's error is showing does not make it a search's.
        // No update has succeeded and the cache still refuses the new PDF's text, so the search
        // that finds pages after it does not end the error either.
        try losePageTable(true)
        let failed = await indexer.search("cordgrass")
        try losePageTable(false)
        try require(failed.isEmpty && indexer.searchIndexError != nil && indexer.searchCacheMissingCount == 1 && !indexer.isRunning,
                    "A search of a cache without its page table returned page hits, reported no error, or started work: \(failed); \(state())")
        let since = await indexer.search("cordgrass")
        try require(onPageTwo(since, of: read),
                    "The pages in the search cache were not found once its page table was back: \(since); \(state())")
        try require(indexer.searchIndexError != nil && indexer.searchCacheMissingCount == 1,
                    "A search that failed and then one that found pages ended the error of a failed update of the search cache: \(state())")
        try refuseNewText(false)
        indexer.start()
        await indexer.waitUntilIdle()
        let all = await indexer.search("cordgrass")
        try require(onPageTwo(all, of: read + 1) && indexer.searchIndexError == nil && indexer.searchCacheMissingCount == 0,
                    "An update of the search cache that succeeded did not end its error, or lost page hits: \(all); \(state())")
        await indexer.stop()
        print("PASS: a search error goes away once search finds pages again (set by a search for a word while the cache cannot be opened, it stays through a title match, a search for a suggested keyword alone whose hit names a page, a search with no words and one that finds no page; the first search that finds page 2 of every PDF ends it with reading paused, and it stays away after Resume; an error from a failed update stays through such a search, and through a search that fails and then one that finds pages, until an update succeeds)")
    }

    /// Sheaf's search cache is damaged on disk past its first pages, as after a storage fault or a
    /// copy taken while it was being written. SQLite can still list the PDFs the cache holds, so
    /// nothing looks missing, but it cannot read their pages: search found no page at every launch,
    /// nothing beside the results said so, and the error never went away. A cache that SQLite calls
    /// damaged must count as holding nothing and be rebuilt from the saved page text by the next
    /// run, which the search that met the damage asks for. No PDF is read again for it, a paused
    /// library waits for Resume, and it is done once in a launch.
    private static func damagedSearchCacheIsRebuilt(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.DamagedSearchCacheChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let names = ["Dunes", "Shingle", "Lagoons"]
        for name in names {
            try write("A survey of \(name.lowercased()).\u{0C}Notes on eelgrass beds.", to: files.appendingPathComponent(name + ".pdf"))
        }
        let cache = PDFLibraryIndexer.searchCacheURL(in: library)
        /// The saved text of each PDF when it was first read, by file name.
        var read: [String: String] = [:]
        /// Brings the whole cache into its one file, as an ordinary quit does, then overwrites that
        /// file with 0xFF from byte 8,192 to its end. Returns the file as it is then.
        func damage() throws -> Data {
            var connection: OpaquePointer?, checkpoint: OpaquePointer?
            defer { sqlite3_finalize(checkpoint); sqlite3_close(connection) }
            try require(sqlite3_open_v2(cache.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                        sqlite3_prepare_v2(connection, "PRAGMA wal_checkpoint(TRUNCATE)", -1, &checkpoint, nil) == SQLITE_OK &&
                        sqlite3_step(checkpoint) == SQLITE_ROW && sqlite3_column_int(checkpoint, 0) == 0,
                        "The search cache could not be checkpointed")
            sqlite3_finalize(checkpoint); checkpoint = nil
            sqlite3_close(connection); connection = nil
            let handle = try FileHandle(forWritingTo: cache)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            try require(size > 8_192, "The search cache is too small to damage past its first pages: \(size) bytes")
            try handle.seek(toOffset: 8_192)
            try handle.write(contentsOf: Data(repeating: 0xFF, count: Int(size) - 8_192))
            try handle.synchronize()
            return try Data(contentsOf: cache)
        }
        func onPageTwo(_ hits: [SearchHit], of count: Int) -> Bool {
            hits.count == count && hits.allSatisfy { $0.pageNumber == 2 }
        }
        /// Whether every PDF is read and none was read again: the cache is filled from saved text.
        func keptItsText(_ store: PDFLibraryStore) -> Bool {
            store.documents.allSatisfy { $0.processingState == .ready && $0.textRevision != nil && read[$0.relativePath] == $0.textRevision }
        }
        func states(_ store: PDFLibraryStore, _ indexer: PDFLibraryIndexer) -> String {
            store.documents.map { "\($0.relativePath)=\($0.processingState)" }.sorted().joined(separator: ", ") +
                "; \(indexer.searchCacheMissingCount) missing from the search cache; search error: \(indexer.searchIndexError ?? "nil")"
        }

        // Sheaf reads three PDFs and finds a word on page 2 of each. The user pauses reading and
        // Sheaf is closed. The store and the indexer are released with this block, so nothing of
        // that launch holds the cache.
        do {
            let (store, indexer) = try open(library, suite: suite)
            try require(await store.connectFolder(files) && store.documents.count == names.count, "The damaged-cache fixtures were not scanned")
            indexer.start()
            await indexer.waitUntilIdle()
            try require(store.documents.allSatisfy { $0.processingState == .ready && $0.textRevision != nil },
                        "The damaged-cache fixtures were not read: \(states(store, indexer))")
            read = Dictionary(uniqueKeysWithValues: store.documents.map { ($0.relativePath, $0.textRevision ?? "") })
            let before = await indexer.search("eelgrass")
            try require(onPageTwo(before, of: names.count) && indexer.searchCacheMissingCount == 0 && indexer.searchIndexError == nil,
                        "A library that was read was not searchable before its cache was damaged: \(before); \(states(store, indexer))")
            indexer.pause()
            await indexer.stop()
        }

        // The next launch, with reading paused, finds the cache damaged past its first pages.
        var found = try damage()
        do {
            let (store, indexer) = try open(library, suite: suite)
            await store.scanFolder()
            indexer.start()
            await indexer.waitUntilIdle()
            try require(indexer.isPaused && !indexer.isRunning, "The pause was not kept across the launch")
            // A query with no words waits for the look at what the cache holds and opens no page of it.
            _ = await indexer.search("")
            try require(indexer.searchCacheMissingCount == 0 && indexer.searchIndexError == nil,
                        "The check's damage is not past the cache's first pages: the PDFs it holds could not be listed: \(states(store, indexer))")
            let revision = indexer.searchRevision
            let damaged = await indexer.search("eelgrass")
            try require(damaged.allSatisfy { $0.pageNumber == nil } && indexer.searchIndexError != nil,
                        "A damaged search cache returned page hits, or reported no error: \(damaged); \(states(store, indexer))")
            try require(indexer.searchCacheMissingCount == names.count,
                        "A library whose search cache is damaged did not count its PDFs as missing from it: \(indexer.searchCacheMissingCount) of \(names.count)")
            try require(await indexer.search("dunes").map(\.pageNumber) == [nil] && indexer.searchCacheMissingCount == names.count,
                        "A title stopped matching, or the count changed, while the search cache was damaged: \(states(store, indexer))")
            try require(indexer.isPaused && !indexer.isRunning && indexer.searchRevision == revision && Data(contentsOf: cache) == found,
                        "A paused library rebuilt its damaged search cache before reading was resumed")

            // Resume rebuilds the cache and fills it from the saved page text.
            indexer.resume()
            await indexer.waitUntilIdle()
            let rebuilt = await indexer.search("eelgrass")
            try require(onPageTwo(rebuilt, of: names.count),
                        "Page text was not found after a damaged search cache was rebuilt: \(rebuilt); \(states(store, indexer))")
            try require(indexer.searchIndexError == nil && indexer.searchCacheMissingCount == 0,
                        "A rebuilt search cache still reported an error or missing PDFs: \(states(store, indexer))")
            try require(keptItsText(store) && indexer.failedDocuments.isEmpty,
                        "Rebuilding the search cache read a PDF again, or failed one: \(states(store, indexer))")

            // The new cache is damaged in the same launch, as on storage that goes on failing. It is
            // rebuilt once in a launch: this time the error is shown and the file is left as it is.
            found = try damage()
            let again = await indexer.search("eelgrass")
            try require(again.allSatisfy { $0.pageNumber == nil } && indexer.searchIndexError != nil,
                        "A search cache damaged while Sheaf was open returned page hits, or reported no error: \(again); \(states(store, indexer))")
            await indexer.waitUntilIdle()
            indexer.start()
            await indexer.waitUntilIdle()
            let still = await indexer.search("eelgrass")
            try require(Data(contentsOf: cache) == found && still.allSatisfy { $0.pageNumber == nil } && indexer.searchIndexError != nil,
                        "A search cache damaged a second time in one launch was rebuilt again: \(still); \(states(store, indexer))")
            try require(keptItsText(store), "A search cache damaged a second time changed what was read: \(states(store, indexer))")
            await indexer.stop()
        }

        // The launch after that is reading. Its first search meets the damage left there and asks
        // for the rebuild itself: nothing else would start one in a library with nothing to read.
        do {
            let (store, indexer) = try open(library, suite: suite)
            await store.scanFolder()
            indexer.start()
            await indexer.waitUntilIdle()
            try require(!indexer.isPaused && indexer.searchCacheMissingCount == 0 && indexer.searchIndexError == nil,
                        "The damaged search cache was noticed before any search: \(states(store, indexer))")
            let damaged = await indexer.search("eelgrass")
            try require(damaged.allSatisfy { $0.pageNumber == nil } && indexer.searchCacheMissingCount == names.count,
                        "A damaged search cache returned page hits, or its PDFs were not counted as missing from it: \(damaged); \(states(store, indexer))")
            await indexer.waitUntilIdle()
            let rebuilt = await indexer.search("eelgrass")
            try require(onPageTwo(rebuilt, of: names.count) && indexer.searchIndexError == nil && indexer.searchCacheMissingCount == 0,
                        "A search that met a damaged cache did not have it rebuilt: \(rebuilt); \(states(store, indexer))")
            try require(keptItsText(store) && indexer.failedDocuments.isEmpty,
                        "Rebuilding the search cache read a PDF again, or failed one: \(states(store, indexer))")
            indexer.pause()
            await indexer.stop()
        }

        // Damaged once more, and a fourth PDF is in the folder at the next launch, which is paused.
        // Resume begins one run, and nothing asks for another. Adding the new PDF's text to the
        // cache meets the damage before any search does, at the end of that run, and the cache is
        // rebuilt all the same.
        _ = try damage()
        try write("A survey of saltings.\u{0C}Notes on eelgrass beds.", to: files.appendingPathComponent("Saltings.pdf"))
        do {
            let (store, indexer) = try open(library, suite: suite)
            await store.scanFolder()
            indexer.start()
            await indexer.waitUntilIdle()
            try require(indexer.isPaused && !indexer.isRunning && store.documents.count == names.count + 1 && indexer.pendingCount == 1,
                        "A paused library read the new PDF, or did not list it: \(states(store, indexer))")
            indexer.resume()
            await indexer.waitUntilIdle()
            let earlier = store.documents.filter { $0.relativePath != "Saltings.pdf" }
            try require(store.documents.count == names.count + 1 && earlier.count == names.count &&
                        store.documents.allSatisfy { $0.processingState == .ready && $0.textRevision != nil } &&
                        earlier.allSatisfy { read[$0.relativePath] == $0.textRevision } && indexer.failedDocuments.isEmpty,
                        "A new PDF was not read beside a damaged search cache, or an earlier one was read again: \(states(store, indexer))")
            try require(indexer.searchIndexError == nil && indexer.searchCacheMissingCount == 0,
                        "A search cache found damaged while a new PDF's text was added was not rebuilt: \(states(store, indexer))")
            let all = await indexer.search("eelgrass")
            try require(onPageTwo(all, of: names.count + 1),
                        "Page text was not found after the search cache was rebuilt for a new PDF: \(all); \(states(store, indexer))")
            await indexer.stop()
        }
        print("PASS: a search cache damaged past its first pages is rebuilt (overwritten from byte 8,192 on, so the PDFs it holds can still be listed: the search that meets the damage finds no page and counts every PDF as missing from the cache, and a title still matches; a paused library leaves the file alone until Resume, a reading one rebuilds it for that search, and one that meets the damage while adding a new PDF's text rebuilds it with no search; pages are then found again with no error and no PDF read again; a cache damaged a second time in one launch is left as it is with the error shown, and the next launch rebuilds it)")
    }

    /// The search cache holds the text of every page twice and can be filled again from the saved
    /// page text at any time, yet it sat beside the library in Sheaf's storage folder, which iCloud
    /// and Finder backups and Time Machine copy. So a backup carried the text of every PDF, even of
    /// a chosen folder that is not backed up. The cache must be kept in a folder of its own inside
    /// the storage folder, marked as excluded from backups when the cache is opened and when it is
    /// rebuilt, so its file, the `-wal` and `-shm` files SQLite keeps beside it and a rebuilt file
    /// are all left out. The cache an earlier version left beside the library is deleted. The
    /// library's catalog and its saved page text stay where they are, in backups.
    private static func searchCacheIsKeptOutOfBackups(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.SearchCacheBackupChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let names = ["Coves", "Inlets", "Skerries"]
        for name in names {
            try write("A survey of \(name.lowercased()).\u{0C}Notes on kelp holdfasts.", to: files.appendingPathComponent(name + ".pdf"))
        }
        // What an earlier version left beside the library: the cache, and the two files SQLite keeps beside it.
        let earlier = ["", "-wal", "-shm"].map { library.appendingPathComponent("Search.sqlite" + $0) }
        for file in earlier { try write("Search cache text an earlier version left.", to: file) }
        /// Read from a new URL each time, so no value read before is used again.
        func excluded(_ url: URL) throws -> Bool {
            try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        }
        /// Of the storage folder and the folders directly inside it, those holding a file named Search.sqlite.
        func foldersHoldingTheCache() throws -> [URL] {
            let inside = try FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: [.isDirectoryKey])
                .filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
            return ([library] + inside).filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Search.sqlite").path) }
        }
        /// Requires the search cache to be kept out of backups, and the rest of the library to stay
        /// in them. Returns the cache's file.
        func requireKeptOutOfBackups(_ when: String) throws -> URL {
            let left = earlier.filter { FileManager.default.fileExists(atPath: $0.path) }.map(\.lastPathComponent)
            try require(left.isEmpty, "Search cache files were directly in the library's storage folder, which is backed up, \(when): \(left)")
            let holding = try foldersHoldingTheCache()
            guard holding.count == 1, let folder = holding.first else {
                throw Failure(description: "The search cache was not in one folder inside the library's storage folder \(when): \(holding.map(\.lastPathComponent))")
            }
            try require(excluded(folder), "The search cache's folder, \(folder.lastPathComponent), was not excluded from backups \(when)")
            let backedUp = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { try !excluded($0) }.map(\.lastPathComponent)
            try require(backedUp.isEmpty, "Files in the search cache's folder were not excluded from backups \(when): \(backedUp)")
            let catalog = library.appendingPathComponent("Library.store")
            let pageText = library.appendingPathComponent("PageText.leased-v2.sqlite")
            try require(FileManager.default.fileExists(atPath: catalog.path) && FileManager.default.fileExists(atPath: pageText.path),
                        "The library's catalog or its saved page text was not where it was \(when)")
            try require(!excluded(library) && !excluded(catalog) && !excluded(pageText),
                        "The library's storage folder, its catalog or its saved page text was excluded from backups \(when)")
            return folder.appendingPathComponent("Search.sqlite")
        }
        func onPageTwo(_ hits: [SearchHit]) -> Bool { hits.count == names.count && hits.allSatisfy { $0.pageNumber == 2 } }
        func state(_ indexer: PDFLibraryIndexer) -> String {
            "\(indexer.searchCacheMissingCount) missing from the search cache; search error: \(indexer.searchIndexError ?? "nil")"
        }

        // The storage folder holds the cache an earlier version left there. Three PDFs are read, and a
        // search opens the cache. The store and the indexer are released with this block, so nothing
        // of this launch holds the cache.
        let cache: URL
        var read: [String: String] = [:]
        do {
            let (store, indexer) = try open(library, suite: suite)
            try require(await store.connectFolder(files) && store.documents.count == names.count, "The backup fixtures were not scanned")
            indexer.start()
            await indexer.waitUntilIdle()
            try require(store.documents.allSatisfy { $0.processingState == .ready && $0.textRevision != nil },
                        "The backup fixtures were not read")
            read = Dictionary(uniqueKeysWithValues: store.documents.map { ($0.relativePath, $0.textRevision ?? "") })
            let hits = await indexer.search("holdfasts")
            try require(onPageTwo(hits) && indexer.searchIndexError == nil, "The backup fixtures were not searchable: \(hits); \(state(indexer))")
            cache = try requireKeptOutOfBackups("when the indexer opened it")
            await indexer.stop()
        }

        // At the next launch the cache's file is no database, as after a storage fault, and its folder
        // has lost the mark. SQLite will not open the file, so only a rebuild makes it a database again.
        // The run rebuilds the cache from the saved page text, with no PDF read again.
        var folder = cache.deletingLastPathComponent()
        var unmarked = URLResourceValues()
        unmarked.isExcludedFromBackup = false
        try folder.setResourceValues(unmarked)
        try require(!excluded(folder), "The check could not take the mark off the search cache's folder")
        try Data("This file is no database.".utf8).write(to: cache)
        do {
            let (store, indexer) = try open(library, suite: suite)
            await store.scanFolder()
            indexer.start()
            await indexer.waitUntilIdle()
            let hits = await indexer.search("holdfasts")
            try require(onPageTwo(hits) && indexer.searchIndexError == nil && indexer.searchCacheMissingCount == 0,
                        "The search cache was not rebuilt from the saved page text: \(hits); \(state(indexer))")
            try require(store.documents.allSatisfy { $0.processingState == .ready && read[$0.relativePath] == $0.textRevision },
                        "Rebuilding the search cache read a PDF again")
            let rebuilt = try requireKeptOutOfBackups("after the indexer rebuilt it")
            let handle = try FileHandle(forReadingFrom: rebuilt)
            defer { try? handle.close() }
            try require(rebuilt.path == cache.path && handle.read(upToCount: 16) == Data("SQLite format 3\u{0}".utf8),
                        "The search cache was not rebuilt where it was kept")
            await indexer.stop()
        }
        print("PASS: the search cache is kept out of backups (in a folder of its own inside the library's storage folder, marked as excluded from backups when the cache is opened and again when it is rebuilt, so its file, the -wal and -shm files beside it and a rebuilt file are all left out; the cache an earlier version left beside the library is deleted; the library's catalog and its saved page text stay where they are, in backups)")
    }

    /// An update that changes the search cache's format empties it at the next launch. With
    /// reading paused the cache is not refilled, so search must be able to say that it is
    /// incomplete; resuming refills it and makes the pages searchable again.
    private static func searchSaysWhenItsCacheIsBeingPrepared(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.EmptiedSearchCacheChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let names = ["Tides", "Harbours", "Lighthouses"]
        for name in names {
            try write("A survey of \(name.lowercased()).\u{0C}Notes on barnacle growth.", to: files.appendingPathComponent(name + ".pdf"))
        }
        func launch() throws -> (PDFLibraryStore, PDFLibraryIndexer) {
            let store = try PDFLibraryStore(storageDirectory: library)
            // No interval between announcements, so every PDF added to the cache is announced.
            let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
                workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: UserDefaults(suiteName: suite)!,
                extractor: FixtureExtractor(), batchPause: .milliseconds(1), searchRefreshInterval: .zero)
            return (store, indexer)
        }
        var (store, indexer) = try launch()
        try require(await store.connectFolder(files) && store.documents.count == names.count, "Search-cache fixtures were not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        let read = store.documents.filter { $0.processingState == .ready && $0.textRevision != nil }.count
        try require(read == names.count, "The search-cache fixtures were not read: \(read)")
        let before = await indexer.search("barnacle")
        try require(before.count == read && before.allSatisfy { $0.pageNumber == 2 } && indexer.searchCacheMissingCount == 0,
                    "A library that was read was not searchable, or counted PDFs as missing from the search cache: \(indexer.searchCacheMissingCount)")

        // The user pauses reading, and the next build expects another cache format.
        indexer.pause()
        await indexer.stop()
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try require(sqlite3_open_v2(PDFLibraryIndexer.searchCacheURL(in: library).path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK &&
                    sqlite3_exec(database, "PRAGMA user_version=2", nil, nil, nil) == SQLITE_OK,
                    "The search cache's version could not be set back")
        sqlite3_close(database)
        database = nil

        (store, indexer) = try launch()
        await store.scanFolder()
        indexer.start()
        await indexer.waitUntilIdle()
        try require(indexer.isPaused && !indexer.isRunning, "The pause was not kept across the launch")
        let paused = await indexer.search("barnacle")
        try require(paused.allSatisfy { $0.pageNumber == nil } && paused.isEmpty, "An emptied search cache returned page hits: \(paused)")
        try require(store.documents.filter { $0.processingState == .ready && $0.textRevision != nil }.count == read && indexer.pendingCount == 0,
                    "Emptying the search cache made PDFs count as unread")
        try require(indexer.searchCacheMissingCount == read,
                    "A paused library did not count the PDFs missing from its search cache: \(indexer.searchCacheMissingCount) of \(read)")
        try require(await indexer.search("tides").map(\.pageNumber) == [nil], "A title stopped matching while the search cache was empty")

        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = indexer.searchCacheMissingCount } onChange: { changed.withLock { $0 = true } }
        let revision = indexer.searchRevision
        indexer.resume()
        await indexer.waitUntilIdle()
        try require(changed.withLock { $0 } && indexer.searchCacheMissingCount == 0,
                    "Resuming did not refill the search cache: \(indexer.searchCacheMissingCount) still missing")
        try require(indexer.searchRevision - revision >= read,
                    "A refill announced new text only at its end: \(indexer.searchRevision - revision) for \(read) PDFs")
        let after = await indexer.search("barnacle")
        try require(after.count == read && after.allSatisfy { $0.pageNumber == 2 }, "Page text was not searchable after the refill: \(after)")
        await indexer.stop()
        print("PASS: search says when its text cache is still being prepared, without refilling it while reading is paused, and finds pages again after resume")
    }

    private static func phraseFoundAcrossLineBreak(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.WrappedPhraseChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write("A cover page about orchards.\u{0C}Results from the annual orchard\nsurvey show steady growth.\u{0C}Closing notes.",
                  to: files.appendingPathComponent("Orchards.pdf"))
        try write("Annual reports and orchard maps, kept apart.", to: files.appendingPathComponent("Maps.pdf"))
        let (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files) && store.documents.count == 2, "Wrapped-phrase fixtures were not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        guard let orchards = store.documents.first(where: { $0.relativePath == "Orchards.pdf" }) else {
            throw Failure(description: "Orchards.pdf missing")
        }
        try require(orchards.processingState == .ready, "The wrapped-phrase fixture was not read: \(orchards.processingState)")
        let query = "\"annual orchard survey\""
        let hits = await indexer.search(query)
        try require(hits.map(\.id) == [orchards.id] && hits.first?.pageNumber == 2,
                    "A quoted phrase broken across a line was not found on its page: \(hits)")
        let spaced = await indexer.search("\"orchard  survey\"")
        try require(spaced.map(\.id) == [orchards.id] && spaced.first?.pageNumber == 2,
                    "A quoted phrase with extra spaces was not found on its page: \(spaced)")
        let finder = PDFPassageFinder()
        guard let snapshot = try await indexer.textSnapshot(for: orchards),
              let match = try await finder.find(snapshot: snapshot, query: query, startingPage: 2,
                                                after: nil, direction: .forward) else {
            throw Failure(description: "Find lost the quoted phrase on its source page")
        }
        let page = try await finder.pageText(for: match, snapshot: snapshot)
        let original = "annual orchard\nsurvey"
        try require(match.cursor.page == 2 && match.matchedText == original &&
                    page.copyText(selection: match.cursor.range) == original, "Find changed the wrapped phrase")
        try require(try await finder.matchCounts(snapshot: snapshot, query: query) == [0, 1, 0],
                    "The wrapped phrase was counted on the wrong page")
        try require(try await finder.placeOnPage(of: match.cursor, snapshot: snapshot, query: query) == 1,
                    "Find lost the position of the wrapped phrase")
        await indexer.stop()
        print("PASS: a quoted phrase across a line break opens, counts and copies on its original page")
    }

    /// Typeset PDFs use U+2019 for an apostrophe and U+201C/U+201D around a phrase; a reader types
    /// straight ones on the Mac. Search goes through the persistent cache, which stores normalized text.
    private static func curlyQuotesFoundThroughTheCache(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.CurlyQuoteChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try write("A cover page about estuaries.\u{0C}The heron\u{2019}s nest was \u{201C}remarkably sturdy\u{201D} this year.\u{0C}Closing notes.",
                  to: files.appendingPathComponent("Herons.pdf"))
        try write("Typed by hand: the egret's nest was remarkably flimsy.", to: files.appendingPathComponent("Egrets.pdf"))
        let (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files) && store.documents.count == 2, "Curly-quote fixtures were not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        guard let herons = store.documents.first(where: { $0.relativePath == "Herons.pdf" }),
              let egrets = store.documents.first(where: { $0.relativePath == "Egrets.pdf" }) else {
            throw Failure(description: "Curly-quote fixtures missing")
        }
        try require(herons.processingState == .ready && egrets.processingState == .ready,
                    "The curly-quote fixtures were not read: \(herons.processingState), \(egrets.processingState)")
        let straight = await indexer.search("heron's")
        try require(straight.map(\.id) == [herons.id] && straight.first?.pageNumber == 2,
                    "A straight apostrophe did not find the PDF's curly one on its page: \(straight)")
        let curly = await indexer.search("egret\u{2019}s")
        try require(curly.map(\.id) == [egrets.id] && curly.first?.pageNumber == 1,
                    "A curly apostrophe did not find the PDF's straight one: \(curly)")
        // The page puts no quotes around these two words, so only a query read as a phrase finds them together.
        let phrase = await indexer.search("\u{201C}this year\u{201D}")
        try require(phrase.map(\.id) == [herons.id] && phrase.first?.pageNumber == 2,
                    "A phrase typed in curly quotes was not found on its page: \(phrase)")
        // Straight quotes typed around words copied from the page keep the page's curly quotes inside the phrase.
        let copied = await indexer.search("\"was \u{201C}remarkably sturdy\u{201D} this\"")
        try require(copied.map(\.id) == [herons.id] && copied.first?.pageNumber == 2,
                    "A straight-quoted phrase holding the page's curly quotes was not found on its page: \(copied)")
        await indexer.stop()
        print("PASS: search finds words and phrases typed with straight or curly quotes and apostrophes, with their page number")
    }

    /// Hindi and Thai write a vowel sign or a tone mark after the letter that carries it, so the
    /// code points of "देश" (country) are also the first code points of "देशों" (countries). The
    /// search cache compares code points and returns both pages; `SearchEngine` compares whole
    /// letters and takes only the page that holds the word itself. A PDF where the longer form
    /// comes on an earlier page must still be found, on the page that holds the word.
    private static func cacheFindsAWordPastAPageThatAddsAVowelSign(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.VowelSignChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let desh = "देश", deshon = "देशों", bharat = "भारत", mai = "ไม"
        let countries = "देशों का इतिहास", indian = "भारतीय लोग", no = "ไม่ใช่"
        try write(countries + "\u{0C}Weather notes.\u{0C}भारत एक देश है", to: files.appendingPathComponent("Hindi.pdf"))
        try write(no + "\u{0C}ระยะทางหนึ่งไมล์", to: files.appendingPathComponent("Thai.pdf"))
        try write(indian + "\u{0C}Weather notes.\u{0C}यह भारत है", to: files.appendingPathComponent("India.pdf"))

        // What the case rests on. Words of fewer than three letters are looked for in the cache
        // one way and longer words another, and each earlier page holds its word's code points
        // without holding the word, so the cache returns that page first and search rejects it.
        let letters = [desh, mai, bharat].map { SearchEngine.normalize($0).count }
        try require(letters == [2, 2, 3], "The words no longer cover both ways the search cache looks for a word: \(letters) letters")
        for (word, page) in [(desh, countries), (bharat, indian), (mai, no)] {
            let word = SearchEngine.normalize(word), page = SearchEngine.normalize(page)
            try require(Data(page.utf8).range(of: Data(word.utf8)) != nil && !page.contains(word),
                        "An earlier page no longer holds the code points of \(word) without holding the word")
        }

        let (store, indexer) = try open(library, suite: suite)
        try require(await store.connectFolder(files) && store.documents.count == 3, "Vowel-sign fixtures were not scanned")
        indexer.start()
        await indexer.waitUntilIdle()
        let unread = store.documents.filter { $0.processingState != .ready || $0.textRevision == nil }.map(\.relativePath)
        try require(unread.isEmpty, "The vowel-sign fixtures were not read: \(unread)")

        /// Each hit as its file and page, in file order; a hit that page text did not give says what did.
        func found(_ query: String) async -> [String] {
            await indexer.search(query).map { hit in
                let name = store.documents.first { $0.id == hit.id }?.relativePath ?? hit.id.uuidString
                let page = hit.pageNumber.map { "page \($0)" } ?? "no page"
                return name + " " + page + (hit.reason == "Matched document text" ? "" : " (" + hit.reason + ")")
            }.sorted()
        }
        let foundDesh = await found(desh), foundMai = await found(mai), foundBharat = await found(bharat)
        try require(indexer.searchCacheMissingCount == 0 && indexer.searchIndexError == nil,
                    "The search cache was not ready for the vowel-sign fixtures: \(indexer.searchCacheMissingCount) missing; \(indexer.searchIndexError ?? "no error")")
        try require(foundDesh == ["Hindi.pdf page 3"] && foundMai == ["Thai.pdf page 2"] &&
                    foundBharat == ["Hindi.pdf page 3", "India.pdf page 3"],
                    "A word was not found on the page that holds it: desh: \(foundDesh); mai: \(foundMai); bharat: \(foundBharat)")
        // The longer form is still found where it is printed, and nowhere else.
        let foundDeshon = await found(deshon)
        try require(foundDeshon == ["Hindi.pdf page 1"], "The form with its vowel sign was not found on its own page: \(foundDeshon)")
        await indexer.stop()
        print("PASS: the search cache finds a word past a page that holds it with a vowel sign added (Hindi and Thai words of two letters and a Hindi word of three, each on a later page of a PDF whose earlier page holds its code points inside a longer form; the longer form is found on its own page)")
    }

    /// Holds Hang.pdf's batch that starts at one page until the check stops the indexer,
    /// so the check sees that batch while it is being read.
    private actor HoldingFixtureExtractor: TextExtracting {
        private let page: Int
        private(set) var holding = false

        init(holdingAt page: Int) { self.page = page }

        func extract(url: URL, kind: DocumentKind, startingAt: Int, indexedTextBytes: Int) async throws -> ExtractionResult {
            if url.lastPathComponent == "Hang.pdf", startingAt == page {
                holding = true
                while true { try await Task.sleep(for: .milliseconds(20)) }
            }
            return try await FixtureExtractor().extract(url: url, kind: kind, startingAt: startingAt,
                                                         indexedTextBytes: indexedTextBytes)
        }
    }

    private static func damagedInterruptionCounts(root: URL) async throws {
        let suite = "Sheaf.InterruptionCounts." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        // No folder is connected, so a first interruption leaves the PDF waiting.
        let store = try PDFLibraryStore(storageDirectory: root)
        let file = try PDFFileObservation(relativePath: "Paper.pdf", sha256: String(repeating: "a", count: 64), byteCount: 5)
        store.reconcile(observed: [file], scanIsComplete: true)
        guard let book = store.documents.first else { throw Failure(description: "Missing interrupted PDF") }
        let key = book.id.uuidString, counts = "sheafInterruptedReads", current = "sheafReadingNow"

        func check(_ prior: Any, revision: Any? = nil, repeated: Bool = false) async throws {
            let indexer = PDFLibraryIndexer(store: store, storageDirectory: root,
                workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: preferences)
            indexer.pause()
            indexer.retry(book)
            indexer.markReading(book)
            guard var earlier = preferences.dictionary(forKey: current) else {
                throw Failure(description: "Missing interruption marker")
            }
            earlier["count"] = prior
            earlier["textRevision"] = revision
            preferences.set([key: earlier], forKey: counts)
            indexer.resume()
            await indexer.waitUntilIdle()
            let entry = preferences.dictionary(forKey: counts)?[key] as? [String: Any]
            try require(entry?["count"] as? Int == (repeated ? 2 : 1) &&
                        book.processingState == (repeated ? .failed : .queued) && preferences.object(forKey: current) == nil,
                        "Incorrect recovery for count \(prior), revision \(String(describing: revision))")
            await indexer.stop()
        }

        try await check(Int.max, repeated: true)
        try await check(Int.min)
        try await check(true)
        try await check(1.5)
        try await check("1")
        try await check(1, revision: false)
        try await check(1, revision: "different batch")
        try await check(1, repeated: true)
        print("PASS: interrupted reading counts saturate at two and malformed preferences cannot claim a second failure")
    }

    /// A process that ends while reading a PDF leaves the reading marker behind. The check
    /// cannot end a process, so it leaves that marker with the indexer's own helper and then
    /// opens a new store and indexer over the same storage and preferences, as a launch would.
    private static func readingThatEndsTheAppTwiceSetsThePDFAside(root: URL) async throws {
        let files = root.appendingPathComponent("Papers"), library = root.appendingPathComponent("Library")
        let suite = "Sheaf.InterruptedReadChecks." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let preferences = UserDefaults(suiteName: suite)!
        let message = "Sheaf stopped twice while reading this PDF, so it was set aside. Use “Read this PDF again” to retry."
        try write("Hang page one. Hang page one.\u{0C}Hang page two.\u{0C}Hang page three.", to: files.appendingPathComponent("Hang.pdf"))
        try write("Orchard text. Orchard text.", to: files.appendingPathComponent("Orchard.pdf"))
        try write("Harbour text. Harbour text.", to: files.appendingPathComponent("Harbour.pdf"))
        func launch(_ extractor: any TextExtracting) async throws -> (PDFLibraryStore, PDFLibraryIndexer) {
            let store = try PDFLibraryStore(storageDirectory: library)
            let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
                workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: preferences,
                extractor: extractor, batchPause: .milliseconds(1))
            await store.scanFolder()
            return (store, indexer)
        }
        func hang(_ store: PDFLibraryStore) throws -> PDFRecord {
            guard let record = store.documents.first(where: { $0.relativePath == "Hang.pdf" }) else {
                throw Failure(description: "Hang.pdf has no record")
            }
            return record
        }
        func waitUntilHolding(_ extractor: HoldingFixtureExtractor) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(10)
            while !(await extractor.holding), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            return await extractor.holding
        }
        var markerIsSet: Bool { preferences.object(forKey: "sheafReadingNow") != nil }

        // The first launch finds the PDFs; its process ends while reading Hang.pdf's first batch.
        let first = try PDFLibraryStore(storageDirectory: library)
        let firstIndexer = PDFLibraryIndexer(store: first, storageDirectory: library,
            workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: preferences,
            extractor: FixtureExtractor(), batchPause: .milliseconds(1))
        firstIndexer.pause()
        try require(await first.connectFolder(files) && first.documents.count == 3, "Interrupted-read fixtures were not scanned")
        await firstIndexer.waitUntilIdle()
        let unread = try hang(first)
        try require(unread.processingState == .queued && unread.textRevision == nil, "Hang.pdf was read while paused")
        // A process that ends in the middle of a batch leaves the record marked as being read.
        try require(first.saveProcessing { unread.processingState = .indexing }, "The record could not be left as being read")
        firstIndexer.markReading(unread)
        firstIndexer.forgetReadingMarker()
        try require(!markerIsSet, "Leaving the screen or quitting in the ordinary way left the reading marker behind")
        firstIndexer.markReading(unread)
        await firstIndexer.stop()

        // The second launch counts that once and reads Hang.pdf again from the same page.
        // A batch that is cancelled clears the marker; then this process ends during the same batch too.
        let holdFirst = HoldingFixtureExtractor(holdingAt: 0)
        let (second, secondIndexer) = try await launch(holdFirst)
        secondIndexer.resume()
        try require(try await waitUntilHolding(holdFirst), "After one interruption Hang.pdf was not read again")
        let reading = try hang(second)
        try require(markerIsSet && reading.processingState == .indexing,
                    "The batch being read left no reading marker: \(reading.processingState)")
        await secondIndexer.stop()
        try require(!markerIsSet, "A cancelled batch left its reading marker behind")
        try require(reading.processingState == .queued && reading.textRevision == nil,
                    "A stopped read did not leave Hang.pdf queued at its first page")
        // A process that ends in the middle of a batch leaves the record marked as being read.
        try require(second.saveProcessing { reading.processingState = .indexing }, "The record could not be left as being read")
        secondIndexer.markReading(reading)

        // The third launch finds the marker for the same PDF at the same page again and sets it aside.
        let (third, thirdIndexer) = try await launch(FixtureExtractor())
        thirdIndexer.start()
        await thirdIndexer.waitUntilIdle()
        let setAside = try hang(third)
        try require(setAside.processingState == .failed && setAside.processingMessage == message,
                    "A PDF that interrupted reading twice was not set aside: \(setAside.processingState) \(setAside.processingMessage ?? "nil")")
        try require(third.documents.filter { $0.id != setAside.id }.allSatisfy { $0.processingState == .ready } &&
                    thirdIndexer.failedDocuments.map(\.id) == [setAside.id] && !markerIsSet,
                    "The other PDFs did not finish while one was set aside: \(third.documents.map(\.processingState))")

        // Retry clears the count: one more interruption at the same page does not set it aside again.
        thirdIndexer.pause()
        await thirdIndexer.waitUntilIdle()
        thirdIndexer.retry(setAside)
        try require(setAside.processingState == .queued && setAside.processingMessage == nil && setAside.textRevision == nil,
                    "Retry did not queue the set-aside PDF from its first page")
        // A process that ends in the middle of a batch leaves the record marked as being read.
        try require(third.saveProcessing { setAside.processingState = .indexing }, "The record could not be left as being read")
        thirdIndexer.markReading(setAside)
        await thirdIndexer.stop()

        // The fourth launch reads it again: the first batch is saved, then this process ends during the second.
        let holdSecond = HoldingFixtureExtractor(holdingAt: 2)
        let (fourth, fourthIndexer) = try await launch(holdSecond)
        fourthIndexer.resume()
        let retried = try hang(fourth)
        try require(try await waitUntilHolding(holdSecond),
                    "After a retry and one interruption Hang.pdf was not read again: \(retried.processingState) \(retried.processingMessage ?? "nil")")
        let firstBatch = retried.textRevision
        try require(firstBatch != nil && markerIsSet, "The first batch after a retry was not saved before the second began")
        await fourthIndexer.stop()
        try require(!markerIsSet, "A cancelled second batch left its reading marker behind")
        // A process that ends in the middle of a batch leaves the record marked as being read.
        try require(fourth.saveProcessing { retried.processingState = .indexing }, "The record could not be left as being read")
        fourthIndexer.markReading(retried)

        // A launch after a saved batch starts counting again, so one interruption does not set it aside.
        let (fifth, fifthIndexer) = try await launch(FixtureExtractor())
        fifthIndexer.start()
        await fifthIndexer.waitUntilIdle()
        let finished = try hang(fifth)
        try require(finished.processingState == .ready && finished.textRevision != firstBatch,
                    "A PDF interrupted once after a saved batch was not read to the end: \(finished.processingState) \(finished.processingMessage ?? "nil")")
        guard let text = try await fifthIndexer.textSnapshot(for: finished) else { throw Failure(description: "Hang.pdf's text is missing") }
        try require(text.count == 3 && fifth.documents.allSatisfy { $0.processingState == .ready } && !markerIsSet &&
                    preferences.object(forKey: "sheafInterruptedReads") == nil,
                    "Reading Hang.pdf to the end did not keep its pages and clear its count")
        await fifthIndexer.stop()
        print("PASS: a PDF that interrupts reading twice at the same page is set aside, the other PDFs finish, and a saved batch or retry starts the count again")
    }
}
