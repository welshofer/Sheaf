import Foundation

/// A transient preview selection. Moving the finger never changes the reader's page.
public struct PDFPageScrub: Sendable, Equatable {
    public let startPage: Int
    public let pageCount: Int
    public private(set) var candidate: Int?

    public init(page: Int, pageCount: Int) {
        self.pageCount = max(1, pageCount)
        startPage = min(max(1, page), self.pageCount)
        candidate = startPage
    }

    /// One track length traverses the document. Pulling away cancels the jump;
    /// returning to the track resumes the same drag without changing its origin.
    public mutating func update(translation: Double, trackLength: Double, distanceFromTrack: Double) {
        guard translation.isFinite, trackLength.isFinite, trackLength > 0,
              distanceFromTrack.isFinite, abs(distanceFromTrack) <= 88 else {
            candidate = nil
            return
        }
        let fraction = min(1, max(-1, translation / trackLength))
        let page = Double(startPage) + (fraction * Double(pageCount - 1)).rounded()
        candidate = page >= Double(pageCount) ? pageCount : (page <= 1 ? 1 : Int(page))
    }

    public static func visiblePages(around page: Int, pageCount: Int) -> [Int] {
        guard pageCount > 0 else { return [] }
        let count = min(5, pageCount)
        let first = min(max(1, page - 2), pageCount - count + 1)
        return Array(first..<(first + count))
    }
}

/// A page number as typed into Go to Page.
public enum PDFPageEntry {
    /// The page to go to for what was typed, or nil when it names no page. Spaces around
    /// the number are ignored, and a number past the end means the last page. Zero, a
    /// negative number, and anything that is not a whole number name no page.
    public static func page(from text: String, pageCount: Int) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pageCount > 0, !trimmed.isEmpty, trimmed.count <= 18,
              trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = Int(trimmed), number >= 1 else { return nil }
        return min(number, pageCount)
    }
}
