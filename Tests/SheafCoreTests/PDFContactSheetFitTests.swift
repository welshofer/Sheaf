import Testing
@testable import SheafCore

@Suite struct PDFContactSheetFitTests {
    @Test func aRowIsAlwaysFilled() {
        for width in stride(from: 200.0, through: 3_100, by: 37) {
            for wanted in stride(from: 40.0, through: 2_100, by: 53) {
                let fit = PDFContactSheetFit(width: width, wanted: wanted)
                let used = Double(fit.columns) * fit.thumbnailWidth + Double(fit.columns - 1) * 24 + 48
                #expect(used <= width && used > width - Double(fit.columns) - 0.001,
                        "\(fit.columns) across at \(fit.thumbnailWidth) leave blank space in \(width)")
            }
        }
    }

    @Test func aWideViewNeverShowsFewerThanThree() {
        #expect(PDFContactSheetFit(width: 1_000, wanted: 2_000).columns == 3)
        #expect(PDFContactSheetFit(width: 1_000, wanted: 2_000).thumbnailWidth == 301)
        #expect(PDFContactSheetFit(width: 3_008, wanted: 1_400).columns == 3)
        #expect(PDFContactSheetFit(width: 600, wanted: 500).columns == 3)
        #expect(PDFContactSheetFit(width: 1_000, columns: 1).columns == 3)
    }

    @Test func aNarrowViewGoesDownToTwo() {
        #expect(PDFContactSheetFit(width: 402, wanted: 500).columns == 2)
        #expect(PDFContactSheetFit(width: 402, wanted: 144).columns == 2)
        #expect(PDFContactSheetFit(width: 402, wanted: 96).columns == 3)
        #expect(PDFContactSheetFit(width: 200, wanted: 500).columns == 1)
    }

    @Test func theSmallestThumbnailSetsTheMostAcross() {
        #expect(PDFContactSheetFit.mostColumns(width: 1_000) == 8)
        #expect(PDFContactSheetFit(width: 1_000, wanted: 10).columns == 8)
        #expect(PDFContactSheetFit(width: 1_000, columns: 99).columns == 8)
        #expect(PDFContactSheetFit(width: 1_000, wanted: 10).thumbnailWidth >= 96)
    }

    @Test func aSinglePinchFitsEachColumnCountInBothDirections() {
        let width = 1_024.0
        let start = PDFContactSheetFit(width: width, columns: 5)
        for (scale, columns) in [(1.0, 5), (1.3, 4), (1.8, 3), (2.4, 3), (1.3, 4), (1.0, 5)] {
            let live = start.pinched(by: scale, in: width)
            #expect(live == PDFContactSheetFit(width: width, columns: columns))
            let saved = PDFContactSheetFit.wanted(forColumns: live.columns, width: width)
            #expect(PDFContactSheetFit(width: width, wanted: saved) == live)
        }
    }

    @Test func aPinchOnANarrowScreenCanStepOneColumnAndStopsAtEitherLimit() {
        let width = 402.0
        let two = PDFContactSheetFit(width: width, columns: 2)
        let three = PDFContactSheetFit(width: width, columns: 3)
        #expect(two.pinched(by: 0.81, in: width) == three)
        #expect(three.pinched(by: 1.21, in: width) == two)
        #expect(two.pinched(by: .greatestFiniteMagnitude, in: width) == two)
        #expect(three.pinched(by: .leastNonzeroMagnitude, in: width) == three)
        for scale in [0.0, -1, .nan, .infinity] {
            #expect(two.pinched(by: scale, in: width) == two)
        }
    }

    @Test func askingForACountsWidthGivesThatCount() {
        for width in [402.0, 744, 1_000, 1_366, 3_008] {
            for columns in PDFContactSheetFit.fewestColumns(width: width)...PDFContactSheetFit.mostColumns(width: width) {
                let fit = PDFContactSheetFit(width: width, columns: columns)
                #expect(PDFContactSheetFit(width: width, wanted: fit.thumbnailWidth) == fit)
            }
        }
    }

    @Test func theWidthSavedForACountGivesItInASlightlyDifferentView() {
        for width in [402.0, 744, 1_000, 1_366, 3_008] {
            for columns in PDFContactSheetFit.fewestColumns(width: width)...PDFContactSheetFit.mostColumns(width: width) {
                let wanted = PDFContactSheetFit.wanted(forColumns: columns, width: width)
                for difference in [-16.0, 0, 16] where PDFContactSheetFit.mostColumns(width: width + difference) >= columns {
                    #expect(PDFContactSheetFit(width: width + difference, wanted: wanted).columns == columns,
                            "\(columns) across in \(width) became another count in \(width + difference)")
                }
            }
        }
    }

    @Test func nonsenseSizesStillGiveAThumbnail() {
        for width in [0.0, -5, .infinity, .nan] {
            let fit = PDFContactSheetFit(width: width, wanted: .nan)
            #expect(fit.columns == 1 && fit.thumbnailWidth >= 1)
        }
    }
}
