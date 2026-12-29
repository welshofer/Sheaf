import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import SheafCore

@Test func fullHeightDuoPDFRemainsPageable() {
    // Measured in the failing reader: scale 0.82491, reported Fit 0.75339.
    // Safe-area insets (24 top + 34 bottom) account for the difference, while
    // the displayed page really fits. The former 2% scale gate rejected it.
    let canvas = CGRect(x: 0, y: 0, width: 867, height: 669)
    let page = CGRect(x: 181.0783, y: 7.8366, width: 504.8434, height: 653.3268)
    #expect(PDFPageTurnGeometry.fits(viewport: canvas, pageFrames: [page]))
    #expect(!PDFPageTurnGeometry.fits(viewport: canvas.insetBy(dx: 0, dy: 29), pageFrames: [page]))
}

@Test func zoomedAndPannedPagesKeepTheirPanGesture() {
    let canvas = CGRect(x: 0, y: 0, width: 867, height: 669)
    for page in [
        CGRect(x: 130, y: -60, width: 606, height: 784), // zoomed vertically
        CGRect(x: -30, y: 30, width: 927, height: 600), // zoomed horizontally
        CGRect(x: 181, y: -20, width: 505, height: 653) // partially off-screen
    ] {
        #expect(!PDFPageTurnGeometry.fits(viewport: canvas, pageFrames: [page]))
    }
}

@Test func pageTurnsCheckTheWholeSpread() {
    let canvas = CGRect(x: 0, y: 0, width: 867, height: 669)
    let left = CGRect(x: 10, y: 10, width: 410, height: 649)
    let right = CGRect(x: 430, y: 10, width: 410, height: 649)
    #expect(PDFPageTurnGeometry.fits(viewport: canvas, pageFrames: [left, right]))
    #expect(!PDFPageTurnGeometry.fits(viewport: canvas, pageFrames: [left, right.offsetBy(dx: 60, dy: 0)]))
}

@Test func resizeReevaluatesPageGeometryWithoutResettingZoom() {
    let landscape = CGRect(x: 0, y: 0, width: 867, height: 669)
    let portrait = CGRect(x: 0, y: 0, width: 466, height: 678)
    let oldPage = CGRect(x: 181, y: 8, width: 505, height: 653)
    let fittedPortrait = CGRect(x: 8, y: 48, width: 450, height: 582)
    #expect(PDFPageTurnGeometry.fits(viewport: landscape, pageFrames: [oldPage]))
    #expect(!PDFPageTurnGeometry.fits(viewport: portrait, pageFrames: [oldPage]))
    #expect(PDFPageTurnGeometry.fits(viewport: portrait, pageFrames: [fittedPortrait]))
}

@Test func pageTurnGeometryRejectsUnlaidOutAndInvalidPages() {
    let canvas = CGRect(x: 0, y: 0, width: 867, height: 669)
    #expect(!PDFPageTurnGeometry.fits(viewport: .zero, pageFrames: [canvas]))
    #expect(!PDFPageTurnGeometry.fits(viewport: canvas, pageFrames: []))
    for invalid in [CGRect.zero, .null, .infinite, CGRect(x: CGFloat.nan, y: 0, width: 20, height: 20)] {
        #expect(!PDFPageTurnGeometry.fits(viewport: canvas, pageFrames: [invalid]))
    }
    #expect(PDFPageTurnGeometry.fits(viewport: canvas, pageFrames: [canvas.insetBy(dx: -0.5, dy: -0.5)]))

}

@Test func zoomStepsAreAQuarterAndStayWithinTheLimits() {
    #expect(PDFZoomStep.scale(from: 1, change: .larger, minimum: 1, maximum: 10) == 1.25)
    #expect(PDFZoomStep.scale(from: 1.25, change: .smaller, minimum: 1, maximum: 10) == 1)
    // At the fit there is nothing smaller, and at the largest nothing larger.
    #expect(PDFZoomStep.scale(from: 1, change: .smaller, minimum: 1, maximum: 10) == nil)
    #expect(PDFZoomStep.scale(from: 10, change: .larger, minimum: 1, maximum: 10) == nil)
    // A step that would pass a limit stops at it.
    #expect(PDFZoomStep.scale(from: 1.1, change: .smaller, minimum: 1, maximum: 10) == 1)
    #expect(PDFZoomStep.scale(from: 9, change: .larger, minimum: 1, maximum: 10) == 10)
    for bad in [Double.nan, .infinity, 0, -1] {
        #expect(PDFZoomStep.scale(from: bad, change: .larger, minimum: 1, maximum: 10) == nil)
        #expect(PDFZoomStep.scale(from: 1, change: .larger, minimum: bad, maximum: 10) == nil)
    }
    #expect(PDFZoomStep.scale(from: 1, change: .larger, minimum: 2, maximum: 1) == nil)
}
