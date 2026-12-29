import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public enum ReaderPaletteCorner: String, CaseIterable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight

    public var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    public var isTop: Bool { self == .topLeft || self == .topRight }
    public var title: String {
        switch self {
        case .topLeft: "Top left"
        case .topRight: "Top right"
        case .bottomLeft: "Bottom left"
        case .bottomRight: "Bottom right"
        }
    }

    public func anchor(in rect: CGRect) -> CGPoint {
        CGPoint(x: isLeft ? rect.minX : rect.maxX, y: isTop ? rect.minY : rect.maxY)
    }

    public static func nearest(to point: CGPoint, in bounds: CGRect) -> Self {
        if point.x < bounds.midX { return point.y < bounds.midY ? .topLeft : .bottomLeft }
        return point.y < bounds.midY ? .topRight : .bottomRight
    }
}

/// Physical, local coordinates. Reserved frames already include the system's margins.
public enum ReaderPalettePlacement {
    /// A coherent fixed control group can use the largest clear local region.
    public static func largestAvailableArea(in bounds: CGRect, avoiding exclusions: [CGRect],
                                            minimumSize: CGSize = CGSize(width: 44, height: 44)) -> CGRect? {
        availableAreas(in: bounds, avoiding: exclusions)
            .filter { $0.width >= minimumSize.width && $0.height >= minimumSize.height }
            .sorted { lhs, rhs in
                let a = lhs.width * lhs.height, b = rhs.width * rhs.height
                if a != b { return a > b }
                return lhs.minY == rhs.minY ? lhs.minX < rhs.minX : lhs.minY < rhs.minY
            }.first
    }

    public static func availableArea(in bounds: CGRect, avoiding exclusions: [CGRect],
                                     corner: ReaderPaletteCorner,
                                     minimumSize: CGSize = CGSize(width: 48, height: 48)) -> CGRect {
        let areas = availableAreas(in: bounds, avoiding: exclusions)
        let anchor = corner.anchor(in: bounds)
        // Prefer room for the compact controls; fall back to an icon-sized safe area.
        let roomy = areas.filter { $0.width >= max(minimumSize.width, min(280, bounds.width)) && $0.height >= max(60, minimumSize.height) }
        let iconSized = areas.filter { $0.width >= minimumSize.width && $0.height >= minimumSize.height }
        let candidates = !roomy.isEmpty ? roomy : iconSized
        return candidates.min { lhs, rhs in
            let a = corner.anchor(in: lhs), b = corner.anchor(in: rhs)
            let da = hypot(a.x - anchor.x, a.y - anchor.y)
            let db = hypot(b.x - anchor.x, b.y - anchor.y)
            return da == db ? lhs.width * lhs.height > rhs.width * rhs.height : da < db
        } ?? .zero
    }

    /// Project a dragged control onto the closest space that can contain it whole.
    /// A fold can divide the viewport, so clamping to its outer edges is not enough.
    /// Nil means the current geometry cannot accommodate the control safely.
    public static func nearestSafeOrigin(to proposedOrigin: CGPoint, size: CGSize,
                                         in bounds: CGRect, avoiding exclusions: [CGRect]) -> CGPoint? {
        guard proposedOrigin.x.isFinite, proposedOrigin.y.isFinite,
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        return availableAreas(in: bounds, avoiding: exclusions)
            .filter { $0.width >= size.width && $0.height >= size.height }
            .map { area in
                CGPoint(x: min(max(proposedOrigin.x, area.minX), area.maxX - size.width),
                        y: min(max(proposedOrigin.y, area.minY), area.maxY - size.height))
            }
            .min { lhs, rhs in
                let leftDistance = hypot(lhs.x - proposedOrigin.x, lhs.y - proposedOrigin.y)
                let rightDistance = hypot(rhs.x - proposedOrigin.x, rhs.y - proposedOrigin.y)
                if leftDistance != rightDistance { return leftDistance < rightDistance }
                // Stable physical-coordinate ties, independent of exclusion order or RTL text.
                return lhs.y == rhs.y ? lhs.x < rhs.x : lhs.y < rhs.y
            }
    }

    public static func origin(size: CGSize, in area: CGRect, corner: ReaderPaletteCorner,
                              translation: CGSize = .zero) -> CGPoint {
        let maxX = max(area.minX, area.maxX - size.width)
        let maxY = max(area.minY, area.maxY - size.height)
        return CGPoint(x: min(maxX, max(area.minX, (corner.isLeft ? area.minX : maxX) + translation.width)),
                       y: min(maxY, max(area.minY, (corner.isTop ? area.minY : maxY) + translation.height)))
    }

    private static func valid(_ rect: CGRect) -> Bool {
        rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite && rect.height.isFinite &&
            rect.width > 0 && rect.height > 0
    }

    private static func availableAreas(in bounds: CGRect, avoiding exclusions: [CGRect]) -> [CGRect] {
        guard valid(bounds) else { return [] }
        var areas = [bounds]
        for exclusion in exclusions where valid(exclusion) {
            areas = areas.flatMap { area -> [CGRect] in
                let cut = area.intersection(exclusion)
                guard !cut.isNull, !cut.isEmpty else { return [area] }
                return [
                    CGRect(x: area.minX, y: area.minY, width: cut.minX - area.minX, height: area.height),
                    CGRect(x: cut.maxX, y: area.minY, width: area.maxX - cut.maxX, height: area.height),
                    CGRect(x: area.minX, y: area.minY, width: area.width, height: cut.minY - area.minY),
                    CGRect(x: area.minX, y: cut.maxY, width: area.width, height: area.maxY - cut.maxY)
                ].filter { valid($0) }
            }
        }
        return areas
    }
}
