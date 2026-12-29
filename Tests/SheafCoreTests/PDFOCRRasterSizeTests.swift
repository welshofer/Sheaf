import Testing
@testable import SheafCore

@Test func ocrRasterRejectsInvalidDimensions() {
    let invalid: [Double] = [0, -0.0, -1, .nan, .infinity, -.infinity]
    for dimension in invalid {
        #expect(PDFOCRRasterSize(width: dimension, height: 792) == nil)
        #expect(PDFOCRRasterSize(width: 612, height: dimension) == nil)
        #expect(PDFOCRRasterSize(width: dimension, height: dimension) == nil)
    }
}

@Test func ocrRasterPreservesOrdinaryPageAspectRatios() throws {
    let portrait = try #require(PDFOCRRasterSize(width: 612, height: 792))
    #expect(portrait.width == 1_545)
    #expect(portrait.height == 2_000)
    let landscape = try #require(PDFOCRRasterSize(width: 792, height: 612))
    #expect(landscape.width == 2_000)
    #expect(landscape.height == 1_545)
}

@Test func ocrRasterNormalizesSubnormalAndVeryLargePagesWithoutOverflow() throws {
    for edge in [Double.leastNonzeroMagnitude, .leastNormalMagnitude, 1, .greatestFiniteMagnitude] {
        let square = try #require(PDFOCRRasterSize(width: edge, height: edge))
        #expect(square.width == 2_000)
        #expect(square.height == 2_000)
    }
    let tiny = Double.leastNonzeroMagnitude
    let subnormal = try #require(PDFOCRRasterSize(width: tiny, height: tiny * 2))
    #expect(subnormal.width == 1_000)
    #expect(subnormal.height == 2_000)
    let enormous = try #require(PDFOCRRasterSize(width: .greatestFiniteMagnitude,
                                               height: Double.greatestFiniteMagnitude / 2))
    #expect(enormous.width == 2_000)
    #expect(enormous.height == 1_000)
}

@Test func ocrRasterKeepsExtremeAspectRatiosWithinAllocationBounds() throws {
    let small = Double.leastNonzeroMagnitude
    let large = Double.greatestFiniteMagnitude
    for (width, height) in [(small, large), (1, large), (small, 1)] {
        let portrait = try #require(PDFOCRRasterSize(width: width, height: height))
        #expect(portrait.width == 1)
        #expect(portrait.height == 2_000)
        let landscape = try #require(PDFOCRRasterSize(width: height, height: width))
        #expect(landscape.width == 2_000)
        #expect(landscape.height == 1)
    }
}
