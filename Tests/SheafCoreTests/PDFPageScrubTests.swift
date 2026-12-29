import Testing
@testable import SheafCore

struct PDFPageScrubTests {
    @Test func previewDoesNotChangeOriginAndReachesBothEnds() {
        var scrub = PDFPageScrub(page: 437, pageCount: 1_000)
        scrub.update(translation: 300, trackLength: 120, distanceFromTrack: 0)
        #expect(scrub.candidate == 1_000)
        #expect(scrub.startPage == 437)
        scrub.update(translation: -300, trackLength: 120, distanceFromTrack: 0)
        #expect(scrub.candidate == 1)
        scrub.update(translation: 0, trackLength: 120, distanceFromTrack: 0)
        #expect(scrub.candidate == 437)
    }

    @Test func pullingAwayCancelsAndReturningResumes() {
        var scrub = PDFPageScrub(page: 4, pageCount: 43)
        scrub.update(translation: 40, trackLength: 168, distanceFromTrack: 120)
        #expect(scrub.candidate == nil)
        scrub.update(translation: 40, trackLength: 168, distanceFromTrack: 0)
        #expect(scrub.candidate == 14)
        scrub.update(translation: .nan, trackLength: 168, distanceFromTrack: 0)
        #expect(scrub.candidate == nil)
        scrub.update(translation: 1, trackLength: 0, distanceFromTrack: 0)
        #expect(scrub.candidate == nil)
    }

    @Test func smallDocumentsAndMovingWindowStayInBounds() {
        var scrub = PDFPageScrub(page: 0, pageCount: 1)
        scrub.update(translation: 5_000, trackLength: 120, distanceFromTrack: 0)
        #expect(scrub.candidate == 1)
        #expect(PDFPageScrub.visiblePages(around: 1, pageCount: 0).isEmpty)
        #expect(PDFPageScrub.visiblePages(around: 1, pageCount: 2) == [1, 2])
        #expect(PDFPageScrub.visiblePages(around: 1, pageCount: 1_000) == [1, 2, 3, 4, 5])
        #expect(PDFPageScrub.visiblePages(around: 500, pageCount: 1_000) == [498, 499, 500, 501, 502])
        #expect(PDFPageScrub.visiblePages(around: 1_000, pageCount: 1_000) == [996, 997, 998, 999, 1_000])
    }

    @Test func typedPageNumbersAreTrimmedAndClampedAndOthersNameNoPage() {
        #expect(PDFPageEntry.page(from: " 7 ", pageCount: 12) == 7)
        #expect(PDFPageEntry.page(from: "1", pageCount: 12) == 1)
        #expect(PDFPageEntry.page(from: "12", pageCount: 12) == 12)
        #expect(PDFPageEntry.page(from: "40", pageCount: 12) == 12)
        #expect(PDFPageEntry.page(from: "999999999999999999", pageCount: 12) == 12)
        for text in ["", "  ", "0", "-3", "+3", "seven", "3.5", "7a", "9999999999999999999999"] {
            #expect(PDFPageEntry.page(from: text, pageCount: 12) == nil)
        }
        #expect(PDFPageEntry.page(from: "1", pageCount: 0) == nil)
    }
}
