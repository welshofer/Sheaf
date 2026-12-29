import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import Darwin
import SheafCore

/// One scan, one serial writer. UIKit stays with the camera delegate; only a
/// bounded, encoded page crosses into this actor. PDF/image objects stay here.
actor ScanPDFWriter {
    static let maximumPageBytes = 100 * 1_048_576
    static let maximumPixels = 40_000_000
    static let maximumDimension = 16_384

    struct PreparedPDF: Sendable {
        let url: URL
        let sha256: String
        let byteCount: Int64
        let pageCount: Int
    }
    /// Keep the temporary owner and the exact completed PDF together while the
    /// scanner is open. Retrying publication never asks VisionKit for pages again.
    struct FinishedScan: Sendable {
        let pdf: PreparedPDF
        let writer: ScanPDFWriter

        @MainActor func publish(_ save: @MainActor (URL) async -> String?) async -> String? {
            if let failure = await save(pdf.url) { return failure }
            await writer.discard()
            return nil
        }
    }

    enum Checkpoint: Sendable { case beforePage, afterPage, beforeFinish }
    enum WriteError: LocalizedError {
        case invalidPage, incomplete, writeFailed, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalidPage: "A scanned page could not be read at its original resolution. Please scan it again."
            case .incomplete: "The scan is incomplete. Please try again."
            case .writeFailed: "The scan could not be saved. Please try again."
            case .tooLarge: "The scan exceeds the 1 GB PDF limit. Save fewer pages at a time."
            }
        }
    }
    private final class TemporaryPDF: Sendable {
        let folder: URL
        let url: URL
        init(root: URL) {
            folder = root.appendingPathComponent("GatherScan-" + UUID().uuidString, isDirectory: true)
            let name = "Scan " + Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash)) + ".pdf"
            url = folder.appendingPathComponent(name)
        }
        deinit { try? FileManager.default.removeItem(at: folder) }
    }
    /// Called synchronously only by this actor's CGContext. Never shared with
    /// the camera or another executor; callbacks retain it until PDF close.
    private final class Output {
        let handle: FileHandle
        let maximumBytes: Int64
        var bytes: Int64 = 0
        var hash = SHA256()
        var failure: Error?
        init(url: URL, maximumBytes: Int64) throws {
            self.maximumBytes = maximumBytes
            let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }
        func write(_ buffer: UnsafeRawPointer, count: Int) -> Int {
            guard failure == nil else { return 0 }
            do {
                try Task.checkCancellation()
                guard count >= 0, Int64(count) <= maximumBytes - bytes else { throw WriteError.tooLarge }
                let data = Data(bytes: buffer, count: count)
                try handle.write(contentsOf: data)
                hash.update(data: data); bytes += Int64(count)
                return count
            } catch { failure = error; return 0 }
        }
    }
    private let temporaryRoot: URL
    private let maximumOutputBytes: Int64
    private let checkpoint: @Sendable (Checkpoint) throws -> Void
    private var owner: TemporaryPDF?
    private var output: Output?
    private var context: CGContext?
    private var expectedPages = 0
    private var writtenPages = 0

    init(temporaryRoot: URL = FileManager.default.temporaryDirectory,
         maximumOutputBytes: Int64 = DocumentLimits.maximumPDFBytes,
         checkpoint: @escaping @Sendable (Checkpoint) throws -> Void = { _ in }) {
        self.temporaryRoot = temporaryRoot
        self.maximumOutputBytes = min(max(1, maximumOutputBytes), DocumentLimits.maximumPDFBytes)
        self.checkpoint = checkpoint
    }

    func begin(pageCount: Int) throws {
        do {
            try Task.checkCancellation()
            guard owner == nil, pageCount > 0 else { throw WriteError.incomplete }
            let owner = TemporaryPDF(root: temporaryRoot)
            self.owner = owner
            try FileManager.default.createDirectory(at: owner.folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let output = try Output(url: owner.url, maximumBytes: maximumOutputBytes)
            self.output = output
            var callbacks = CGDataConsumerCallbacks(putBytes: { info, buffer, count in
                guard let info else { return 0 }
                return Unmanaged<Output>.fromOpaque(info).takeUnretainedValue().write(buffer, count: count)
            }, releaseConsumer: { info in
                if let info { Unmanaged<Output>.fromOpaque(info).release() }
            })
            let retained = Unmanaged.passRetained(output).toOpaque()
            guard let consumer = CGDataConsumer(info: retained, cbks: &callbacks) else {
                Unmanaged<Output>.fromOpaque(retained).release()
                throw WriteError.writeFailed
            }
            guard let context = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw WriteError.writeFailed }
            self.context = context
            expectedPages = pageCount; writtenPages = 0
            try checkOutput()
        } catch { discard(); throw error }
    }

    func append(encodedPage: Data) throws {
        do {
            try Task.checkCancellation()
            guard let context, writtenPages < expectedPages, !encodedPage.isEmpty,
                  encodedPage.count <= Self.maximumPageBytes else { throw WriteError.invalidPage }
            try checkpoint(.beforePage)
            try Task.checkCancellation()
            try autoreleasepool {
                guard let source = CGImageSourceCreateWithData(encodedPage as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                      CGImageSourceGetCount(source) == 1,
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                      width > 0, height > 0, width <= Self.maximumDimension, height <= Self.maximumDimension,
                      width <= Self.maximumPixels / height else { throw WriteError.invalidPage }
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(width, height), kCGImageSourceShouldCache: false]
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw WriteError.invalidPage }
                try Task.checkCancellation()
                // A JPEG page the right way up may keep its own data (see `smallerEncoding`).
                // A page its orientation turns or mirrors is drawn decoded, as before.
                var page = image
                if (CGImageSourceGetType(source) as String?) == UTType.jpeg.identifier,
                   ((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1 {
                    page = try Self.smallerEncoding(of: image, jpeg: encodedPage)
                }
                try Task.checkCancellation()
                Self.drawPage(page, in: context)
            }
            try checkOutput()
            writtenPages += 1
            try checkpoint(.afterPage)
            try Task.checkCancellation()
        } catch { discard(); throw error }
    }

    /// Draws the image as one page of its pixel size, in points.
    private static func drawPage(_ image: CGImage, in context: CGContext) {
        var box = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let boxData = withUnsafeBytes(of: &box) { Data($0) }
        context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
        context.draw(image, in: box)
        context.endPDFPage()
    }

    /// Of a decoded page and the same page as JPEG data, the image that makes the smaller
    /// PDF. Quartz embeds an image made from JPEG data unchanged and stores a decoded image
    /// losslessly. A camera scan or a photo is usually smaller as JPEG; a clean page with
    /// large even areas is smaller lossless. Each is measured by drawing it alone into a
    /// PDF that is counted, not kept. The decoded image is kept if the JPEG data cannot be
    /// read or is another size, or a PDF cannot be made.
    private static func smallerEncoding(of decoded: CGImage, jpeg: Data) throws -> CGImage {
        guard let provider = CGDataProvider(data: jpeg as CFData),
              let embedded = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true,
                                     intent: .defaultIntent),
              embedded.width == decoded.width, embedded.height == decoded.height,
              let embeddedBytes = pdfBytes(drawing: embedded) else { return decoded }
        try Task.checkCancellation()
        guard let decodedBytes = pdfBytes(drawing: decoded) else { return decoded }
        return embeddedBytes < decodedBytes ? embedded : decoded
    }

    /// Counts the bytes Quartz writes for a PDF that is measured and not kept.
    private final class ByteCount {
        var bytes: Int64 = 0
    }
    /// The size of a PDF whose one page draws only this image, or nil if it cannot be made.
    private static func pdfBytes(drawing image: CGImage) -> Int64? {
        var callbacks = CGDataConsumerCallbacks(putBytes: { info, _, count in
            guard let info else { return 0 }
            Unmanaged<ByteCount>.fromOpaque(info).takeUnretainedValue().bytes += Int64(count)
            return count
        }, releaseConsumer: { info in
            if let info { Unmanaged<ByteCount>.fromOpaque(info).release() }
        })
        let counted = ByteCount()
        let retained = Unmanaged.passRetained(counted).toOpaque()
        guard let consumer = CGDataConsumer(info: retained, cbks: &callbacks) else {
            Unmanaged<ByteCount>.fromOpaque(retained).release()
            return nil
        }
        guard let context = CGContext(consumer: consumer, mediaBox: nil, nil) else { return nil }
        drawPage(image, in: context)
        context.closePDF()
        return counted.bytes
    }

    /// The image as JPEG data at quality 1.0, the quality the scanner saves its pages at,
    /// or nil if it cannot be encoded.
    private static func jpegData(of image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Limits for one shared photo or screenshot. Unlike a scanned page, a shared
    /// image is drawn downsampled, so these bound what is opened, not what is kept.
    static let maximumSharedImagePixels = 100_000_000
    static let maximumSharedImageDimension = 32_768
    static let sharedImageLongestSide = 4_096
    /// A very long or very wide image, such as a stitched screenshot or a
    /// panorama, keeps about this many pixels instead, so its short side stays
    /// readable. An ordinary photo never reaches it and is bound by its longest side.
    static let sharedElongatedImagePixels = 4_096 * 2_048
    /// Limits for one shared file as a whole. Only a TIFF brings more than one
    /// page, and its pages are decoded and drawn one after another, so the
    /// limits above do not bound the work one file asks for. The output limit
    /// does not either: a blank page adds almost nothing to the PDF, so
    /// thousands of them would all be decoded before it was reached.
    /// 300 pages allows a long fax or scanned document and still leaves each
    /// page about 3.5 MB under the 1 GB output limit. The pixel limit lets every
    /// one of those pages hold ten million pixels, which a letter or A4 page
    /// scanned at 300 dpi stays under; it is also 30 images of the largest size
    /// above, or 75 pages as large as a scanned page may be (`maximumPixels`).
    static let maximumSharedImagePages = 300
    static let maximumSharedImageFilePixels = maximumSharedImagePages * 10_000_000
    /// The longest side, in pixels, a TIFF's second image may have and still be taken
    /// for a photo's thumbnail (see `sharedTIFFPageCount`). The Exif standard's
    /// thumbnail is 160x120.
    static let sharedTIFFThumbnailLongestSide = 256

    /// How many pages a shared TIFF becomes: one for each of its images, with one
    /// exception. A photo saved as an uncompressed TIFF the way the Exif standard
    /// lays it out keeps its small thumbnail in a second image directory, and
    /// ImageIO reports that as a second image. It is one picture, so it is one
    /// page. A file is taken for such a photo only when it holds exactly two
    /// images, the first carries Exif data, and the second is at most
    /// `sharedTIFFThumbnailLongestSide` pixels on its longest side and both
    /// narrower and shorter than the first. Any other file, such as a two-page
    /// fax, keeps every page.
    static func sharedTIFFPageCount(_ source: CGImageSource) -> Int {
        let count = CGImageSourceGetCount(source)
        guard count == 2,
              let photo = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              photo[kCGImagePropertyExifDictionary] != nil,
              let thumbnail = CGImageSourceCopyPropertiesAtIndex(source, 1, nil) as? [CFString: Any],
              let width = (photo[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (photo[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              let thumbnailWidth = (thumbnail[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let thumbnailHeight = (thumbnail[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              max(thumbnailWidth, thumbnailHeight) <= sharedTIFFThumbnailLongestSide,
              thumbnailWidth < width, thumbnailHeight < height else { return count }
        return 1
    }

    /// The longest side, in pixels, at which a shared image of this size is drawn.
    static func sharedImageDrawnSide(width: Int, height: Int) -> Int {
        let longest = max(width, height)
        let scale = (Double(sharedElongatedImagePixels) / (Double(width) * Double(height))).squareRoot()
        let byArea = Int((Double(longest) * scale).rounded(.down))
        return min(longest, maximumDimension, max(sharedImageLongestSide, byArea))
    }

    enum SharedImageError: LocalizedError {
        case unreadable, tooLarge
        var errorDescription: String? {
            switch self {
            case .unreadable: "The shared image could not be read."
            case .tooLarge: "The shared image is too large to turn into a PDF."
            }
        }
    }

    /// Turns one shared image file into a verified temporary PDF. A multi-page
    /// TIFF, such as a faxed or scanned document, becomes one page per TIFF page,
    /// except that a TIFF photo's small Exif thumbnail, which ImageIO reports as
    /// a second image, is not a page (see `sharedTIFFPageCount`);
    /// any other file with several images, such as an animated GIF or a HEIC
    /// sequence, keeps only its first image. Every page's pixel size is read
    /// from the image's properties without decoding it, and if any page cannot
    /// be read or is over the limits, or the file has more pages or more pixels
    /// in all than one file may (`maximumSharedImagePages`,
    /// `maximumSharedImageFilePixels`), the whole file is refused before anything
    /// is written. Each page is drawn with its orientation applied and its
    /// longest side at most `sharedImageLongestSide` pixels, or more for a very
    /// long or wide image (see `sharedImageDrawnSide`). A JPEG or HEIC photo
    /// is then stored as JPEG data when that makes the smaller PDF (see
    /// `smallerEncoding`); other images are drawn losslessly. A PDF over the 1 GB
    /// output limit is refused as `SharedImageError.tooLarge`. The caller keeps
    /// this writer alive until its durable import has finished, because
    /// releasing it removes the PDF.
    func preparePDF(fromSharedImage file: URL) throws -> PreparedPDF {
        try Task.checkCancellation()
        guard owner == nil else { throw WriteError.incomplete }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { throw SharedImageError.unreadable }
        let type = CGImageSourceGetType(source) as String?
        let isTIFF = type == UTType.tiff.identifier
        let pageCount = isTIFF ? Self.sharedTIFFPageCount(source) : 1
        guard pageCount <= Self.maximumSharedImagePages else { throw SharedImageError.tooLarge }
        var drawnSides: [Int] = []
        drawnSides.reserveCapacity(pageCount)
        var pixelsLeft = Self.maximumSharedImageFilePixels
        var transparent = false
        for index in 0..<pageCount {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                  width > 0, height > 0 else { throw SharedImageError.unreadable }
            guard width <= Self.maximumSharedImageDimension, height <= Self.maximumSharedImageDimension,
                  width <= Self.maximumSharedImagePixels / height,
                  width * height <= pixelsLeft else { throw SharedImageError.tooLarge }
            pixelsLeft -= width * height
            drawnSides.append(Self.sharedImageDrawnSide(width: width, height: height))
            transparent = transparent || (properties[kCGImagePropertyHasAlpha] as? Bool) == true
        }
        // A JPEG or HEIC photo has already lost detail to its compression, so after it is
        // downsampled and turned it may be stored as JPEG data. Other images, and a photo
        // with transparency, which JPEG cannot hold, are drawn losslessly.
        let photo = !transparent && (type == UTType.jpeg.identifier || type == UTType.heic.identifier)
        do {
            try begin(pageCount: pageCount)
            do {
                guard let context else { throw WriteError.incomplete }
                for (index, drawnSide) in drawnSides.enumerated() {
                    try checkpoint(.beforePage)
                    try Task.checkCancellation()
                    try autoreleasepool {
                        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: drawnSide,
                            kCGImageSourceShouldCache: false]
                        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
                            throw SharedImageError.unreadable
                        }
                        try Task.checkCancellation()
                        var page = image
                        if photo, let jpeg = Self.jpegData(of: image) {
                            try Task.checkCancellation()
                            page = try Self.smallerEncoding(of: image, jpeg: jpeg)
                        }
                        try Task.checkCancellation()
                        Self.drawPage(page, in: context)
                    }
                    try checkOutput()
                    writtenPages += 1
                    try checkpoint(.afterPage)
                }
            } catch { discard(); throw error }
            return try finish()
        } catch WriteError.tooLarge {
            throw SharedImageError.tooLarge
        }
    }

    /// Produces a verified temporary PDF, not a successful library capture.
    /// The caller keeps this writer alive until its durable import has finished.
    func finish() throws -> PreparedPDF {
        do {
            try Task.checkCancellation()
            guard let context, let output, let owner, writtenPages == expectedPages else { throw WriteError.incomplete }
            try checkpoint(.beforeFinish)
            try Task.checkCancellation()
            context.closePDF(); self.context = nil
            try checkOutput()
            try output.handle.synchronize()
            try output.handle.close()
            guard let pdf = CGPDFDocument(owner.url as CFURL), pdf.numberOfPages == expectedPages else { throw WriteError.writeFailed }
            try Task.checkCancellation()
            return PreparedPDF(url: owner.url, sha256: output.hash.finalize().map { String(format: "%02x", $0) }.joined(),
                               byteCount: output.bytes, pageCount: writtenPages)
        } catch { discard(); throw error }
    }

    /// Always callable, including from a cancelled task and after publication.
    func discard() {
        context?.closePDF(); context = nil
        try? output?.handle.close(); output = nil
        owner = nil
        expectedPages = 0; writtenPages = 0
    }
    private func checkOutput() throws {
        if let error = output?.failure { throw error }
    }
}

extension ScanPDFWriter {
    /// How a scan's save asks the system for time to finish in the background. `begin` asks
    /// for it, keeping `expired` to call on the main actor if the time runs out first, and
    /// returns what `end` takes to give it back, or nil if none was given. DocumentScanner
    /// uses UIApplication's background tasks; the checks record the calls instead.
    struct BackgroundTime {
        let begin: @MainActor (_ expired: @escaping @MainActor @Sendable () -> Void) -> Int?
        let end: @MainActor (Int) -> Void
    }

    /// Starts a scan's save in a task on the main actor, holding background time for it.
    /// Until the save's last handler has returned, its pages exist only in memory and in
    /// the temporary PDF, so locking the phone, auto-lock or leaving Sheaf must not stop it.
    /// The time is asked for before the task starts and given back once: when `save`
    /// returns, whether the scan was saved, failed or was cancelled, or as soon as the
    /// system says the time is up. The system gives only a short while, and may give none.
    /// When the time is up the save is not stopped: it pauses with Sheaf and goes on when
    /// Sheaf is opened again, unless the system has closed Sheaf in the meantime.
    @MainActor static func startSave(holding time: BackgroundTime,
                                     _ save: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let held = HeldTime(time)
        return Task {
            await save()
            held.end()
        }
    }

    /// Background time asked for once and given back at most once.
    @MainActor private final class HeldTime {
        private let time: BackgroundTime
        private var identifier: Int?

        init(_ time: BackgroundTime) {
            self.time = time
            identifier = time.begin { [self] in end() }
        }

        func end() {
            guard let identifier else { return }
            self.identifier = nil
            time.end(identifier)
        }
    }
}
