import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import SheafCore

@Test func scanProgressUsesClearSpaceForBothFoldAxesAndCameraOcclusions() throws {
    let bounds = CGRect(x: 16, y: 16, width: 700, height: 400)
    for fold in [CGRect(x: 340, y: 0, width: 40, height: 500), CGRect(x: 0, y: 190, width: 800, height: 40)] {
        let camera = CGRect(x: 0, y: 0, width: 80, height: 80)
        let area = try #require(ReaderPalettePlacement.largestAvailableArea(in: bounds, avoiding: [fold, camera]))
        #expect(bounds.contains(area))
        #expect(!area.intersects(fold))
        #expect(!area.intersects(camera))
        #expect(area.width >= 44 && area.height >= 44)
        #expect(ReaderPalettePlacement.largestAvailableArea(in: bounds, avoiding: [camera, fold]) == area)
    }
    #expect(ReaderPalettePlacement.largestAvailableArea(in: bounds, avoiding: []) == bounds)
    #expect(ReaderPalettePlacement.largestAvailableArea(in: bounds, avoiding: [bounds]) == nil)
    #expect(ReaderPalettePlacement.largestAvailableArea(in: CGRect(x: 0, y: 0, width: 300, height: 43), avoiding: []) == nil)
}

@Test func readerPaletteFitsEveryCornerAcrossResizing() {
    for size in [CGSize(width: 1024, height: 680), CGSize(width: 320, height: 600), CGSize(width: 720, height: 280)] {
        let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 12, dy: 12)
        for corner in ReaderPaletteCorner.allCases {
            let area = ReaderPalettePlacement.availableArea(in: bounds, avoiding: [], corner: corner)
            #expect(area == bounds)
            let palette = CGSize(width: min(780, area.width), height: min(156, area.height))
            let origin = ReaderPalettePlacement.origin(size: palette, in: area, corner: corner)
            #expect(bounds.contains(CGRect(origin: origin, size: palette)))
            #expect(ReaderPaletteCorner.nearest(to: corner.anchor(in: bounds), in: bounds) == corner)
        }
    }
}

@Test func readerPaletteAvoidsFoldCameraAndSidebarWithoutSplittingControls() {
    let bounds = CGRect(x: 12, y: 12, width: 1000, height: 680)
    for exclusions in [
        [CGRect(x: 490, y: 0, width: 40, height: 704)],
        [CGRect(x: 0, y: 320, width: 1024, height: 40)],
        [CGRect(x: 0, y: 0, width: 64, height: 64), CGRect(x: 920, y: 0, width: 104, height: 90)]
    ] {
        for corner in ReaderPaletteCorner.allCases {
            let area = ReaderPalettePlacement.availableArea(in: bounds, avoiding: exclusions, corner: corner)
            #expect(area.width >= 280)
            #expect(area.height >= 60)
            #expect(bounds.contains(area))
            for exclusion in exclusions { #expect(!area.intersects(exclusion)) }
        }
    }
}

@Test func readerPaletteClampsDraggingAndIgnoresOffscreenRegions() {
    let bounds = CGRect(x: 12, y: 12, width: 320, height: 200)
    #expect(ReaderPalettePlacement.availableArea(in: bounds, avoiding: [CGRect(x: 500, y: 0, width: 40, height: 100)], corner: .topRight) == bounds)
    let size = CGSize(width: 100, height: 48)
    let origin = ReaderPalettePlacement.origin(size: size, in: bounds, corner: .topRight,
        translation: CGSize(width: -1000, height: 1000))
    #expect(origin == CGPoint(x: bounds.minX, y: bounds.maxY - size.height))
    #expect(ReaderPalettePlacement.availableArea(in: .zero, avoiding: [], corner: .topRight) == .zero)
    #expect(ReaderPalettePlacement.availableArea(in: bounds, avoiding: [bounds], corner: .topRight) == .zero)
}

@Test func readerPaletteRequestsASheetRatherThanClippingIntoAnIconSizedRegion() {
    let bounds = CGRect(x: 0, y: 0, width: 300, height: 200)
    let fold = CGRect(x: 140, y: 0, width: 20, height: 200)
    let iconArea = ReaderPalettePlacement.availableArea(in: bounds, avoiding: [fold], corner: .topRight)
    #expect(iconArea.width == 140)
    let expandedArea = ReaderPalettePlacement.availableArea(in: bounds, avoiding: [fold], corner: .topRight,
        minimumSize: CGSize(width: 300, height: 60))
    #expect(expandedArea.isEmpty)
    // A narrow unoccluded phone still has room for vertically wrapped controls.
    #expect(!ReaderPalettePlacement.availableArea(in: bounds, avoiding: [], corner: .topRight,
        minimumSize: CGSize(width: 300, height: 60)).isEmpty)
}

@Test func readerPaletteDragStaysWholeOnEitherSideOfAFold() throws {
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
    let size = CGSize(width: 300, height: 60)
    let verticalFold = CGRect(x: 490, y: 0, width: 40, height: 700)
    #expect(ReaderPalettePlacement.nearestSafeOrigin(to: CGPoint(x: 470, y: 200), size: size,
        in: bounds, avoiding: [verticalFold]) == CGPoint(x: 530, y: 200))
    #expect(ReaderPalettePlacement.nearestSafeOrigin(to: CGPoint(x: 350, y: 200), size: size,
        in: bounds, avoiding: [verticalFold]) == CGPoint(x: 190, y: 200))

    let horizontalFold = CGRect(x: 0, y: 320, width: 1000, height: 40)
    #expect(ReaderPalettePlacement.nearestSafeOrigin(to: CGPoint(x: 150, y: 280), size: size,
        in: bounds, avoiding: [horizontalFold]) == CGPoint(x: 150, y: 260))
    // Sample a drag across the whole viewport, including outside its edges. The
    // controls may switch sides of a fold, but never straddle its reserved area.
    for fold in [verticalFold, horizontalFold] {
        for x in stride(from: -100, through: 1100, by: 25) {
            for y in stride(from: -100, through: 800, by: 25) {
                let origin = try #require(ReaderPalettePlacement.nearestSafeOrigin(
                    to: CGPoint(x: x, y: y), size: size, in: bounds, avoiding: [fold]))
                let frame = CGRect(origin: origin, size: size)
                #expect(bounds.contains(frame))
                #expect(!frame.intersects(fold))
            }
        }
    }
}

@Test func readerPaletteDragAvoidsCameraAndReturnControlInLocalCoordinates() throws {
    let bounds = CGRect(x: 12, y: 18, width: 400, height: 300)
    let size = CGSize(width: 160, height: 60)
    let returnControl = CGRect(x: 4, y: 10, width: 60, height: 60)
    let camera = CGRect(x: 342, y: 0, width: 90, height: 110)
    let proposed = CGPoint(x: 252, y: 28)
    let origin = try #require(ReaderPalettePlacement.nearestSafeOrigin(to: proposed, size: size,
        in: bounds, avoiding: [returnControl, camera]))
    #expect(origin == CGPoint(x: 182, y: 28))
    let frame = CGRect(origin: origin, size: size)
    #expect(bounds.contains(frame))
    #expect(!frame.intersects(returnControl))
    #expect(!frame.intersects(camera))
    #expect(ReaderPalettePlacement.nearestSafeOrigin(to: proposed, size: size,
        in: bounds, avoiding: [camera, returnControl]) == origin)

    // Physical coordinates are mirrored by the caller, not by text direction.
    func mirrored(_ rect: CGRect) -> CGRect {
        CGRect(x: bounds.minX + bounds.maxX - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
    }
    let mirroredOrigin = try #require(ReaderPalettePlacement.nearestSafeOrigin(
        to: mirrored(CGRect(origin: proposed, size: size)).origin, size: size,
        in: bounds, avoiding: [mirrored(returnControl), mirrored(camera)]))
    #expect(CGRect(origin: mirroredOrigin, size: size) == mirrored(frame))
}

@Test func readerPaletteDragReprojectsWhenViewportOrReservedRegionsChange() {
    let size = CGSize(width: 300, height: 60)
    let oldPosition = CGPoint(x: 680, y: 500)
    let narrowBounds = CGRect(x: 12, y: 12, width: 340, height: 540)
    let camera = CGRect(x: 0, y: 490, width: 364, height: 80)
    #expect(ReaderPalettePlacement.nearestSafeOrigin(to: oldPosition, size: size,
        in: narrowBounds, avoiding: [camera]) == CGPoint(x: 52, y: 430))
    #expect(ReaderPalettePlacement.nearestSafeOrigin(to: oldPosition, size: size,
        in: narrowBounds, avoiding: [CGRect(x: 500, y: 0, width: 40, height: 100)]) == CGPoint(x: 52, y: 492))
    #expect(ReaderPalettePlacement.nearestSafeOrigin(to: oldPosition, size: size,
        in: narrowBounds, avoiding: [narrowBounds]) == nil)
    #expect(ReaderPalettePlacement.nearestSafeOrigin(to: oldPosition, size: CGSize(width: 400, height: 60),
        in: narrowBounds, avoiding: []) == nil)
    #expect(ReaderPalettePlacement.nearestSafeOrigin(to: CGPoint(x: CGFloat.nan, y: 0), size: size,
        in: narrowBounds, avoiding: []) == nil)
}
