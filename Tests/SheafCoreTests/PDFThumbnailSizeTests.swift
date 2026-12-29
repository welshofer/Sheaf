import Testing
@testable import SheafCore

@Test func thumbnailSizeBoundsAdversarialGeometry() throws {
    for invalid: Double in [0, -1, .nan, .infinity, -.infinity] {
        #expect(PDFThumbnailSize(width: invalid, height: 792, maximumDimension: 360) == nil)
        #expect(PDFThumbnailSize(width: 612, height: invalid, maximumDimension: 360) == nil)
    }
    for edge: Double in [.leastNonzeroMagnitude, .leastNormalMagnitude, 1, .greatestFiniteMagnitude] {
        let size = try #require(PDFThumbnailSize(width: edge, height: edge, maximumDimension: 360))
        #expect(size.width == 360 && size.height == 360)
    }
    for limit in [Int.min, -1, 0, 144, 360, 720, 1440, Int.max] {
        let size = try #require(PDFThumbnailSize(width: .leastNonzeroMagnitude,
            height: .greatestFiniteMagnitude, maximumDimension: limit))
        #expect(size.width == 1 && size.height == min(max(limit, 144), 1440))
        #expect(size.width * size.height * 4 <= 1440 * 1440 * 4)
    }
    let ordinary = try #require(PDFThumbnailSize(width: 612, height: 792, maximumDimension: 360))
    #expect(ordinary.width == 278 && ordinary.height == 360)
}
