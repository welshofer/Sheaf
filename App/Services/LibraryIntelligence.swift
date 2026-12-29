import Foundation
import SheafCore

struct ExtractedTextBatch: Sendable {
    struct Page: Sendable {
        let number: Int
        let chunks: [String]
    }
    enum Row: Identifiable, Sendable {
        enum ID: Hashable, Sendable {
            case heading(Int)
            case chunk(page: Int, offset: Int)
        }
        case heading(Int)
        case text(page: Int, offset: Int, body: String)
        case empty(Int)

        var id: ID {
            switch self {
            case .heading(let page): .heading(page)
            case .text(let page, let offset, _): .chunk(page: page, offset: offset)
            case .empty(let page): .chunk(page: page, offset: 0)
            }
        }
    }
    let pages: [Page]
    let totalPages: Int
    let rows: [Row]
    var notice: String? = nil

    init(pages: [Page], totalPages: Int) {
        self.pages = pages
        self.totalPages = totalPages
        // Build stable, flat lazy rows on the reader actor, not during SwiftUI updates.
        rows = pages.flatMap { page in
            [.heading(page.number)] + (page.chunks.isEmpty ? [.empty(page.number)] :
                page.chunks.enumerated().map { .text(page: page.number, offset: $0.offset, body: $0.element) })
        }
    }
}

/// Serial text analysis on every client. Only immutable text snapshots cross this boundary.
protocol InsightAnalyzing: Sendable {
    func analyze(digest: String, filename: String, snapshot: PageTextSnapshot) async throws -> DocumentInsights
}

actor LibraryIntelligence: InsightAnalyzing {
    func captureHistory(keys: [String], dates: [Date]) throws -> [CaptureProvenance] {
        try Task.checkCancellation()
        let history = try CaptureProvenance.history(keys: keys, dates: dates)
        try Task.checkCancellation()
        return history.reversed()
    }

    func originalText(url: URL, choice: TextDecodingChoice = .automatic) throws -> BoundedTextDecoder.Result {
        try BoundedTextDecoder.read(url, maximumBytes: DerivedIndex.maximumTextBytes, choice: choice)
    }

    func originalTextBatch(url: URL, choice: TextDecodingChoice = .automatic) throws -> ExtractedTextBatch {
        let decoded = try originalText(url: url, choice: choice)
        var batch = try chunks([ExtractedPage(number: 1, text: decoded.text)], totalPages: 1)
        if decoded.truncated {
            batch.notice = "Showing the first 32 MiB of text. Share the original to read the complete file."
        }
        return batch
    }

    func selectedTextIndex(url: URL, choice: TextDecodingChoice) throws -> ExtractionResult {
        let decoded = try originalText(url: url, choice: choice)
        return ExtractionResult(pages: [.init(number: 1, text: decoded.text)],
            notice: decoded.truncated ? "Indexed the first 32 MiB using \(choice.label). The complete original is preserved." : "Decoded using \(choice.label).",
            requiresReview: decoded.truncated)
    }

    func textBatch(snapshot: PageTextSnapshot, startingAt: Int, count: Int = 20) throws -> ExtractedTextBatch {
        try autoreleasepool {
            let reader = try PageTextReader(snapshot)
            return try chunks(reader.window(startingAt: startingAt, count: count), totalPages: snapshot.count)
        }
    }

    /// Legacy compatibility for migration checks. App reading uses page snapshots.
    func textBatch(pagesData: Data, startingAt: Int, count: Int = 20) throws -> ExtractedTextBatch {
        try autoreleasepool {
            let pages = pagesData.isEmpty ? [] : try JSONDecoder().decode([ExtractedPage].self, from: pagesData)
            let start = min(max(0, startingAt), pages.count)
            let end = min(pages.count, start + max(1, min(count, 20)))
            return try chunks(Array(pages[start..<end]), totalPages: pages.count)
        }
    }

    private func chunks(_ pages: [ExtractedPage], totalPages: Int) throws -> ExtractedTextBatch {
        let window = try pages.map { page in
            var chunks: [String] = []
            var cursor = page.text.startIndex
            while cursor < page.text.endIndex {
                try Task.checkCancellation()
                let end = page.text.index(cursor, offsetBy: 4_000, limitedBy: page.text.endIndex) ?? page.text.endIndex
                chunks.append(String(page.text[cursor..<end])); cursor = end
            }
            return ExtractedTextBatch.Page(number: page.number, chunks: chunks)
        }
        return ExtractedTextBatch(pages: window, totalPages: totalPages)
    }

    func analyze(digest: String, filename: String, snapshot: PageTextSnapshot) throws -> DocumentInsights {
        try autoreleasepool {
            let reader = try PageTextReader(snapshot)
            let result = try KeywordExtractor.extract(originalSHA256: digest, filename: filename,
                totalPages: snapshot.count, hasText: snapshot.textBytes > 0) { try reader.page($0 + 1) }
            try result.validate(originalSHA256: digest, totalPages: snapshot.count) { try reader.page($0).text }
            return result
        }
    }

    func analyze(digest: String, filename: String, pagesData: Data) throws -> DocumentInsights {
        try autoreleasepool {
            try Task.checkCancellation()
            let pages = pagesData.isEmpty ? [] : try JSONDecoder().decode([ExtractedPage].self, from: pagesData)
            let result = try KeywordExtractor.extract(originalSHA256: digest, filename: filename, pages: pages)
            try result.validate(originalSHA256: digest, pages: pages)
            return result
        }
    }

    private var organization: (revision: Int, value: LibraryOrganization)?
    private var relatedCache: [UUID: [RelatedDocument]] = [:]
    private var relatedAccessOrder: [UUID] = []
    private var relatedRankingCount = 0
    private var relatedCandidateVisits = 0
    private let relatedCacheLimit = 16

    func organize(_ documents: [InsightDocument], revision: Int) throws -> [SmartCollection] {
        let prepared = try LibraryOrganizer.organize(documents)
        try Task.checkCancellation()
        organization = (revision, prepared)
        relatedCache.removeAll(keepingCapacity: true)
        relatedAccessOrder.removeAll(keepingCapacity: true)
        return prepared.collections
    }

    func relatedDocuments(for documentID: UUID, revision: Int) throws -> [RelatedDocument] {
        try Task.checkCancellation()
        guard let organization, organization.revision == revision else { return [] }
        if let cached = relatedCache[documentID] {
            touchRelated(documentID)
            return cached
        }
        let ranking = try organization.value.relatedDocuments(to: documentID)
        try Task.checkCancellation()
        relatedRankingCount += 1
        relatedCandidateVisits += ranking.candidateVisits
        relatedCache[documentID] = ranking.documents
        touchRelated(documentID)
        if relatedAccessOrder.count > relatedCacheLimit {
            relatedCache.removeValue(forKey: relatedAccessOrder.removeFirst())
        }
        return ranking.documents
    }

    /// A delayed disable request must never clear a newer enabled revision.
    func discardOrganization(before revision: Int) {
        guard let organization, organization.revision < revision else { return }
        self.organization = nil
        relatedCache.removeAll()
        relatedAccessOrder.removeAll()
    }

    func relatedWorkCounts() -> (rankings: Int, candidateVisits: Int, cachedDocuments: Int) {
        (relatedRankingCount, relatedCandidateVisits, relatedCache.count)
    }

    private func touchRelated(_ documentID: UUID) {
        relatedAccessOrder.removeAll { $0 == documentID }
        relatedAccessOrder.append(documentID)
    }
}
