/// How many page thumbnails go across a view, and how wide each is. The thumbnails of a
/// row always fill it, so the blank space is the same at both sides and between them:
/// 24 points at each side and 24 between thumbnails.
public struct PDFContactSheetFit: Sendable, Equatable {
    public static let sideMargins = 48.0
    public static let spacing = 24.0
    public static let smallestThumbnail = 96.0
    /// A view this wide or wider never shows fewer than three across; a narrower one,
    /// such as an iPhone held upright, goes down to two.
    public static let widthForThreeAcross = 600.0

    public let columns: Int
    /// Rounded down, so a row's thumbnails never need more than the row has.
    public let thumbnailWidth: Double

    /// `width`: what the grid lays its thumbnails out in. `wanted`: the width asked for;
    /// the count across is the most that fit at that width, within the limits.
    public init(width: Double, wanted: Double) {
        let available = Self.available(width)
        let asked = wanted.isFinite ? max(1, wanted) : Self.smallestThumbnail
        let fitting = Int(min(1_000, (available + Self.spacing) / (asked + Self.spacing)))
        self.init(width: width, columns: fitting)
    }

    /// `columns` is brought within the fewest and the most the view takes.
    public init(width: Double, columns: Int) {
        let available = Self.available(width)
        let most = Self.mostColumns(width: width)
        let count = min(most, max(Self.fewestColumns(width: width), columns))
        self.columns = count
        thumbnailWidth = max(1, ((available - Double(count - 1) * Self.spacing) / Double(count)).rounded(.down))
    }

    /// Apply the gesture's cumulative scale to the fit from the start of the pinch.
    public func pinched(by scale: Double, in width: Double) -> Self {
        guard scale.isFinite, scale > 0, width.isFinite, width > 0 else { return self }
        let scale = min(3, max(0.4, scale))
        let across = (Self.available(width) + Self.spacing) / (thumbnailWidth * scale + Self.spacing)
        var count = Int(min(Double(Self.mostColumns(width: width)), across.rounded()))
        // Even on a narrow screen, a deliberate pinch can reach the adjacent count.
        if count == columns {
            if scale > 1.2 { count -= 1 }
            if scale < 0.83 { count += 1 }
        }
        return Self(width: width, columns: count)
    }

    /// The count at the smallest thumbnail, and at least one.
    public static func mostColumns(width: Double) -> Int {
        max(1, Int(min(1_000, (available(width) + spacing) / (smallestThumbnail + spacing))))
    }

    /// Three in a wide view, two in a narrow one, and never more than fit.
    public static func fewestColumns(width: Double) -> Int {
        min(mostColumns(width: width), width.isFinite && width >= widthForThreeAcross ? 3 : 2)
    }

    /// A width to ask for that gives `columns` across: midway between the thumbnail at
    /// that count and at one more, so a view a few points narrower or wider than the one
    /// measured, as a grid with a scroll bar is, gives the same count.
    public static func wanted(forColumns columns: Int, width: Double) -> Double {
        let fit = PDFContactSheetFit(width: width, columns: columns)
        let next = (available(width) - Double(fit.columns) * spacing) / Double(fit.columns + 1)
        return ((fit.thumbnailWidth + next) / 2).rounded(.down)
    }

    private static func available(_ width: Double) -> Double {
        width.isFinite ? max(1, width - sideMargins) : 1
    }
}
