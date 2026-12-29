/// One heading from a PDF's embedded outline. Only immutable titles and local
/// page numbers cross from the document parse to the reader; PDFKit outline
/// nodes, actions, and destinations never escape the worker.
public struct PDFOutlineEntry: Sendable, Hashable, Identifiable {
    /// Position path in the outline tree ("0.2.1"), stable for one document.
    public let id: String
    public let title: String
    /// Zero for top-level headings.
    public let depth: Int
    /// One-based page number inside the same document.
    public let pageNumber: Int

    public init(id: String, title: String, depth: Int, pageNumber: Int) {
        self.id = id
        self.title = title
        self.depth = depth
        self.pageNumber = pageNumber
    }

    /// Menu rows cannot be padded on every platform; figure spaces keep nesting
    /// readable while leaving the stored title untouched.
    public var indentedTitle: String {
        String(repeating: "\u{2007}\u{2007}", count: max(0, depth)) + title
    }
}
