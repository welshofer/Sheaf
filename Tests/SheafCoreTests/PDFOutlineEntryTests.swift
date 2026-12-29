import Testing
@testable import SheafCore

@Test func outlineEntryIndentsByDepthWithoutChangingTitle() {
    let top = PDFOutlineEntry(id: "0", title: "Introduction", depth: 0, pageNumber: 1)
    #expect(top.indentedTitle == "Introduction")
    let nested = PDFOutlineEntry(id: "0.1.0", title: "Methods", depth: 2, pageNumber: 12)
    #expect(nested.indentedTitle == "\u{2007}\u{2007}\u{2007}\u{2007}Methods")
    #expect(nested.title == "Methods" && nested.pageNumber == 12)
    let malformed = PDFOutlineEntry(id: "x", title: "Negative", depth: -3, pageNumber: 1)
    #expect(malformed.indentedTitle == "Negative")
}
