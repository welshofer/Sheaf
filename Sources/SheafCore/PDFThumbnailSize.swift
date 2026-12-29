/// Finite, bounded dimensions before conversion to integers or bitmap allocation.
public struct PDFThumbnailSize: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// The longest side, in pixels, of the largest thumbnail: a page shown two across on a large display.
    public static let largestDimension = 1440

    public init?(width: Double, height: Double, maximumDimension: Int) {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let limit = Double(min(max(maximumDimension, 144), Self.largestDimension))
        let longest = max(width, height)
        let w = max(1, (width / longest) * limit)
        let h = max(1, (height / longest) * limit)
        guard w.isFinite, h.isFinite, (1...limit).contains(w), (1...limit).contains(h) else { return nil }
        self.width = Int(w); self.height = Int(h)
    }
}
