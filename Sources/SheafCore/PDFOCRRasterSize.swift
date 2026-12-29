/// Validated pixel dimensions for PDF OCR, bounded to a 2,000-pixel longest edge.
public struct PDFOCRRasterSize: Sendable, Equatable {
    public let width: Int
    public let height: Int

    public init?(width: Double, height: Double) {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let longestEdge = max(width, height)
        // Normalize first: multiplying by 2,000 / longestEdge can overflow for
        // subnormal page dimensions even though the final raster is small.
        let pixelWidth = max(1, (width / longestEdge) * 2_000)
        let pixelHeight = max(1, (height / longestEdge) * 2_000)
        guard pixelWidth.isFinite, pixelHeight.isFinite,
              (1...2_000).contains(pixelWidth), (1...2_000).contains(pixelHeight) else { return nil }
        self.width = Int(pixelWidth)
        self.height = Int(pixelHeight)
    }
}
