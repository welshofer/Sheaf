import Foundation
import CryptoKit
import PDFKit
import SheafCore

struct PDFSearchPassage: Equatable, Sendable {
    let cursor: PassageCursor
    let pageTextDigest: String
    let pageUTF16Count: Int
    let matchedText: String
    let excerpt: String
    /// True when the search passed the last page (or the first, going backward)
    /// and continued from the other end of the document to find this match.
    var wrapped = false

    /// The page number alone cannot identify a match after a PDF or its text changes.
    func matches(_ text: String) -> Bool {
        text.utf16.count == pageUTF16Count && PDFPassageFinder.digest(text) == pageTextDigest
            && Range(cursor.range, in: text).map { text[$0] == matchedText } == true
    }
}

/// A single verified saved page. Keep the original text and its UTF-16 coordinates
/// together so selection, highlighting and copying refer to the same occurrence.
struct MatchedPageText: Sendable {
    let text: String
    let passage: PDFSearchPassage

    /// Save and both Copy actions use the same unmodified selection or Find excerpt.
    func quote(selection: NSRange) -> String? {
        if selection.length == 0 {
            // A long quoted match can extend beyond Find's bounded excerpt.
            return passage.excerpt.contains(passage.matchedText) ? passage.excerpt : passage.matchedText
        }
        // Foundation can form a range in the middle of a UTF-16 surrogate
        // pair. Swift slicing would silently expand it to the whole character.
        guard let range = Range(selection, in: text),
              range.lowerBound.samePosition(in: text) != nil,
              range.upperBound.samePosition(in: text) != nil else { return nil }
        return String(text[range])
    }

    static func withSource(_ quote: String, title: String, page: Int) -> String {
        "\(quote)\n\n— \(title), p. \(page)"
    }

    func copyText(selection: NSRange, sourceTitle: String? = nil) -> String? {
        guard let quote = quote(selection: selection) else { return nil }
        guard let sourceTitle else { return quote }
        return Self.withSource(quote, title: sourceTitle, page: passage.cursor.page)
    }
}

/// Only one page and one occurrence are retained per request. No PDFKit object
/// crosses to the UI; OCR/extracted text remains useful without a local original.
actor PDFPassageFinder {
    func pageText(for passage: PDFSearchPassage, snapshot: PageTextSnapshot) throws -> MatchedPageText {
        try Task.checkCancellation()
        let page = try PageTextReader(snapshot).page(passage.cursor.page)
        guard page.number == passage.cursor.page, passage.matches(page.text) else { throw PageTextError.superseded }
        try Task.checkCancellation()
        return MatchedPageText(text: page.text, passage: passage)
    }

    /// With `wraps`, a search that reaches the end (or the start, going backward)
    /// continues from the other end and stops once the starting page has been
    /// searched from its other side, so nil means no page matches.
    func find(snapshot: PageTextSnapshot, query: String, startingPage: Int,
              after: PassageCursor?, direction: PassageDirection, wraps: Bool = false) throws -> PDFSearchPassage? {
        let terms = PassageSearch.terms(query)
        guard !terms.isEmpty, snapshot.count > 0 else { return nil }
        let reader = try PageTextReader(snapshot)
        let first = min(max(after?.page ?? startingPage, 1), snapshot.count)
        // The first visit searched the whole starting page unless it resumed after a match on it.
        let firstSearchedWhole = after?.page != first
        var number = first
        var wrapped = false
        while (1...snapshot.count).contains(number) {
            try Task.checkCancellation()
            let bound = wrapped ? nil : (after?.page == number ? after?.range : nil)
            let match: PDFSearchPassage? = try autoreleasepool {
                let page = try reader.page(number)
                guard let range = try PassageSearch.range(in: page.text, terms: terms,
                    after: bound, direction: direction, matchingPhraseWhitespace: true),
                      let swiftRange = Range(range, in: page.text) else { return nil }
                let start = page.text.index(swiftRange.lowerBound, offsetBy: -80, limitedBy: page.text.startIndex) ?? page.text.startIndex
                // Keep evidence display bounded even for a very long quoted query.
                let end = page.text.index(start, offsetBy: 400, limitedBy: page.text.endIndex) ?? page.text.endIndex
                // Whole words, so a passage saved or copied with nothing selected begins and ends with one.
                let words = SearchEngine.wholeWords(of: page.text, in: start..<end, around: swiftRange)
                return PDFSearchPassage(cursor: PassageCursor(page: number, range: range),
                    pageTextDigest: Self.digest(page.text), pageUTF16Count: page.text.utf16.count,
                    matchedText: String(page.text[swiftRange]), excerpt: String(page.text[words]),
                    wrapped: wrapped)
            }
            if let match { return match }
            if wrapped && number == first { return nil }
            number += direction == .forward ? 1 : -1
            if wraps, !wrapped, !(1...snapshot.count).contains(number) {
                wrapped = true
                number = direction == .forward ? 1 : snapshot.count
            }
            if wrapped && number == first && firstSearchedWhole { return nil }
        }
        return nil
    }

    /// How many matches Find steps through on each page of the text read so far, in page order.
    func matchCounts(snapshot: PageTextSnapshot, query: String) throws -> [Int] {
        let terms = PassageSearch.terms(query)
        guard !terms.isEmpty, snapshot.count > 0 else { return [] }
        let reader = try PageTextReader(snapshot)
        // A damaged generation may have holes. Grow only as each page is read.
        var counts: [Int] = []
        for number in 1...snapshot.count {
            try Task.checkCancellation()
            let count = try autoreleasepool {
                try PassageSearch.count(in: try reader.page(number).text, terms: terms, matchingPhraseWhitespace: true)
            }
            counts.append(count)
        }
        return counts
    }

    /// A match's place among the matches on its own page, counted from 1.
    func placeOnPage(of cursor: PassageCursor, snapshot: PageTextSnapshot, query: String) throws -> Int {
        let terms = PassageSearch.terms(query)
        guard !terms.isEmpty, (1...max(1, snapshot.count)).contains(cursor.page), snapshot.count > 0 else { return 0 }
        let reader = try PageTextReader(snapshot)
        return try PassageSearch.count(in: try reader.page(cursor.page).text, terms: terms,
                                       through: cursor.range, matchingPhraseWhitespace: true)
    }

    nonisolated static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Selection geometry is trusted only for identical native text. OCR-only and
/// changed extraction return nil, with an extracted-text route in the reader.
@MainActor enum PDFPassageHighlight {
    static func selection(for passage: PDFSearchPassage, in document: PDFDocument) -> PDFSelection? {
        guard let page = document.page(at: passage.cursor.page - 1), let text = page.string, passage.matches(text),
              let selection = page.selection(for: passage.cursor.range), selection.pages.count == 1,
              selection.pages.first === page else { return nil }
        let bounds = selection.bounds(for: page)
        guard !bounds.isNull, !bounds.isEmpty, bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.intersects(page.bounds(for: .cropBox)) else { return nil }
        selection.color = .systemYellow.withAlphaComponent(0.55)
        return selection
    }
}
