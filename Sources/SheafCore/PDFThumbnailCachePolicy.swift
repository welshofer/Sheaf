/// Hard bounds for the reader's in-memory thumbnail cache, chosen once per device.
///
/// Thumbnail pixels cost `width × height × 4` bytes. A 720 px US Letter page
/// (556 × 720) is about 1.6 MB, which iPhone contact sheets request at 3× scale.
/// The cache is cleared on every memory warning and when the reader closes;
/// these limits decide how much a single reading session may retain until then.
public struct PDFThumbnailCachePolicy: Sendable, Equatable {
    /// Largest thumbnail the renderer produces (`PDFThumbnailSize.largestDimension` a side),
    /// asked for only when pages are shown two across.
    public static let largestThumbnailBytes = PDFThumbnailSize.largestDimension * PDFThumbnailSize.largestDimension * 4

    /// Maximum retained pixel bytes. Always at least one largest thumbnail.
    public let byteLimit: Int
    /// Maximum retained thumbnails, independent of their size.
    public let entryLimit: Int

    public init(byteLimit: Int, entryLimit: Int) {
        self.byteLimit = max(byteLimit, Self.largestThumbnailBytes)
        self.entryLimit = max(entryLimit, 1)
    }

    /// - Parameter physicalMemory: `ProcessInfo.processInfo.physicalMemory` in bytes.
    ///   For reference: recent iPhones report 6–12 GiB, iPads 8–16 GiB, Macs 8–128 GiB.
    public init(physicalMemory: UInt64) {
        // A contact sheet tile is 0.7 to 1.6 MB at the sizes usually shown, and 3.4 MB
        // when pages are two or three across on a wide display such as an unfolded
        // phone, where a screen shows about ten. The earlier limits held less than one
        // such screen, so every page scrolled back to was drawn again. These hold the
        // screen in view and one or two beside it; the cache is still cleared on every
        // memory warning and when the reader closes. None needs more than 64 MiB.
        let gibibyte: UInt64 = 1_024 * 1_024 * 1_024
        let mebibyte = 1_024 * 1_024
        switch physicalMemory {
        case ..<(5 * gibibyte): self.init(byteLimit: 24 * mebibyte, entryLimit: 48)
        case ..<(7 * gibibyte): self.init(byteLimit: 40 * mebibyte, entryLimit: 96)
        case ..<(12 * gibibyte): self.init(byteLimit: 56 * mebibyte, entryLimit: 128)
        default: self.init(byteLimit: 64 * mebibyte, entryLimit: 160)
        }
    }
}
