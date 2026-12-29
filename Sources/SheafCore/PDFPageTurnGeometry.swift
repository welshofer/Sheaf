import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Page turns are safe when the entire displayed page/spread fits in the actual
/// canvas. A nominal Fit scale can exclude safe areas that the canvas includes.
public enum PDFPageTurnGeometry {
    public static func fits(viewport: CGRect, pageFrames: [CGRect]) -> Bool {
        guard valid(viewport), !pageFrames.isEmpty, pageFrames.allSatisfy(valid) else { return false }
        let spread = pageFrames.reduce(CGRect.null) { $0.union($1) }
        // PDFKit can round page edges to different display pixels.
        return viewport.insetBy(dx: -2, dy: -2).contains(spread)
    }

    private static func valid(_ rect: CGRect) -> Bool {
        rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite &&
            rect.width > 0 && rect.height > 0
    }
}

/// One step of Zoom In or Zoom Out from the menu.
public enum PDFZoomStep {
    public enum Change: Sendable { case larger, smaller }
    /// Each step is a quarter larger, or the same step back.
    public static let factor = 1.25

    /// The scale after one step, kept between `minimum` and `maximum`. Nil when the scale
    /// would not change, or when any of the values is not a usable scale: the command is
    /// then not offered.
    public static func scale(from current: Double, change: Change, minimum: Double, maximum: Double) -> Double? {
        guard current.isFinite, minimum.isFinite, maximum.isFinite, current > 0, minimum > 0, maximum >= minimum else { return nil }
        let wanted = change == .larger ? current * factor : current / factor
        let next = min(max(wanted, minimum), maximum)
        return abs(next - current) > 0.0001 ? next : nil
    }
}
