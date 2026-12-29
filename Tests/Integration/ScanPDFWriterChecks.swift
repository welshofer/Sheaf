import Foundation
import CoreGraphics
import CoreText
import PDFKit
import ImageIO
import CryptoKit
import UniformTypeIdentifiers
import Synchronization
import SheafCore

/// Synthetic camera-page equivalents. Real VisionKit UI/device acceptance is separate.
enum ScanPDFWriterChecks {
    private struct Failure: Error { let message: String }
    private struct ReachedDrawing: Error {}
    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(message: message) }
    }
    @MainActor private static func rejected(_ operation: @MainActor () async throws -> Void) async throws {
        do { try await operation(); throw Failure(message: "Invalid scan operation succeeded") }
        catch let failure as Failure { throw failure }
        catch { }
    }
    private static func image(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat,
                              orientation: Int = 1) throws -> Data {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(message: "Cannot create synthetic scan bitmap")
        }
        context.setFillColor(CGColor(colorSpace: space, components: [red, green, blue, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw Failure(message: "Cannot finish synthetic bitmap") }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure(message: "Cannot encode synthetic scan page")
        }
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
        try require(CGImageDestinationFinalize(destination), "Synthetic JPEG encode failed")
        return data as Data
    }
    private static func centerPixel(_ page: CGPDFPage) throws -> [UInt8] {
        guard let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(message: "Cannot render output PDF")
        }
        context.concatenate(page.getDrawingTransform(.mediaBox, rect: CGRect(x: 0, y: 0, width: 16, height: 16),
                                                     rotate: 0, preserveAspectRatio: false))
        context.drawPDFPage(page)
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure(message: "Missing rendered pixels") }
        let offset = (8 * 16 + 8) * 4
        return [pixels[offset], pixels[offset + 1], pixels[offset + 2]]
    }
    private static func empty(_ root: URL) throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty
    }

    /// A synthetic picture, the same every run: paper whose channels are its level times
    /// `color`, in `space`. With `noise`, the level is 235 give or take 2 at each pixel, as
    /// a camera scan's or a photo's varies, and JPEG data holds it in fewer bytes than a
    /// lossless bitmap; without, the level is 255 everywhere, which a lossless bitmap holds
    /// in fewer. `lines` draws dark bars across it like lines of text; `transparentHalf`
    /// clears its right half.
    private static func picture(width: Int, height: Int, noise: Bool, lines: Bool = false, color: [CGFloat] = [1, 1, 1],
                                space: CGColorSpace = CGColorSpaceCreateDeviceRGB(), transparentHalf: Bool = false) throws -> CGImage {
        let alpha: CGImageAlphaInfo = transparentHalf ? .premultipliedLast : .noneSkipLast
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: alpha.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else {
            throw Failure(message: "Cannot create a synthetic \(width)x\(height) picture")
        }
        // Each level the paper can take, 233 to 237 with noise and 255 without, as three channels.
        let levels = (noise ? Array(233...237) : [255]).flatMap { level in color.map { UInt8((CGFloat(level) * $0).rounded()) } }
        let count = UInt64(levels.count / 3)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        levels.withUnsafeBufferPointer { levels in
            for row in 0..<height {
                let line = pixels + row * context.bytesPerRow
                for column in 0..<width {
                    state ^= state << 13; state ^= state >> 7; state ^= state << 17
                    let level = Int(state % count) * 3, pixel = column * 4
                    line[pixel] = levels[level]; line[pixel + 1] = levels[level + 1]; line[pixel + 2] = levels[level + 2]
                    line[pixel + 3] = 255
                }
            }
        }
        if lines {
            context.setFillColor(CGColor(gray: 0.1, alpha: 1))
            for row in stride(from: height / 10, to: height * 9 / 10, by: max(1, height / 47)) {
                context.fill(CGRect(x: width / 10, y: row, width: width * 8 / 10, height: max(1, height / 125)))
            }
        }
        if transparentHalf { context.clear(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height)) }
        guard let image = context.makeImage() else { throw Failure(message: "Cannot finish a synthetic picture") }
        return image
    }
    /// The picture encoded by ImageIO as `type`, at quality 1.0 where the type is lossy,
    /// with the given EXIF orientation.
    private static func encoded(_ image: CGImage, as type: UTType, orientation: Int = 1) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw Failure(message: "Cannot encode a synthetic \(type.identifier) image")
        }
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
        try require(CGImageDestinationFinalize(destination), "Synthetic \(type.identifier) encode failed")
        return data as Data
    }
    /// The one-page PDF the writer made of an image before it kept JPEG data: the image
    /// decoded, turned by its orientation and bounded to `longestSide`, then drawn, which
    /// Quartz stores losslessly.
    private static func losslessPDF(of encoded: Data, longestSide: Int) throws -> Data {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longestSide, kCGImageSourceShouldCache: false]
        let data = NSMutableData()
        guard let source = CGImageSourceCreateWithData(encoded as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw Failure(message: "Cannot draw a synthetic image into a PDF")
        }
        var box = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let boxData = withUnsafeBytes(of: &box) { Data($0) }
        context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
        context.draw(image, in: box)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
    private static func onePage(of pdf: Data) throws -> CGPDFPage {
        guard let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider),
              document.numberOfPages == 1, let page = document.page(at: 1) else {
            throw Failure(message: "A PDF that should have one page does not")
        }
        return page
    }
    /// The one image a PDF page draws, as the PDF keeps it: JPEG data exactly as stored
    /// (`.jpegEncoded`), or the pixels of an image stored losslessly (`.raw`).
    private static func storedImage(_ page: CGPDFPage) throws -> (data: Data, format: CGPDFDataFormat) {
        var resources: CGPDFDictionaryRef?, objects: CGPDFDictionaryRef?
        guard let dictionary = page.dictionary, CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources),
              let resources, CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else {
            throw Failure(message: "A PDF page draws no image")
        }
        var images: [CGPDFStreamRef] = []
        CGPDFDictionaryApplyBlock(objects, { _, object, _ in
            var stream: CGPDFStreamRef?
            if CGPDFObjectGetValue(object, .stream, &stream), let stream { images.append(stream) }
            return true
        }, nil)
        var format = CGPDFDataFormat.raw
        guard images.count == 1, let data = CGPDFStreamCopyData(images[0], &format) else {
            throw Failure(message: "A PDF page does not draw exactly one readable image")
        }
        return (data as Data, format)
    }

    @MainActor static func run(root: URL) async throws {
        let area = root.appendingPathComponent("ScanWriter-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: area) }
        let checks = Mutex((pages: 0, touchedMainThread: false))
        let writer = ScanPDFWriter(temporaryRoot: area) { checkpoint in
            if case .beforePage = checkpoint {
                checks.withLock { $0.pages += 1; $0.touchedMainThread = $0.touchedMainThread || Thread.isMainThread }
            }
        }
        try await writer.begin(pageCount: 3)
        try await writer.append(encodedPage: image(width: 120, height: 180, red: 1, green: 0, blue: 0))
        try await writer.append(encodedPage: image(width: 180, height: 120, red: 0, green: 1, blue: 0))
        try await writer.append(encodedPage: image(width: 120, height: 180, red: 0, green: 0, blue: 1, orientation: 6))
        let prepared = try await writer.finish()
        let bytes = try Data(contentsOf: prepared.url)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try require(prepared.pageCount == 3 && prepared.byteCount == bytes.count && prepared.sha256 == digest,
                    "Completed scan byte count/digest disagrees with the actual PDF")
        try require(checks.withLock { $0.pages == 3 && !$0.touchedMainThread }, "Scan assembly ran on the main thread")
        guard let document = CGPDFDocument(prepared.url as CFURL) else { throw Failure(message: "Output is not a readable PDF") }
        try require(document.numberOfPages == 3, "Scan lost pages")
        let expectedSizes = [CGSize(width: 120, height: 180), CGSize(width: 180, height: 120), CGSize(width: 180, height: 120)]
        for index in 0..<3 {
            guard let page = document.page(at: index + 1) else { throw Failure(message: "Missing scan page") }
            let pixel = try centerPixel(page)
            try require(page.getBoxRect(.mediaBox).size == expectedSizes[index] && pixel[index] > 240 &&
                        pixel.enumerated().allSatisfy({ $0.offset == index || $0.element < 15 }),
                        "Scan reordered a page, changed its resolution/aspect, or ignored orientation")
        }
        try await verifyOCRBatches(scanned: prepared.url, directory: area)
        try await verifyStampedScan(directory: area)

        // The temporary writer result is not itself a capture. Parent import
        // must commit its own original before releasing this temporary owner.
        let library = root.appendingPathComponent("ScanLibrary-" + UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("ScanFolder-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library); try? FileManager.default.removeItem(at: folder) }
        let suite = "Sheaf.UnsavedScan." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let session = try SheafSession(storageDirectory: library, preferences: UserDefaults(suiteName: suite)!,
                                       intakeDirectory: nil)
        session.indexer.pause()
        let store = session.store
        let finished = ScanPDFWriter.FinishedScan(pdf: prepared, writer: writer)
        let failure = await finished.publish { url in
            let result = await session.addScan(from: url, suggestedName: "Scan")
            return result.isSafe ? nil : "No destination"
        }
        try require(failure != nil && (try Data(contentsOf: prepared.url)) == bytes,
                    "An unsaved multipage PDF was discarded before a retry")
        store.errorMessage = nil
        try require(await store.connectFolder(folder) && store.documents.isEmpty,
                    "Writer announced a library capture before publication")
        let retry = await finished.publish { url in
            let result = await session.addScan(from: url, suggestedName: "Scan")
            return result.isSafe ? nil : "Unable to save"
        }
        guard retry == nil, store.documents.count == 1, let saved = store.documents.first else {
            throw Failure(message: "The scanned PDF was not added to the folder: " + (store.errorMessage ?? ""))
        }
        let inFolder = folder.appendingPathComponent(saved.relativePath)
        try require(saved.sha256 == digest && store.errorMessage == nil && (try Data(contentsOf: inFolder)) == bytes,
                    "The folder's copy of the scan is not the PDF the writer made")
        try require(!FileManager.default.fileExists(atPath: prepared.url.path) && (try Data(contentsOf: inFolder)) == bytes,
                    "Temporary scan cleanup leaked output or removed the folder's copy")

        let invalid = ScanPDFWriter(temporaryRoot: area)
        try await invalid.begin(pageCount: 1)
        try await rejected { try await invalid.append(encodedPage: Data("invalid image".utf8)) }
        try require(try empty(area), "Invalid-page failure leaked a temporary scan")
        let incomplete = ScanPDFWriter(temporaryRoot: area)
        try await incomplete.begin(pageCount: 2)
        try await incomplete.append(encodedPage: image(width: 32, height: 48, red: 1, green: 0, blue: 0))
        try await rejected { _ = try await incomplete.finish() }
        try require(try empty(area), "Incomplete PDF was published or its staging leaked")
        let tinyOutput = ScanPDFWriter(temporaryRoot: area, maximumOutputBytes: 64)
        try await rejected {
            try await tinyOutput.begin(pageCount: 1)
            try await tinyOutput.append(encodedPage: image(width: 32, height: 48, red: 1, green: 0, blue: 0))
            _ = try await tinyOutput.finish()
        }
        try require(try empty(area), "Output-write failure leaked partial PDF")

        // Cancellation while a page is being assembled and immediately before
        // finalization both clean output rather than yielding a partial success.
        for finishBoundary in [false, true] {
            let entered = Mutex(false)
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            let cancelled = ScanPDFWriter(temporaryRoot: area) { checkpoint in
                let shouldPause: Bool
                switch checkpoint {
                case .afterPage: shouldPause = !finishBoundary
                case .beforeFinish: shouldPause = finishBoundary
                default: shouldPause = false
                }
                if shouldPause { entered.withLock { $0 = true }; gate.wait() }
            }
            try await cancelled.begin(pageCount: 1)
            let page = try image(width: 32, height: 48, red: 1, green: 0, blue: 0)
            let operation = Task {
                try await cancelled.append(encodedPage: page)
                return try await cancelled.finish()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !entered.withLock({ $0 }) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try require(entered.withLock { $0 }, "Cancellation test did not reach assembly boundary")
            operation.cancel(); gate.signal()
            do { _ = try await operation.value; throw Failure(message: "Cancelled scan returned a prepared PDF") }
            catch is CancellationError { }
            try require(try empty(area), "Cancelled scan left its temporary PDF")
        }
        print("PASS: serial scan PDF writer (off-main page assembly, page order/orientation/resolution, output digest, durable parent import, invalid/incomplete/write failure cleanup, cancellation during page assembly and finalization)")
        try await verifyScannedPageEncodings(directory: area)
        try await verifySaveHoldsBackgroundTime(directory: area)
        try await verifySharedImages(directory: area)
    }

    /// Until a scan's save has handed its PDF to the library, the pages exist only in memory
    /// and in the temporary PDF, so the save holds background time: locking the phone,
    /// auto-lock or leaving Sheaf must not stop it. The time is asked for before the first
    /// page and given back once, after the save's last handler has returned, whether the scan
    /// was saved, failed or was cancelled. If the time runs out first, it is given back then,
    /// and the save still finishes.
    @MainActor private static func verifySaveHoldsBackgroundTime(directory: URL) async throws {
        let area = directory.appendingPathComponent("BackgroundTime-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: area) }
        // What happened, in order: time asked for and given back, pages drawn and handlers
        // returned. Pages are drawn on the writer's executor, so the record is kept under a lock.
        let events = Mutex<[String]>([])
        func record(_ event: String) { events.withLock { $0.append(event) } }
        func recorded() -> [String] { events.withLock { $0 } }

        // The system's side. Each time given has a number and the handler to call when it runs out.
        var given: [Int: @MainActor @Sendable () -> Void] = [:]
        var lastGiven = 0
        let time = ScanPDFWriter.BackgroundTime(begin: { expired in
            record("begin")
            lastGiven += 1
            given[lastGiven] = expired
            return lastGiven
        }, end: { identifier in
            record(given.removeValue(forKey: identifier) == nil ? "end of time not given" : "end")
        })
        let noTime = ScanPDFWriter.BackgroundTime(begin: { _ in record("begin"); return nil },
                                                  end: { _ in record("end of time not given") })

        // The library's side: it answers only after a suspension, as addScan does, and a saved
        // scan is read back before it answers.
        func onComplete(_ result: Result<URL, Error>) async -> Bool {
            await Task.yield()
            switch result {
            case .success(let url):
                record("saved \(CGPDFDocument(url as CFURL)?.numberOfPages ?? 0) pages")
                return true
            case .failure:
                record("failed")
                return false
            }
        }
        func onCancel() { record("cancelled") }

        // DocumentScanner's save, with encoded pages in place of the camera's. After page
        // `pausing` the writer waits for `resume`, so a save can be cancelled, or its time can
        // run out, while a page is being written.
        let paused = Mutex(false)
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        func save(_ pages: [Data], pausingAfterPage pausing: Int? = nil,
                  holding backgroundTime: ScanPDFWriter.BackgroundTime? = nil) -> Task<Void, Never> {
            ScanPDFWriter.startSave(holding: backgroundTime ?? time) {
                let drawn = Mutex(0)
                let writer = ScanPDFWriter(temporaryRoot: area) { checkpoint in
                    switch checkpoint {
                    case .beforePage: events.withLock { $0.append("page") }
                    case .afterPage:
                        if drawn.withLock({ $0 += 1; return $0 }) == pausing { paused.withLock { $0 = true }; resume.wait() }
                    case .beforeFinish: break
                    }
                }
                do {
                    try await writer.begin(pageCount: pages.count)
                    for page in pages {
                        await Task.yield()
                        try Task.checkCancellation()
                        try await writer.append(encodedPage: page)
                    }
                    let prepared = try await writer.finish()
                    try Task.checkCancellation()
                    if await onComplete(.success(prepared.url)) { await writer.discard() }
                } catch is CancellationError {
                    await writer.discard()
                    onCancel()
                } catch {
                    await writer.discard()
                    _ = await onComplete(.failure(error))
                }
            }
        }
        func waitUntilPaused() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !paused.withLock({ $0 }) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try require(paused.withLock { $0 }, "A save did not reach the end of its first page")
            paused.withLock { $0 = false }
        }
        let page = try image(width: 32, height: 48, red: 1, green: 0, blue: 0)

        // Saved. The time is asked for before the save's task has started, so before its first page.
        let saving = save([page, page, page])
        try require(recorded() == ["begin"], "A save did not ask for background time before it started: \(recorded())")
        await saving.value
        try require(recorded() == ["begin", "page", "page", "page", "saved 3 pages", "end"],
                    "A saved scan did not hold background time from before its first page until its handler had returned, once: \(recorded())")

        // Failed, on a page that cannot be read.
        events.withLock { $0 = [] }
        await save([page, Data("not a page".utf8)]).value
        try require(recorded() == ["begin", "page", "page", "failed", "end"],
                    "A failed save did not hold background time until its handler had returned, once: \(recorded())")

        // Cancelled while its first page is written, as the Cancel button does.
        events.withLock { $0 = [] }
        let cancelling = save([page, page, page], pausingAfterPage: 1)
        try await waitUntilPaused()
        cancelling.cancel()
        resume.signal()
        await cancelling.value
        try require(recorded() == ["begin", "page", "cancelled", "end"],
                    "A cancelled save did not hold background time until its handler had returned, once: \(recorded())")

        // The time runs out while the first page is written. It is given back then, and the save
        // is not stopped: it finishes, and does not give the time back a second time.
        events.withLock { $0 = [] }
        let expiring = save([page, page, page], pausingAfterPage: 1)
        try await waitUntilPaused()
        let expire = given[lastGiven]
        record("expired")
        expire?()
        resume.signal()
        await expiring.value
        try require(recorded() == ["begin", "page", "expired", "end", "page", "page", "saved 3 pages"],
                    "A save whose background time ran out did not give it back at once, or was stopped, or gave it back twice: \(recorded())")

        // No time given: none is given back, and the save still finishes.
        events.withLock { $0 = [] }
        await save([page, page, page], holding: noTime).value
        try require(recorded() == ["begin", "page", "page", "page", "saved 3 pages"],
                    "A save given no background time gave some back, or did not finish: \(recorded())")
        try require(given.isEmpty && (try empty(area)), "A save left background time held, or left its temporary PDF")
        print("PASS: saving a scan holds background time from before its first page until its last handler has returned, and gives it back once (saved, failed, cancelled while a page is written; when the time runs out mid-save it is given back at once and the save still finishes; when none is given, none is given back)")
    }

    /// The scanner saves each page as a quality-1.0 JPEG. Decoded and drawn, a page is
    /// stored losslessly, about one and a half times the JPEG for a camera scan, so a
    /// page the right way up keeps its own JPEG data unless the lossless page is smaller,
    /// as it is for a clean black-and-white page.
    private static func verifyScannedPageEncodings(directory: URL) async throws {
        let area = directory.appendingPathComponent("ScanEncodings-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: area) }
        func scanned(_ page: Data) async throws -> (bytes: Int, page: CGPDFPage) {
            let writer = ScanPDFWriter(temporaryRoot: area)
            try await writer.begin(pageCount: 1)
            try await writer.append(encodedPage: page)
            let prepared = try await writer.finish()
            let bytes = try Data(contentsOf: prepared.url)
            await writer.discard()
            try require(prepared.byteCount == bytes.count && (try empty(area)),
                        "A one-page scan's byte count disagrees with its PDF, or its temporary PDF was left")
            return (bytes.count, try onePage(of: bytes))
        }
        let letter = CGSize(width: 2_480, height: 3_508)

        // A camera scan of a page with lines of text: slight noise in every pixel.
        let camera = try encoded(picture(width: 2_480, height: 3_508, noise: true, lines: true), as: .jpeg)
        let cameraPDF = try await scanned(camera)
        let growth = Double(cameraPDF.bytes) / Double(camera.count)
        try require(cameraPDF.page.getBoxRect(.mediaBox).size == letter,
                    "A 2,480x3,508 scanned page became a page of \(cameraPDF.page.getBoxRect(.mediaBox).size)")
        try require(growth <= 1.1,
                    "A scanned page of \(camera.count) JPEG bytes became a PDF of \(cameraPDF.bytes) bytes, \(String(format: "%.2f", growth)) times as large; at most 1.1")
        let cameraImage = try storedImage(cameraPDF.page)
        try require(cameraImage.format == .jpegEncoded && cameraImage.data == camera,
                    "A scanned page's JPEG data was not embedded unchanged")

        // A clean black-and-white page is smaller lossless than as JPEG data, and stays so.
        let clean = try encoded(picture(width: 2_480, height: 3_508, noise: false, lines: true), as: .jpeg)
        let cleanBefore = try losslessPDF(of: clean, longestSide: 3_508)
        try require(cleanBefore.count < clean.count,
                    "The clean synthetic page is no longer smaller lossless (\(cleanBefore.count) bytes) than its JPEG (\(clean.count) bytes)")
        let cleanPDF = try await scanned(clean)
        try require(cleanPDF.page.getBoxRect(.mediaBox).size == letter,
                    "A clean 2,480x3,508 scanned page became a page of \(cleanPDF.page.getBoxRect(.mediaBox).size)")
        try require(cleanPDF.bytes <= cleanBefore.count,
                    "A clean scanned page became a PDF of \(cleanPDF.bytes) bytes, more than the \(cleanBefore.count) bytes of drawing it decoded")

        // A page turned by its orientation is decoded and drawn the right way up, as before,
        // even when its JPEG data would be smaller. A square page is the same size either way.
        let turned = try encoded(picture(width: 400, height: 400, noise: true, lines: true), as: .jpeg, orientation: 6)
        let turnedPDF = try await scanned(turned)
        try require(turnedPDF.page.getBoxRect(.mediaBox).size == CGSize(width: 400, height: 400) &&
                    (try storedImage(turnedPDF.page)).format == .raw,
                    "A scanned page turned by its orientation kept its JPEG data instead of being drawn the right way up")
        print("PASS: a scanned page keeps the smaller of its own JPEG data and its lossless drawing (a 2,480x3,508 camera page embeds its quality-1.0 JPEG unchanged, at most 1.1 times the JPEG; a clean black-and-white page is no larger than its lossless drawing; a page turned by its orientation is drawn decoded)")
    }

    /// A PNG of only its signature, a header chunk declaring the given size, an
    /// image-data chunk of zero bytes (not a valid compressed stream, but long
    /// enough that ImageIO reports the declared size), and an end chunk. It
    /// cannot be decoded.
    static func declaredPNG(width: UInt32, height: UInt32, dataBytes: Int) -> Data {
        func crc32(_ bytes: [UInt8]) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in bytes {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
            }
            return ~crc
        }
        func bigEndian(_ value: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) } }
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let typed = Array(type.utf8) + body
            return bigEndian(UInt32(body.count)) + typed + bigEndian(crc32(typed))
        }
        let header = bigEndian(width) + bigEndian(height) + [8, 2, 0, 0, 0]
        let bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + chunk("IHDR", header) +
            chunk("IDAT", [UInt8](repeating: 0, count: dataBytes)) + chunk("IEND", [])
        return Data(bytes)
    }

    @MainActor private static func verifySharedImages(directory: URL) async throws {
        let area = directory.appendingPathComponent("SharedImages-" + UUID().uuidString, isDirectory: true)
        let staging = directory.appendingPathComponent("SharedImageFiles-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: area); try? FileManager.default.removeItem(at: staging) }
        // Counts pages that reached drawing, and whether any work ran on the main thread.
        let checks = Mutex((pages: 0, touchedMainThread: false))
        func writer() -> ScanPDFWriter {
            ScanPDFWriter(temporaryRoot: area) { checkpoint in
                checks.withLock {
                    if case .beforePage = checkpoint { $0.pages += 1 }
                    $0.touchedMainThread = $0.touchedMainThread || Thread.isMainThread
                }
            }
        }
        func onlyPage(_ prepared: ScanPDFWriter.PreparedPDF) throws -> CGPDFPage {
            let bytes = try Data(contentsOf: prepared.url)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            try require(prepared.pageCount == 1 && prepared.byteCount == bytes.count && prepared.sha256 == digest,
                        "Shared image PDF byte count/digest disagrees with the actual PDF")
            guard let document = CGPDFDocument(prepared.url as CFURL), document.numberOfPages == 1,
                  let page = document.page(at: 1) else { throw Failure(message: "Shared image did not become a one-page PDF") }
            return page
        }

        // A portrait-stored photo whose EXIF orientation turns it on its side.
        let rotated = staging.appendingPathComponent("Rotated.jpg")
        try image(width: 120, height: 180, red: 0, green: 0, blue: 1, orientation: 6).write(to: rotated)
        let rotatedWriter = writer()
        let rotatedPDF = try await rotatedWriter.preparePDF(fromSharedImage: rotated)
        let rotatedPage = try onlyPage(rotatedPDF)
        let rotatedPixel = try centerPixel(rotatedPage)
        try require(rotatedPage.getBoxRect(.mediaBox).size == CGSize(width: 180, height: 120) &&
                    rotatedPixel[2] > 240 && rotatedPixel[0] < 15 && rotatedPixel[1] < 15,
                    "Shared image ignored its orientation, changed a small image's size, or lost its pixels")
        await rotatedWriter.discard()
        try require(!FileManager.default.fileExists(atPath: rotatedPDF.url.path) && (try empty(area)),
                    "Discarding the shared image writer left its temporary PDF")

        // A large photo is drawn downsampled with its aspect kept.
        let large = staging.appendingPathComponent("Large.jpg")
        try image(width: 9_000, height: 6_000, red: 0, green: 1, blue: 0).write(to: large)
        var largeWriter: ScanPDFWriter? = writer()
        let largePDF = try await largeWriter!.preparePDF(fromSharedImage: large)
        let largeSize = try onlyPage(largePDF).getBoxRect(.mediaBox).size
        try require(max(largeSize.width, largeSize.height) <= CGFloat(ScanPDFWriter.sharedImageLongestSide) &&
                    largeSize.width == 4_096 && abs(largeSize.height - 2_731) <= 1,
                    "Shared 9,000x6,000 image was not bounded to 4,096 points on its long side with its aspect kept")
        largeWriter = nil
        try require(!FileManager.default.fileExists(atPath: largePDF.url.path) && (try empty(area)),
                    "Releasing the shared image writer left its temporary PDF")

        try require(checks.withLock { $0.pages } == 2, "Shared images did not each draw one page")

        // An image that declares enormous dimensions is refused from its header,
        // before any page is drawn or anything is written. Data that is no image is unreadable.
        let declared = staging.appendingPathComponent("Declared.png")
        try declaredPNG(width: 30_000, height: 30_000, dataBytes: 3_000_000).write(to: declared)
        let wide = staging.appendingPathComponent("Wide.png")
        try declaredPNG(width: 33_000, height: 100, dataBytes: 65_536).write(to: wide)
        for (file, width, height) in [(declared, 30_000, 30_000), (wide, 33_000, 100)] {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                throw Failure(message: "Synthetic PNG header has no readable properties")
            }
            try require((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == width &&
                        (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == height,
                        "Synthetic PNG header was not read as declaring \(width)x\(height)")
        }
        let notImage = staging.appendingPathComponent("Notes.txt")
        try Data("not an image".utf8).write(to: notImage)
        for (file, expected) in [(declared, ScanPDFWriter.SharedImageError.tooLarge), (wide, .tooLarge),
                                 (notImage, .unreadable)] {
            do {
                _ = try await writer().preparePDF(fromSharedImage: file)
                throw Failure(message: "Shared image writer accepted \(file.lastPathComponent)")
            } catch let error as ScanPDFWriter.SharedImageError {
                try require(error == expected, "Shared image writer gave the wrong reason for \(file.lastPathComponent)")
            }
            try require(try empty(area), "A refused shared image left a temporary folder")
        }
        try require(checks.withLock { $0.pages == 2 && !$0.touchedMainThread },
                    "A refused shared image reached drawing, or conversion ran on the main thread")

        // A stitched screenshot is far longer than it is wide. Bounding only its long
        // side would leave it a few hundred pixels wide and unreadable.
        let tall = staging.appendingPathComponent("Tall.png")
        try image(width: 1_200, height: 18_000, red: 0, green: 0, blue: 1).write(to: tall)
        let tallWriter = writer()
        let tallPDF = try await tallWriter.preparePDF(fromSharedImage: tall)
        let tallSize = try onlyPage(tallPDF).getBoxRect(.mediaBox).size
        try require(tallSize.height == CGFloat(ScanPDFWriter.sharedImageDrawnSide(width: 1_200, height: 18_000)) &&
                    tallSize.height > CGFloat(ScanPDFWriter.sharedImageLongestSide) &&
                    tallSize.height <= CGFloat(ScanPDFWriter.maximumDimension) && tallSize.width >= 700,
                    "A very tall shared image was shrunk until it could not be read: \(tallSize)")
        await tallWriter.discard()
        try require(try empty(area), "A very tall shared image left its temporary PDF")

        // Scanned pages keep their full resolution beyond the shared-image bound.
        let scan = writer()
        try await scan.begin(pageCount: 1)
        try await scan.append(encodedPage: image(width: 5_000, height: 200, red: 1, green: 0, blue: 0))
        let scanned = try await scan.finish()
        try require(try onlyPage(scanned).getBoxRect(.mediaBox).size == CGSize(width: 5_000, height: 200),
                    "A scanned page was downsampled like a shared image")
        await scan.discard()
        try require(try empty(area), "Scan after shared images left its temporary PDF")
        print("PASS: a shared image becomes a one-page PDF with its orientation applied and its size bounded (EXIF orientation, 4,096-point long side, 30,000x30,000 and 33,000-pixel-wide headers refused before drawing, unreadable data refused, off-main, temporary PDF removed with its writer, scanned pages keep full resolution)")
        try await verifySharedMultiImageFiles(directory: directory)
        try await verifySharedExifTIFF(directory: directory)
        try await verifySharedPhotoEncodings(directory: directory)
    }

    private static func bitmap(width: Int, height: Int, gray: CGFloat) throws -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(message: "Cannot create synthetic \(width)x\(height) bitmap")
        }
        context.setFillColor(CGColor(colorSpace: space, components: [gray, gray, gray, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw Failure(message: "Cannot finish synthetic bitmap") }
        return image
    }

    /// Writes one file holding several images, one per size, with ImageIO.
    private static func multiImageFile(at url: URL, type: UTType, sizes: [(Int, Int)]) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, sizes.count, nil) else {
            throw Failure(message: "Cannot create synthetic \(type.identifier) file")
        }
        for (index, (width, height)) in sizes.enumerated() {
            CGImageDestinationAddImage(destination, try bitmap(width: width, height: height, gray: 0.2 + 0.2 * CGFloat(index % 4)), nil)
        }
        try require(CGImageDestinationFinalize(destination), "Synthetic \(type.identifier) encode failed")
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) == sizes.count else {
            throw Failure(message: "Synthetic \(type.identifier) file does not hold \(sizes.count) images")
        }
    }

    /// Writes a TIFF of only its headers: one image directory per size, each
    /// declaring a one-bit PackBits page, all pointing at the same eight bytes.
    /// ImageIO reports every page and its declared size, which is required here;
    /// none of the pages can be decoded. A few kilobytes declare billions of pixels.
    private static func declaredTIFF(at url: URL, sizes: [(Int, Int)]) throws {
        func short(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)] }
        func long(_ value: Int) -> [UInt8] { [0, 8, 16, 24].map { UInt8((value >> $0) & 0xFF) } }
        func field(_ tag: Int, _ value: Int, wide: Bool = false) -> [UInt8] {
            short(tag) + short(wide ? 4 : 3) + long(1) + (wide ? long(value) : short(value) + [0, 0])
        }
        // Byte order, 42, where the first directory is, then the eight bytes every page points at.
        var bytes: [UInt8] = [0x49, 0x49, 42, 0] + long(16) + [UInt8](repeating: 0, count: 8)
        for (index, (width, height)) in sizes.enumerated() {
            // Nine fields of twelve bytes each: width, height, bits per sample, PackBits,
            // white is zero, strip offset, samples per pixel, rows per strip, strip bytes.
            bytes += short(9) + field(256, width, wide: true) + field(257, height, wide: true) + field(258, 1) +
                field(259, 32_773) + field(262, 0) + field(273, 8, wide: true) + field(277, 1) +
                field(278, height, wide: true) + field(279, 8, wide: true) +
                long(index + 1 < sizes.count ? 16 + 114 * (index + 1) : 0)
        }
        try Data(bytes).write(to: url)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) == sizes.count else {
            throw Failure(message: "Synthetic TIFF headers do not declare \(sizes.count) pages")
        }
        for (index, (width, height)) in sizes.enumerated() {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            try require((properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == width &&
                        (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == height,
                        "Synthetic TIFF page \(index + 1) was not read as declaring \(width)x\(height)")
        }
    }

    /// A multi-page TIFF, such as a faxed or scanned document, becomes one PDF page per
    /// TIFF page. Other files with several images, such as an animated GIF, keep their first.
    @MainActor private static func verifySharedMultiImageFiles(directory: URL) async throws {
        let area = directory.appendingPathComponent("SharedMultiImages-" + UUID().uuidString, isDirectory: true)
        let staging = directory.appendingPathComponent("SharedMultiImageFiles-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: area); try? FileManager.default.removeItem(at: staging) }
        let pages = Mutex(0)
        func writer() -> ScanPDFWriter {
            ScanPDFWriter(temporaryRoot: area) { checkpoint in
                if case .beforePage = checkpoint { pages.withLock { $0 += 1 } }
            }
        }
        func sizes(of prepared: ScanPDFWriter.PreparedPDF) throws -> [CGSize] {
            let bytes = try Data(contentsOf: prepared.url)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            try require(prepared.byteCount == bytes.count && prepared.sha256 == digest,
                        "Shared multi-image PDF byte count/digest disagrees with the actual PDF")
            guard let document = CGPDFDocument(prepared.url as CFURL) else { throw Failure(message: "Shared multi-image file did not become a PDF") }
            return try (0..<document.numberOfPages).map { index in
                guard let page = document.page(at: index + 1) else { throw Failure(message: "Missing page \(index + 1)") }
                return page.getBoxRect(.mediaBox).size
            }
        }

        let tiff = staging.appendingPathComponent("Fax.tiff")
        try multiImageFile(at: tiff, type: .tiff, sizes: [(600, 800), (800, 600), (500, 500)])
        let tiffWriter = writer()
        let tiffPDF = try await tiffWriter.preparePDF(fromSharedImage: tiff)
        let tiffSizes = try sizes(of: tiffPDF)
        try require(tiffPDF.pageCount == 3 && tiffSizes == [CGSize(width: 600, height: 800), CGSize(width: 800, height: 600),
                                                             CGSize(width: 500, height: 500)],
                    "A shared three-page TIFF lost pages or changed their order or size: \(tiffPDF.pageCount) pages, \(tiffSizes)")
        await tiffWriter.discard()
        try require(try empty(area), "A shared multi-page TIFF left its temporary PDF")

        let gif = staging.appendingPathComponent("Animated.gif")
        try multiImageFile(at: gif, type: .gif, sizes: [(300, 200), (300, 200)])
        let gifWriter = writer()
        let gifPDF = try await gifWriter.preparePDF(fromSharedImage: gif)
        let gifSizes = try sizes(of: gifPDF)
        try require(gifPDF.pageCount == 1 && gifSizes == [CGSize(width: 300, height: 200)],
                    "A shared two-frame GIF did not keep only its first frame: \(gifPDF.pageCount) pages, \(gifSizes)")
        await gifWriter.discard()
        try require(try empty(area), "A shared GIF left its temporary PDF")
        try require(pages.withLock { $0 } == 4, "Shared multi-image files drew \(pages.withLock { $0 }) pages; expected 4")

        // A TIFF whose second page is wider than the shared-image limit is refused
        // whole, before any page is drawn, so the share is not added short.
        let oversized = staging.appendingPathComponent("Oversized.tiff")
        let overSide = ScanPDFWriter.maximumSharedImageDimension + 232
        try multiImageFile(at: oversized, type: .tiff, sizes: [(600, 800), (overSide, 1), (500, 500)])
        guard let source = CGImageSourceCreateWithURL(oversized as CFURL, nil),
              let second = CGImageSourceCopyPropertiesAtIndex(source, 1, nil) as? [CFString: Any],
              (second[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == overSide else {
            throw Failure(message: "Synthetic TIFF's second page does not declare \(overSide) pixels wide")
        }
        do {
            _ = try await writer().preparePDF(fromSharedImage: oversized)
            throw Failure(message: "Shared image writer accepted a TIFF whose second page is over the limit")
        } catch let error as ScanPDFWriter.SharedImageError {
            try require(error == .tooLarge, "A TIFF with an oversized second page gave the wrong reason: \(error)")
        }
        try require(try empty(area), "A refused multi-page TIFF left a temporary folder")
        try require(pages.withLock { $0 } == 4, "A refused multi-page TIFF reached drawing")

        // A PDF over the output limit is a refused share, not a failure left to retry.
        do {
            _ = try await ScanPDFWriter(temporaryRoot: area, maximumOutputBytes: 64).preparePDF(fromSharedImage: tiff)
            throw Failure(message: "Shared image writer accepted a TIFF whose PDF is over the output limit")
        } catch let error as ScanPDFWriter.SharedImageError {
            try require(error == .tooLarge, "A shared TIFF over the output limit gave the wrong reason: \(error)")
        }
        try require(try empty(area), "A shared TIFF over the output limit left a temporary folder")

        // One file as a whole is bounded too, in its page count and in the pixels of
        // all its pages together. A TIFF with exactly the most pages keeps them all.
        let mostPages = ScanPDFWriter.maximumSharedImagePages
        let longest = staging.appendingPathComponent("Longest.tiff")
        try multiImageFile(at: longest, type: .tiff, sizes: Array(repeating: (16, 16), count: mostPages))
        let longestWriter = ScanPDFWriter(temporaryRoot: area)
        let longestPDF = try await longestWriter.preparePDF(fromSharedImage: longest)
        let longestSizes = try sizes(of: longestPDF)
        try require(longestPDF.pageCount == mostPages &&
                    longestSizes == Array(repeating: CGSize(width: 16, height: 16), count: mostPages),
                    "A shared TIFF with exactly the most pages one file may have lost pages: \(longestSizes.count) of \(mostPages)")
        await longestWriter.discard()
        try require(try empty(area), "A shared TIFF with the most pages one file may have left its temporary PDF")

        // Past either limit the whole file is refused before any page is drawn. This
        // writer stops at the first page that reaches drawing, so pages that are
        // declared but not stored are never decoded.
        func refusedBeforeDrawing(_ file: URL) async throws -> Bool {
            do {
                _ = try await ScanPDFWriter(temporaryRoot: area) { _ in throw ReachedDrawing() }.preparePDF(fromSharedImage: file)
                throw Failure(message: "Shared image writer finished \(file.lastPathComponent) without drawing a page")
            } catch ScanPDFWriter.SharedImageError.tooLarge {
                return true
            } catch is ReachedDrawing {
                return false
            }
        }
        let tooLong = staging.appendingPathComponent("TooLong.tiff")
        try multiImageFile(at: tooLong, type: .tiff, sizes: Array(repeating: (16, 16), count: mostPages + 1))
        try require(try await refusedBeforeDrawing(tooLong), "A shared TIFF one page over the page limit for one file reached drawing")
        try require(try empty(area), "A shared TIFF over the page limit left a temporary folder")

        // Each of these pages is as large as one shared image may be, so none is over a
        // limit by itself, and there are fewer of them than one file may have.
        let side = 10_000
        let fullPages = ScanPDFWriter.maximumSharedImageFilePixels / (side * side)
        try require(side * side == ScanPDFWriter.maximumSharedImagePixels && side <= ScanPDFWriter.maximumSharedImageDimension &&
                    fullPages * side * side == ScanPDFWriter.maximumSharedImageFilePixels && fullPages < mostPages,
                    "The synthetic TIFF pages no longer add up to exactly the pixel limit for one file")
        let atPixelLimit = staging.appendingPathComponent("AtPixelLimit.tiff")
        try declaredTIFF(at: atPixelLimit, sizes: Array(repeating: (side, side), count: fullPages))
        try require(try await !refusedBeforeDrawing(atPixelLimit),
                    "A shared TIFF whose pages together are exactly the pixel limit for one file was refused")
        try require(try empty(area), "A shared TIFF at the pixel limit left a temporary folder")
        let overPixelLimit = staging.appendingPathComponent("OverPixelLimit.tiff")
        try declaredTIFF(at: overPixelLimit, sizes: Array(repeating: (side, side), count: fullPages) + [(1, 1)])
        try require(try await refusedBeforeDrawing(overPixelLimit),
                    "A shared TIFF whose pages together are one pixel over the pixel limit for one file reached drawing")
        try require(try empty(area), "A shared TIFF over the pixel limit left a temporary folder")
        print("PASS: a shared multi-page TIFF keeps every page (three pages in order at 600x800, 800x600 and 500x500; a two-frame GIF keeps its first frame; a TIFF with an oversized second page is refused whole before drawing; a PDF over the output limit is refused as too large; a TIFF with the most pages one file may have keeps them all; one page more, or pages that together are one pixel over the pixel limit for one file, is refused whole before drawing)")
    }

    /// A photo saved as an uncompressed TIFF the way the Exif standard lays it out keeps
    /// its small thumbnail in a second image directory, and ImageIO reports that as a
    /// second image. It is one picture, so it becomes one page. Any other TIFF with two
    /// images, such as a two-page fax, still keeps both.
    @MainActor private static func verifySharedExifTIFF(directory: URL) async throws {
        let area = directory.appendingPathComponent("SharedExifTIFF-" + UUID().uuidString, isDirectory: true)
        let staging = directory.appendingPathComponent("SharedExifTIFFFiles-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: area); try? FileManager.default.removeItem(at: staging) }
        let drawn = Mutex(0)
        /// Writes the images into one TIFF with ImageIO, the first with an Exif dictionary
        /// when asked, and requires that ImageIO reads back every image at its size with
        /// Exif on the first only, or on none. Returns the page sizes of the PDF the writer
        /// makes from that file, having required that only those pages reached drawing.
        func pageSizes(_ name: String, images: [(Int, Int)], exif: Bool) async throws -> [CGSize] {
            let file = staging.appendingPathComponent(name)
            guard let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.tiff.identifier as CFString,
                                                                    images.count, nil) else {
                throw Failure(message: "Cannot create \(name)")
            }
            for (index, (width, height)) in images.enumerated() {
                let properties: [CFString: Any]? = exif && index == 0
                    ? [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:11:21 10:00:00"]] : nil
                CGImageDestinationAddImage(destination, try bitmap(width: width, height: height, gray: 0.2 + 0.2 * CGFloat(index)),
                                           properties as CFDictionary?)
            }
            try require(CGImageDestinationFinalize(destination), "Synthetic \(name) encode failed")
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), CGImageSourceGetCount(source) == images.count else {
                throw Failure(message: "\(name) was not read back as \(images.count) images")
            }
            for (index, (width, height)) in images.enumerated() {
                let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                try require((properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == width &&
                            (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == height &&
                            (properties?[kCGImagePropertyExifDictionary] != nil) == (exif && index == 0),
                            "\(name): image \(index + 1) was not read back as \(width)x\(height) with Exif on \(exif ? "the first image only" : "no image")")
            }
            drawn.withLock { $0 = 0 }
            let writer = ScanPDFWriter(temporaryRoot: area) { checkpoint in
                if case .beforePage = checkpoint { drawn.withLock { $0 += 1 } }
            }
            let prepared = try await writer.preparePDF(fromSharedImage: file)
            let bytes = try Data(contentsOf: prepared.url)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard let document = CGPDFDocument(prepared.url as CFURL) else { throw Failure(message: "\(name) did not become a PDF") }
            let sizes = try (0..<document.numberOfPages).map { index in
                guard let page = document.page(at: index + 1) else { throw Failure(message: "\(name): missing page \(index + 1)") }
                return page.getBoxRect(.mediaBox).size
            }
            try require(prepared.pageCount == sizes.count && prepared.byteCount == bytes.count && prepared.sha256 == digest,
                        "\(name): the page count, byte count or digest disagrees with the actual PDF")
            try require(drawn.withLock { $0 } == sizes.count,
                        "\(name): \(drawn.withLock { $0 }) images reached drawing for a PDF of \(sizes.count) pages")
            await writer.discard()
            try require(try empty(area), "\(name) left its temporary PDF")
            return sizes
        }
        let photoPage = CGSize(width: 600, height: 800), smallPage = CGSize(width: 160, height: 120)

        let photo = try await pageSizes("Photo.tiff", images: [(600, 800), (160, 120)], exif: true)
        try require(photo == [photoPage],
                    "A shared TIFF photo with a 160x120 Exif thumbnail did not become one 600x800 page: \(photo)")
        // Without Exif on the first image the same two sizes are two pages, and so are
        // two full pages when the first does carry Exif.
        let plain = try await pageSizes("Two sizes.tiff", images: [(600, 800), (160, 120)], exif: false)
        try require(plain == [photoPage, smallPage],
                    "A shared two-image TIFF with no Exif did not keep both pages: \(plain)")
        let twoPages = try await pageSizes("Two pages.tiff", images: [(600, 800), (600, 800)], exif: true)
        try require(twoPages == [photoPage, photoPage],
                    "A shared TIFF of two 600x800 pages with Exif on the first did not keep both pages: \(twoPages)")

        // The bounds of the rule. A second image is a thumbnail up to 256 pixels on its
        // longest side, and only when it is both narrower and shorter than the first;
        // a file with a third image is a document.
        let largestThumbnail = try await pageSizes("Largest thumbnail.tiff", images: [(600, 800), (256, 192)], exif: true)
        try require(largestThumbnail == [photoPage],
                    "A shared TIFF photo with a 256x192 Exif thumbnail did not become one 600x800 page: \(largestThumbnail)")
        let smallSecondPage = try await pageSizes("Small second page.tiff", images: [(600, 800), (257, 192)], exif: true)
        try require(smallSecondPage == [photoPage, CGSize(width: 257, height: 192)],
                    "A second image 257 pixels wide was dropped as a thumbnail: \(smallSecondPage)")
        let tallerSecond = try await pageSizes("Taller second image.tiff", images: [(200, 100), (160, 120)], exif: true)
        try require(tallerSecond == [CGSize(width: 200, height: 100), smallPage],
                    "A second image taller than the first was dropped as its thumbnail: \(tallerSecond)")
        let widerSecond = try await pageSizes("Wider second image.tiff", images: [(100, 300), (160, 120)], exif: true)
        try require(widerSecond == [CGSize(width: 100, height: 300), smallPage],
                    "A second image wider than the first was dropped as its thumbnail: \(widerSecond)")
        let three = try await pageSizes("Three images.tiff", images: [(600, 800), (160, 120), (160, 120)], exif: true)
        try require(three == [photoPage, smallPage, smallPage],
                    "A shared TIFF of three images with Exif on the first did not keep every page: \(three)")
        print("PASS: a shared TIFF photo keeps one page when it carries an Exif thumbnail (a 600x800 image with Exif and a 160x120 second image become one 600x800 page, and the small image is never drawn; the same two sizes with no Exif, and two 600x800 images with Exif on the first, stay two pages; a 256-pixel second image is still a thumbnail and a 257-pixel one is a page; a second image taller or wider than the first, and a file with a third image, keep every page)")
    }

    /// A shared JPEG or HEIC photo is drawn as JPEG data once it is downsampled and turned
    /// the right way up, when that is smaller than drawing it losslessly. PNG, GIF and TIFF
    /// images, and a photo with transparency, which JPEG cannot hold, are drawn losslessly.
    @MainActor private static func verifySharedPhotoEncodings(directory: URL) async throws {
        let area = directory.appendingPathComponent("SharedPhotos-" + UUID().uuidString, isDirectory: true)
        let staging = directory.appendingPathComponent("SharedPhotoFiles-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: area); try? FileManager.default.removeItem(at: staging) }
        func shared(_ name: String, _ image: Data) async throws -> (bytes: Int, page: CGPDFPage) {
            let file = staging.appendingPathComponent(name)
            try image.write(to: file)
            let writer = ScanPDFWriter(temporaryRoot: area)
            let prepared = try await writer.preparePDF(fromSharedImage: file)
            let bytes = try Data(contentsOf: prepared.url)
            await writer.discard()
            try require(prepared.pageCount == 1 && prepared.byteCount == bytes.count && (try empty(area)),
                        "\(name): the page count or byte count disagrees with its PDF, or its temporary PDF was left")
            return (bytes.count, try onePage(of: bytes))
        }

        // A photo larger than the bound is downsampled to 4,096x2,048, then stored as JPEG data.
        let large = try encoded(picture(width: 5_000, height: 2_500, noise: true), as: .jpeg)
        let side = ScanPDFWriter.sharedImageDrawnSide(width: 5_000, height: 2_500)
        let largeBefore = try losslessPDF(of: large, longestSide: side)
        let largePDF = try await shared("Large photo.jpg", large)
        let largeImage = try storedImage(largePDF.page)
        let largeStored = CGImageSourceCreateWithData(largeImage.data as CFData, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        try require(side == 4_096 && largePDF.page.getBoxRect(.mediaBox).size == CGSize(width: 4_096, height: 2_048) &&
                    largeImage.format == .jpegEncoded &&
                    (largeStored?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == 4_096 &&
                    (largeStored?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == 2_048,
                    "A shared 5,000x2,500 photo was not stored as JPEG data of its 4,096x2,048 drawing: \(largePDF.page.getBoxRect(.mediaBox).size)")
        try require(largePDF.bytes < largeBefore.count,
                    "A shared photo became a PDF of \(largePDF.bytes) bytes, not smaller than the \(largeBefore.count) bytes of drawing it losslessly")

        // A Display P3 HEIC photo that its orientation turns on its side keeps its colors.
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3) else { throw Failure(message: "No Display P3 color space") }
        let heic = try encoded(picture(width: 1_200, height: 900, noise: true, color: [0.4, 0.7, 1], space: p3), as: .heic, orientation: 6)
        let heicBefore = try losslessPDF(of: heic, longestSide: 1_200)
        let heicPDF = try await shared("Photo.heic", heic)
        let heicColor = try centerPixel(heicPDF.page), beforeColor = try centerPixel(onePage(of: heicBefore))
        try require(heicPDF.page.getBoxRect(.mediaBox).size == CGSize(width: 900, height: 1_200) &&
                    (try storedImage(heicPDF.page)).format == .jpegEncoded && heicPDF.bytes < heicBefore.count,
                    "A shared HEIC photo was not turned the right way up and stored as JPEG data smaller than its lossless drawing (\(heicPDF.bytes) bytes against \(heicBefore.count))")
        try require(zip(heicColor, beforeColor).allSatisfy { abs(Int($0) - Int($1)) <= 3 },
                    "A shared Display P3 photo stored as JPEG data shows \(heicColor), not the \(beforeColor) of its lossless drawing")

        // The same noisy picture as PNG, GIF or TIFF, or as a HEIC with transparency, is drawn losslessly.
        let noisy = try picture(width: 400, height: 300, noise: true)
        for (name, type) in [("Picture.png", UTType.png), ("Picture.gif", .gif), ("Picture.tiff", .tiff)] {
            let pdf = try await shared(name, try encoded(noisy, as: type))
            try require((try storedImage(pdf.page)).format == .raw, "A shared \(name) was not drawn losslessly")
        }
        let sticker = try encoded(picture(width: 400, height: 300, noise: true, transparentHalf: true), as: .heic)
        let stickerPDF = try await shared("Sticker.heic", sticker)
        try require((try storedImage(stickerPDF.page)).format == .raw,
                    "A shared HEIC with transparency, which JPEG cannot hold, was not drawn losslessly")
        print("PASS: a shared JPEG or HEIC photo is stored as JPEG data when that is smaller (a 5,000x2,500 JPEG downsampled to 4,096x2,048 first; a Display P3 HEIC turned on its side keeps its colors); PNG, GIF and TIFF images and a HEIC with transparency are drawn losslessly")
    }

    private static func verifyOCRBatches(scanned: URL, directory: URL) async throws {
        let opens = Mutex(0)
        let extractor = TextExtractor(pdfBatchPageCount: 2, openOCRDocument: { url in
            opens.withLock { $0 += 1 }
            return CGPDFDocument(url as CFURL)
        })
        let first = try await extractor.extract(url: scanned, kind: .pdf)
        try require(opens.withLock { $0 } == 1 && first.pages.map(\.number) == [1, 2] &&
                    first.nextPage == 2 && first.totalPages == 3 && first.pages.allSatisfy { $0.text.isEmpty },
                    "Scanned pages did not share one batch handle or preserve empty page text/checkpoint")
        let second = try await extractor.extract(url: scanned, kind: .pdf, startingAt: 2)
        try require(opens.withLock { $0 } == 2 && second.pages.map(\.number) == [3] && second.nextPage == nil &&
                    second.pages.allSatisfy { $0.text.isEmpty }, "Next OCR batch reused an earlier handle or lost its final page")

        let embedded = directory.appendingPathComponent("Embedded text.pdf")
        defer { try? FileManager.default.removeItem(at: embedded) }
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        guard let context = CGContext(embedded as CFURL, mediaBox: &bounds, nil) else {
            throw Failure(message: "Cannot create embedded-text PDF")
        }
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 40, y: 700)
        let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        let text = NSAttributedString(string: "Synthetic embedded text", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ])
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        context.endPDFPage(); context.closePDF()
        let native = try await extractor.extract(url: embedded, kind: .pdf)
        try require(opens.withLock { $0 } == 2 && native.pages.count == 1 &&
                    native.pages[0].text.contains("Synthetic embedded text"), "Embedded text unnecessarily opened an OCR document or lost text")
        print("PASS: one lazy Core Graphics PDF open per OCR batch; next batch reopens; numbered page checkpoints and empty OCR text preserved; embedded text skips the OCR handle")
    }

    /// A court header, Bates number or signing envelope ID stamped onto a scan gives the
    /// page a text layer; the scan beneath it must still be recognized.
    private static func verifyStampedScan(directory: URL) async throws {
        let url = directory.appendingPathComponent("Stamped scan.pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &bounds, nil),
              let bitmap = CGContext(data: nil, width: 1_275, height: 1_650, bitsPerComponent: 8, bytesPerRow: 1_275 * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(message: "Cannot create stamped-scan PDF")
        }
        bitmap.setFillColor(CGColor(gray: 0.9, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 1_275, height: 1_650))
        bitmap.setFillColor(CGColor(gray: 0.1, alpha: 1))
        for row in 0..<3 { bitmap.fill(CGRect(x: 150, y: 1_300 - row * 80, width: 900, height: 30)) }
        guard let scan = bitmap.makeImage() else { throw Failure(message: "Cannot finish stamped-scan bitmap") }
        let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        func line(_ string: String, at point: CGPoint) {
            context.textPosition = point
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])), context)
        }
        let stamp = "Case 1:20-cv-01234 Document 12 Filed 01/02/20 Page 1 of 2"
        context.beginPDFPage(nil)
        context.draw(scan, in: bounds)
        line(stamp, at: CGPoint(x: 40, y: 770))
        context.endPDFPage()
        context.beginPDFPage(nil)
        line("Plain typed page with no scan beneath it", at: CGPoint(x: 40, y: 700))
        context.endPDFPage()
        context.closePDF()

        let recognized = "Quarterly harbor inspection report"
        let calls = Mutex(0)
        let extractor = TextExtractor(pdfBatchPageCount: 8, recognizeText: { _ in
            calls.withLock { $0 += 1 }
            return recognized
        })
        let result = try await extractor.extract(url: url, kind: .pdf)
        try require(result.pages.map(\.number) == [1, 2] && result.notice == nil && !result.requiresReview,
                    "Stamped scan lost a page or reported a notice: \(result.pages.map(\.number)) \(result.notice ?? "")")
        let first = result.pages[0].text, second = result.pages[1].text
        try require(first.contains(stamp) && first.contains(recognized),
                    "A stamped scan kept only its stamp, or lost the stamp: \(first.debugDescription)")
        guard let stampRange = first.range(of: stamp), let wordsRange = first.range(of: recognized) else {
            throw Failure(message: "A stamped scan lost its stamp or its recognized words: \(first.debugDescription)")
        }
        try require(stampRange.upperBound <= wordsRange.lowerBound,
                    "The recognized scan was saved before the stamp: \(first.debugDescription)")
        try require(second.contains("Plain typed page with no scan beneath it") && !second.contains(recognized),
                    "A plain text page was recognized as a scan: \(second.debugDescription)")
        try require(calls.withLock { $0 } == 1, "Recognition ran \(calls.withLock { $0 }) times; expected once, for the stamped scan only")
        print("PASS: a scanned page that carries only a text stamp is read as well (stamp kept, then the recognized scan; a plain text page is not recognized; recognition runs once)")
        try await verifyRecognizedWordsAreSavedOnce(directory: directory, scan: scan, stamp: stamp)
        try await verifyTypedPagesAreNotScans(directory: directory, scan: scan)
        try await verifyOnlyADrawnPictureMakesAScan(directory: directory)
        try await verifyRecognitionErrorKeepsTheStamp(stamped: url, scan: scan, directory: directory)
        try await verifyLargeImageSearchIsBounded(directory: directory)
    }

    private struct RecognitionFailure: Error {}

    private static func typeLine(_ string: String, at point: CGPoint, in context: CGContext) {
        context.textPosition = point
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        ])), context)
    }

    /// A synthetic Letter-size PDF, one closure per page.
    private static func drawnPDF(at url: URL, pages: [(CGContext, CGRect) -> Void]) throws {
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &bounds, nil) else {
            throw Failure(message: "Cannot create \(url.lastPathComponent)")
        }
        for page in pages {
            context.beginPDFPage(nil)
            page(context, bounds)
            context.endPDFPage()
        }
        context.closePDF()
    }

    /// PDFKit's own text for every page. The reader highlights a match only on a page
    /// whose saved text is identical to it.
    private static func ownText(of url: URL) throws -> [String] {
        guard let document = PDFDocument(url: url) else { throw Failure(message: "Cannot open \(url.lastPathComponent)") }
        return (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
    }

    /// A PDF written object by object, for layouts Core Graphics does not write: pages that
    /// share one resource list, forms that name each other, a page tree that loops.
    private static func handWrittenPDF(_ objects: [Data]) -> Data {
        var file = Data("%PDF-1.4\n".utf8)
        var offsets: [Int] = []
        for (index, body) in objects.enumerated() {
            offsets.append(file.count)
            file.append(Data("\(index + 1) 0 obj\n".utf8))
            file.append(body)
            file.append(Data("\nendobj\n".utf8))
        }
        let table = file.count
        file.append(Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8))
        for offset in offsets { file.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
        file.append(Data("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(table)\n%%EOF\n".utf8))
        return file
    }
    private static func pdfObject(_ text: String) -> Data { Data(text.utf8) }
    private static func pdfStream(_ entries: String, _ body: Data = Data()) -> Data {
        var object = Data("<< \(entries) /Length \(body.count) >>\nstream\n".utf8)
        object.append(body)
        object.append(Data("\nendstream".utf8))
        return object
    }
    private static let handWrittenFont = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"
    private static func handWrittenLine(_ string: String) -> String { "BT /T1 24 Tf 72 700 Td (\(string)) Tj ET" }

    /// Recognition reads the rendered page, typed words included. Words the page already
    /// holds must not be saved a second time: the page would be found twice, and Find
    /// highlights only on a page whose saved text is PDFKit's own.
    private static func verifyRecognizedWordsAreSavedOnce(directory: URL, scan: CGImage, stamp: String) async throws {
        let url = directory.appendingPathComponent("Typed over a picture.pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try drawnPDF(at: url, pages: [
            { context, bounds in
                context.draw(scan, in: bounds)
                typeLine("Quarterly Review", at: CGPoint(x: 40, y: 700), in: context)
                typeLine("Harbor Authority, November 2026", at: CGPoint(x: 40, y: 680), in: context)
            },
            { context, bounds in
                context.draw(scan, in: bounds)
                typeLine(stamp, at: CGPoint(x: 40, y: 770), in: context)
            }
        ])
        let own = try ownText(of: url)
        let body = "Quarterly harbor inspection report"
        // What recognition gives back. Page 1: its own two lines, in other case and spacing.
        // Page 2: its stamp the same way, a mark with no letters, then the scan's words.
        let readBack = ["QUARTERLY REVIEW\nHarbor Authority,November  2026",
                        "CASE 1:20-CV-01234 Document 12  Filed 01/02/20 Page 1 of 2\n\u{2022}\n" + body]
        let calls = Mutex(0)
        let extractor = TextExtractor(pdfBatchPageCount: 8, recognizeText: { _ in
            let call = calls.withLock { count in count += 1; return count }
            return call <= readBack.count ? readBack[call - 1] : "Unexpected recognition"
        })
        let result = try await extractor.extract(url: url, kind: .pdf)
        try require(own.count == 2 && own[0].contains("Quarterly Review") && own[0].contains("Harbor Authority, November 2026") &&
                    own[1].contains(stamp) && result.pages.map(\.number) == [1, 2] && calls.withLock { $0 } == 2,
                    "The typed-over-a-picture pages were not both recognized once: \(own) \(result.pages.map(\.number)) \(calls.withLock { $0 })")
        try require(result.pages[0].text == own[0],
                    "A typed page over a picture was saved with its words twice, so Find cannot highlight on it: \(result.pages[0].text.debugDescription)")
        try require(result.pages[1].text == own[1] + "\n" + body,
                    "A stamp that recognition read back was saved twice, or the scan's words were lost: \(result.pages[1].text.debugDescription)")
        print("PASS: a typed page over a picture keeps exactly its own text (words that recognition reads back are not saved twice; a stamp read back is saved once, then the scan's words)")
    }

    /// The two bounds of the stamped-scan rule: at most 200 characters of text, and a
    /// picture with at least the page's size in pixels.
    private static func verifyTypedPagesAreNotScans(directory: URL, scan: CGImage) async throws {
        let url = directory.appendingPathComponent("Typed pages with pictures.pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let logo = try bitmap(width: 600, height: 400, gray: 0.4)
        let prose = (1...6).map { "Line \($0): the harbor authority inspects every pier, mooring and ferry ramp each quarter." }
        try drawnPDF(at: url, pages: [
            { context, bounds in
                context.draw(scan, in: bounds)
                for (row, text) in prose.enumerated() {
                    typeLine(text, at: CGPoint(x: 40, y: 700 - CGFloat(row) * 16), in: context)
                }
            },
            { context, _ in
                context.draw(logo, in: CGRect(x: 40, y: 700, width: 90, height: 60))
                typeLine("Thank you for your order.", at: CGPoint(x: 40, y: 640), in: context)
                typeLine("Order 48213, paid in full.", at: CGPoint(x: 40, y: 620), in: context)
            }
        ])
        let own = try ownText(of: url)
        let calls = Mutex(0)
        let extractor = TextExtractor(pdfBatchPageCount: 8, recognizeText: { _ in
            calls.withLock { $0 += 1 }
            return "Quarterly harbor inspection report"
        })
        let result = try await extractor.extract(url: url, kind: .pdf)
        let limit = TextExtractor.stampedPageCharacterLimit
        func characters(_ text: String) -> Int { text.trimmingCharacters(in: .whitespacesAndNewlines).count }
        try require(own.count == 2 && characters(own[0]) > 2 * limit && (1...limit).contains(characters(own[1])) &&
                    result.pages.map(\.number) == [1, 2],
                    "The typed pages are not the lengths this check needs: \(own.map(characters)) \(result.pages.map(\.number))")
        try require(result.pages[0].text == own[0],
                    "A page with more than \(limit) characters over a full-page picture was recognized as a scan: \(result.pages[0].text.debugDescription)")
        try require(result.pages[1].text == own[1],
                    "A short typed page with a 600x400 logo drawn 90x60 points was recognized as a scan: \(result.pages[1].text.debugDescription)")
        try require(calls.withLock { $0 } == 0, "Recognition ran \(calls.withLock { $0 }) times on typed pages; expected none")
        print("PASS: a typed page with a picture is not read as a scan (more than 200 characters over a full-page picture, and a short page with a 600x400 logo drawn small, keep their own text with no recognition)")
    }

    /// Pages often share one resource list. A picture another page draws must not make
    /// this page a scan.
    private static func verifyOnlyADrawnPictureMakesAScan(directory: URL) async throws {
        let url = directory.appendingPathComponent("Shared resources.pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        // Both pages inherit the page tree's resource list, which holds a picture of exactly
        // the page's size at 72 pixels per inch. Only page 1 draws it.
        try handWrittenPDF([
            pdfObject("<< /Type /Catalog /Pages 2 0 R >>"),
            pdfObject("<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] /Resources 5 0 R >>"),
            pdfObject("<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>"),
            pdfObject("<< /Type /Page /Parent 2 0 R /Contents 7 0 R >>"),
            pdfObject("<< /Font << /T1 8 0 R >> /XObject << /Im0 9 0 R >> >>"),
            pdfStream("", Data(("q 612 0 0 792 0 0 cm /Im0 Do Q " + handWrittenLine("Annual report cover")).utf8)),
            pdfStream("", Data(handWrittenLine("Chapter 2").utf8)),
            pdfObject(handWrittenFont),
            pdfStream("/Type /XObject /Subtype /Image /Width 612 /Height 792 /ColorSpace /DeviceGray /BitsPerComponent 1",
                      Data(repeating: 0xFF, count: 77 * 792))
        ]).write(to: url)
        let own = try ownText(of: url)
        let words = "Quarterly harbor inspection report"
        let calls = Mutex(0)
        let extractor = TextExtractor(pdfBatchPageCount: 8, recognizeText: { _ in
            calls.withLock { $0 += 1 }
            return words
        })
        let result = try await extractor.extract(url: url, kind: .pdf)
        try require(own.count == 2 && own[0].contains("Annual report cover") && own[1].contains("Chapter 2") &&
                    result.pages.map(\.number) == [1, 2],
                    "The shared-resources PDF was not read as two typed pages: \(own) \(result.pages.map(\.number))")
        try require(result.pages[0].text == own[0] + "\n" + words,
                    "A page that draws a page-size picture from an inherited resource list was not recognized: \(result.pages[0].text.debugDescription)")
        try require(result.pages[1].text == own[1],
                    "A page that draws only text was recognized as a scan because of a picture another page draws: \(result.pages[1].text.debugDescription)")
        try require(calls.withLock { $0 } == 1, "Recognition ran \(calls.withLock { $0 }) times; expected once, for the page that draws the picture")
        print("PASS: only a picture the page itself draws makes it a scan (two pages share one resource list; the page that draws the page-size picture is recognized, the page that draws only text is not)")
    }

    /// Before stamped pages were recognized, a page with text could not fail a PDF. A
    /// recognition error there must cost only the recognized words.
    private static func verifyRecognitionErrorKeepsTheStamp(stamped: URL, scan: CGImage, directory: URL) async throws {
        let own = try ownText(of: stamped)
        let calls = Mutex(0)
        let failing = TextExtractor(pdfBatchPageCount: 8, recognizeText: { _ in
            calls.withLock { $0 += 1 }
            throw RecognitionFailure()
        })
        let result: ExtractionResult
        do {
            result = try await failing.extract(url: stamped, kind: .pdf)
        } catch {
            throw Failure(message: "A recognition error on a stamped page failed the whole PDF: \(error)")
        }
        try require(own.count == 2 && result.pages.map(\.number) == [1, 2] && result.notice == nil && !result.requiresReview,
                    "A recognition error on a stamped page lost a page or reported a notice: \(result.pages.map(\.number)) \(result.notice ?? "")")
        try require(result.pages[0].text == own[0],
                    "A stamped page did not keep exactly its stamp when recognition failed: \(result.pages[0].text.debugDescription)")
        try require(result.pages[1].text == own[1],
                    "The page after a failed recognition was not read: \(result.pages[1].text.debugDescription)")
        try require(calls.withLock { $0 } == 1, "Recognition ran \(calls.withLock { $0 }) times; expected once, for the stamped page")

        // Stopping is not a recognition error. A recognizer may report its own error when
        // the read is stopped, or throw the cancellation itself: both must end the read.
        let stopping = TextExtractor(pdfBatchPageCount: 8, recognizeText: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw RecognitionFailure()
        })
        if case .success = await Task(operation: { try await stopping.extract(url: stamped, kind: .pdf) }).result {
            throw Failure(message: "A read stopped during recognition of a stamped page carried on")
        }
        let cancelling = TextExtractor(pdfBatchPageCount: 8, recognizeText: { _ in throw CancellationError() })
        do {
            _ = try await cancelling.extract(url: stamped, kind: .pdf)
            throw Failure(message: "A cancellation thrown by recognition of a stamped page was hidden")
        } catch is CancellationError { }

        // A scanned page with no text of its own has nothing to fall back on: as before.
        let bare = directory.appendingPathComponent("Scan with no text.pdf")
        defer { try? FileManager.default.removeItem(at: bare) }
        try drawnPDF(at: bare, pages: [{ context, bounds in context.draw(scan, in: bounds) }])
        do {
            _ = try await failing.extract(url: bare, kind: .pdf)
            throw Failure(message: "A recognition error on a scanned page with no text was hidden")
        } catch is RecognitionFailure { }
        print("PASS: a recognition error on a stamped page keeps its stamp and the rest of the PDF is still read (a stopped read still stops; a scanned page with no text of its own still reports the error)")
    }

    /// A PDF is untrusted input. Forms can name each other, so the search for a scanned
    /// picture must look at each one once and stop at a fixed number.
    private static func verifyLargeImageSearchIsBounded(directory: URL) async throws {
        let url = directory.appendingPathComponent("Forms that name each other.pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let budget = TextExtractor.largeImageSearchBudget
        let tangled = 12, crowded = 300
        // Page 1 draws 12 forms whose resource list is the page's own, so each names all 12.
        // Page 2 draws 300 separate forms. No form draws anything, and there is no picture.
        var objects = [
            pdfObject("<< /Type /Catalog /Pages 2 0 R >>"),
            pdfObject("<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] >>"),
            pdfObject("<< /Type /Page /Parent 2 0 R /Resources 5 0 R /Contents 6 0 R >>"),
            pdfObject("<< /Type /Page /Parent 2 0 R /Resources 7 0 R /Contents 8 0 R >>"),
            pdfObject("<< /Font << /T1 9 0 R >> /XObject << "
                      + (0..<tangled).map { "/Fm\($0) \(10 + $0) 0 R" }.joined(separator: " ") + " >> >>"),
            pdfStream("", Data(((0..<tangled).map { "/Fm\($0) Do" }.joined(separator: " ") + " "
                                + handWrittenLine("Twelve forms that name each other")).utf8)),
            pdfObject("<< /Font << /T1 9 0 R >> /XObject << "
                      + (0..<crowded).map { "/Fn\($0) \(10 + tangled + $0) 0 R" }.joined(separator: " ") + " >> >>"),
            pdfStream("", Data(((0..<crowded).map { "/Fn\($0) Do" }.joined(separator: " ") + " "
                                + handWrittenLine("Three hundred small forms")).utf8)),
            pdfObject(handWrittenFont)
        ]
        objects += (0..<tangled).map { _ in pdfStream("/Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources 5 0 R") }
        objects += (0..<crowded).map { _ in pdfStream("/Type /XObject /Subtype /Form /BBox [0 0 1 1]") }
        try handWrittenPDF(objects).write(to: url)
        guard let document = CGPDFDocument(url as CFURL), let first = document.page(at: 1),
              let second = document.page(at: 2) else { throw Failure(message: "Cannot open the form-graph PDF") }
        let firstSearch = TextExtractor.largeImageSearch(first), secondSearch = TextExtractor.largeImageSearch(second)
        try require(crowded > budget && firstSearch == TextExtractor.LargeImageSearch(found: false, inspected: tangled),
                    "\(tangled) forms that name each other were looked at \(firstSearch.inspected) times; expected once each, and never more than \(budget)")
        try require(secondSearch == TextExtractor.LargeImageSearch(found: false, inspected: budget),
                    "A page that draws \(crowded) forms had \(secondSearch.inspected) looked at; the search must stop at \(budget)")

        let own = try ownText(of: url)
        let calls = Mutex(0)
        let extractor = TextExtractor(pdfBatchPageCount: 8, recognizeText: { _ in
            calls.withLock { $0 += 1 }
            return "Quarterly harbor inspection report"
        })
        let result = try await extractor.extract(url: url, kind: .pdf)
        try require(own.count == 2 && own[0].contains("Twelve forms that name each other") && own[1].contains("Three hundred small forms") &&
                    result.pages.map(\.text) == own && result.notice == nil && calls.withLock { $0 } == 0,
                    "Pages of forms with no picture were not read as ordinary text pages: \(result.pages.map(\.text)) \(calls.withLock { $0 })")

        // A damaged page tree whose /Parent chain loops, with no resource list anywhere.
        let loop = directory.appendingPathComponent("Looping page tree.pdf")
        defer { try? FileManager.default.removeItem(at: loop) }
        try handWrittenPDF([
            pdfObject("<< /Type /Catalog /Pages 2 0 R >>"),
            pdfObject("<< /Type /Pages /Kids [3 0 R] /Count 1 /Parent 2 0 R >>"),
            pdfObject("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>"),
            pdfStream("", Data("0 0 m 10 10 l S".utf8))
        ]).write(to: loop)
        guard let looping = CGPDFDocument(loop as CFURL), let lost = looping.page(at: 1) else {
            throw Failure(message: "Cannot open the looping page tree PDF")
        }
        try require(TextExtractor.largeImageSearch(lost) == TextExtractor.LargeImageSearch(found: false, inspected: 0),
                    "A page tree that loops did not end as a page with no picture")

        // Every form that shares a list reads it again, and a list can name one form any
        // number of times, so the entries read have a budget as well. Page 1 is the most an
        // honest page asks for: 254 forms share a list that names them and one more form,
        // which holds a page-size picture. Page 2 draws 200 forms that share a list of 5,200
        // names, 5,000 of them for the same form.
        let shared = directory.appendingPathComponent("Forms that share one list.pdf")
        defer { try? FileManager.default.removeItem(at: shared) }
        let entryBudget = TextExtractor.largeImageSearchEntryBudget
        let honest = budget - 2, repeating = 200, aliases = 5_000
        let honestNames = (0..<honest).map { "/Fm\($0) \(12 + $0) 0 R" }.joined(separator: " ")
        let honestDraws = (0..<honest).map { "/Fm\($0) Do" }.joined(separator: " ")
        let repeatingNames = (0..<repeating).map { "/Fn\($0) \(12 + honest + $0) 0 R" }.joined(separator: " ")
        let aliasNames = (0..<aliases).map { "/A\($0) \(12 + honest) 0 R" }.joined(separator: " ")
        let repeatingDraws = (0..<repeating).map { "/Fn\($0) Do" }.joined(separator: " ")
        var sharing = [
            pdfObject("<< /Type /Catalog /Pages 2 0 R >>"),
            pdfObject("<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] >>"),
            pdfObject("<< /Type /Page /Parent 2 0 R /Resources 5 0 R /Contents 6 0 R >>"),
            pdfObject("<< /Type /Page /Parent 2 0 R /Resources 7 0 R /Contents 8 0 R >>"),
            pdfObject("<< /Font << /T1 9 0 R >> /XObject << /Deep 10 0 R \(honestNames) >> >>"),
            pdfStream("", Data("\(honestDraws) \(handWrittenLine("Forms that share one list"))".utf8)),
            pdfObject("<< /Font << /T1 9 0 R >> /XObject << \(repeatingNames) \(aliasNames) >> >>"),
            pdfStream("", Data("\(repeatingDraws) \(handWrittenLine("One form under five thousand names"))".utf8)),
            pdfObject(handWrittenFont),
            pdfStream("/Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources << /XObject << /Im0 11 0 R >> >>"),
            pdfStream("/Type /XObject /Subtype /Image /Width 612 /Height 792 /ColorSpace /DeviceGray /BitsPerComponent 1",
                      Data(repeating: 0xFF, count: 77 * 792))
        ]
        sharing += (0..<honest).map { _ in pdfStream("/Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources 5 0 R") }
        sharing += (0..<repeating).map { _ in pdfStream("/Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources 7 0 R") }
        try handWrittenPDF(sharing).write(to: shared)
        guard let sharedDocument = CGPDFDocument(shared as CFURL), let honestPage = sharedDocument.page(at: 1),
              let repeatingPage = sharedDocument.page(at: 2) else { throw Failure(message: "Cannot open the shared-list PDF") }
        let honestWork = TextExtractor.largeImageSearchWork(honestPage)
        let repeatingWork = TextExtractor.largeImageSearchWork(repeatingPage)
        try require(honestWork.search == TextExtractor.LargeImageSearch(found: true, inspected: budget) &&
                    honestWork.entriesRead == honest * (honest + 1) + 1 && honestWork.entriesRead <= entryBudget,
                    "\(honest) forms that share a list naming a form with a page-size picture: \(honestWork.search), \(honestWork.entriesRead) entries read; expected the picture found within \(entryBudget)")
        try require(repeating * (repeating + aliases) > entryBudget && repeatingWork.entriesRead == entryBudget,
                    "\(repeating) forms that share one list of \(repeating + aliases) names had \(repeatingWork.entriesRead) entries of it read; the search must stop at \(entryBudget)")
        try require(repeatingWork.search == TextExtractor.LargeImageSearch(found: false, inspected: repeating),
                    "\(repeating) forms that share one list with no picture: \(repeatingWork.search); expected each looked at once and no picture")
        let sharedOwn = try ownText(of: shared)
        let sharedResult = try await extractor.extract(url: shared, kind: .pdf)
        try require(sharedOwn.count == 2 && sharedOwn[0].contains("Forms that share one list") &&
                    sharedOwn[1].contains("One form under five thousand names") && sharedResult.notice == nil &&
                    sharedResult.pages.map(\.text) == [sharedOwn[0] + "\nQuarterly harbor inspection report", sharedOwn[1]] &&
                    calls.withLock { $0 } == 1,
                    "The shared-list pages were not read as one scan and one ordinary text page: \(sharedResult.pages.map(\.text)) \(calls.withLock { $0 })")
        print("PASS: looking for a scanned picture in a page stays bounded (12 forms that name each other are looked at once each; a page of 300 forms stops at 256; a page tree that loops ends; 200 forms that share a list of 5,200 names stop at 65,536 entries read; 254 forms that share a list still reach the picture one more form holds)")
    }
}
