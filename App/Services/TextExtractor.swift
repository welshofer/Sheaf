import Foundation
import CoreGraphics
import PDFKit
import Vision
import SheafCore

struct ExtractionResult: Sendable {
    static let noReadableTextNotice = "No readable text found. You can still find this PDF by its title, notes, and tags."

    let pages: [ExtractedPage]
    let notice: String?
    /// Informational notices, including no text detected, are successful indexing outcomes.
    var requiresReview: Bool = false
    var totalPages: Int = 1
    /// Zero-based start of the next batch; nil means complete or stopped with a notice.
    var nextPage: Int? = nil
}

protocol TextExtracting: Sendable {
    func extract(url: URL, kind: DocumentKind, startingAt: Int,
                 indexedTextBytes: Int) async throws -> ExtractionResult
}

/// Serial extraction keeps memory bounded and keeps PDF/OCR work off the main actor.
actor TextExtractor: TextExtracting {
    private let pdfBatchPageCount: Int
    private let maximumPDFTextBytes: Int
    private let openOCRDocument: @Sendable (URL) -> CGPDFDocument?
    private let recognizeText: @Sendable (CGImage) async throws -> String

    /// A page whose embedded text is at most this many characters, and which draws a
    /// large image, is also recognized: a scan with a stamped header keeps its words.
    static let stampedPageCharacterLimit = 200

    init(pdfBatchPageCount: Int? = nil, maximumPDFTextBytes: Int = 32 * 1_024 * 1_024,
         openOCRDocument: @escaping @Sendable (URL) -> CGPDFDocument? = { CGPDFDocument($0 as CFURL) },
         recognizeText: @escaping @Sendable (CGImage) async throws -> String = { try await TextExtractor.recognizedText(in: $0) }) {
        #if os(iOS)
        self.pdfBatchPageCount = max(1, pdfBatchPageCount ?? 2)
        #else
        self.pdfBatchPageCount = max(1, pdfBatchPageCount ?? 8)
        #endif
        self.maximumPDFTextBytes = max(1, maximumPDFTextBytes)
        self.openOCRDocument = openOCRDocument
        self.recognizeText = recognizeText
    }

    /// PDF batches release PDFKit objects between checkpoints. Only text crosses the actor boundary.
    func extract(url: URL, kind: DocumentKind, startingAt: Int = 0,
                 indexedTextBytes: Int = 0) async throws -> ExtractionResult {
        try Task.checkCancellation()
        switch kind {
        case .video:
            return ExtractionResult(pages: [], notice: "Video saved. Search by title, context, and tags.")
        case .text, .bookmark:
            let decoded = try BoundedTextDecoder.read(url, maximumBytes: DerivedIndex.maximumTextBytes)
            return ExtractionResult(pages: [ExtractedPage(number: 1, text: decoded.text)],
                notice: decoded.truncated ? "Indexed the first 32 MB of text. The complete original is preserved." : nil,
                requiresReview: decoded.truncated)
        case .image:
            let request = Self.makeTextRequest()
            let observations = try await request.perform(on: url)
            let text = observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            return ExtractionResult(pages: [ExtractedPage(number: 1, text: text)], notice: nil)
        case .pdf:
            guard let document = PDFDocument(url: url) else { throw ExtractionError.unreadablePDF }
            guard !document.isLocked else { throw ExtractionError.lockedPDF }
            guard document.pageCount > 0 else { throw ExtractionError.invalidPDF }
            guard (0...document.pageCount).contains(startingAt), indexedTextBytes >= 0 else {
                throw ExtractionError.invalidCheckpoint
            }
            var pages: [ExtractedPage] = []
            var unreadablePages: [Int] = []
            // Open lazily for scanned pages and keep it only for this batch.
            // The next extract invocation must reopen the current source.
            var ocrDocument: CGPDFDocument?
            var remainingBytes = max(0, maximumPDFTextBytes - indexedTextBytes)
            let end = min(document.pageCount, startingAt + pdfBatchPageCount)
            for index in startingAt..<end {
                try Task.checkCancellation()
                let (embedded, drawsLargeImage) = autoreleasepool {
                    let page = document.page(at: index)
                    let embedded = page?.string ?? ""
                    let trimmed = embedded.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Only a short text layer is worth checking: a scan stamped with a
                    // court header, a Bates number or a signing envelope ID.
                    guard !trimmed.isEmpty, trimmed.count <= Self.stampedPageCharacterLimit,
                          let pageRef = page?.pageRef else { return (embedded, false) }
                    return (embedded, Self.drawsLargeImage(pageRef))
                }
                let text: String
                if drawsLargeImage {
                    // The stamp is not the page: recognize the scan beneath it too. If the
                    // page cannot be rendered or recognized, the stamp is still worth keeping.
                    if ocrDocument == nil { ocrDocument = openOCRDocument(url) }
                    if let ocrDocument,
                       let image = autoreleasepool(invoking: { Self.renderPage(document: ocrDocument, number: index + 1) }) {
                        let recognized: String
                        do {
                            recognized = try await recognizeText(image)
                        } catch {
                            // Stopping is not a failed page. Vision reports its own error when stopped.
                            if Task.isCancelled || error is CancellationError { throw error }
                            recognized = ""
                        }
                        text = Self.stampedPageText(embedded: embedded, recognized: recognized)
                    } else {
                        text = embedded
                    }
                } else if !embedded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = embedded
                } else {
                    if ocrDocument == nil { ocrDocument = openOCRDocument(url) }
                    guard let ocrDocument,
                          let image = autoreleasepool(invoking: { Self.renderPage(document: ocrDocument, number: index + 1) }) else {
                        // One damaged page object must not fail the whole document. Index the
                        // page empty and report it with this batch; the caller accumulates
                        // review across batches (actor re-entrancy and relaunch make per-URL
                        // state here unreliable).
                        unreadablePages.append(index + 1)
                        pages.append(ExtractedPage(number: index + 1, text: ""))
                        continue
                    }
                    text = try await recognizeText(image)
                }
                try Task.checkCancellation()
                let bytes = text.utf8.count
                if bytes > remainingBytes {
                    // The search store currently retains extracted text in memory. Bound text,
                    // not page count, until the persistent full-text index replaces that store.
                    pages.append(ExtractedPage(number: index + 1, text: utf8Prefix(text, bytes: remainingBytes)))
                    let size = ByteCountFormatter.string(fromByteCount: Int64(maximumPDFTextBytes), countStyle: .memory)
                    // "extracted-text limit" stays: the sync harness's text-budget check looks for it.
                    return ExtractionResult(pages: pages,
                        notice: "Sheaf stopped reading text on page \(index + 1) of \(document.pageCount) at the \(size) extracted-text limit. The rest of the PDF is unchanged and still opens.",
                        requiresReview: true,
                        totalPages: document.pageCount)
                }
                remainingBytes -= bytes
                pages.append(ExtractedPage(number: index + 1, text: text))
            }
            let nextPage = end < document.pageCount ? end : nil
            guard unreadablePages.isEmpty else {
                let list = unreadablePages.map(String.init).joined(separator: ", ")
                return ExtractionResult(pages: pages,
                    notice: "\(unreadablePages.count == 1 ? "Page" : "Pages") \(list) could not be read for search. The other pages can be searched.",
                    requiresReview: true,
                    totalPages: document.pageCount,
                    nextPage: nextPage)
            }
            return ExtractionResult(pages: pages, notice: nil, totalPages: document.pageCount, nextPage: nextPage)
        }
    }

    /// Vision's default model is English-centric. Ask for the user's preferred
    /// languages, keeping only those this request supports, and let the request
    /// confirm the language per image. Vision's defaults remain the fallback.
    nonisolated static func makeTextRequest() -> RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        let supported = request.supportedRecognitionLanguages
        var chosen: [Locale.Language] = []
        for wanted in Locale.preferredLanguages.map({ Locale.Language(identifier: $0) }) {
            guard let code = wanted.languageCode else { continue }
            // "fr-CA" should still select French; "zh-Hans-US" must keep its script.
            let match = supported.first { $0 == wanted }
                ?? supported.first { $0.languageCode == code && $0.script == wanted.script }
                ?? supported.first { $0.languageCode == code }
            if let match, !chosen.contains(match) { chosen.append(match) }
        }
        if !chosen.isEmpty { request.recognitionLanguages = chosen }
        return request
    }

    nonisolated static func recognizedText(in image: CGImage) async throws -> String {
        let observations = try await makeTextRequest().perform(on: image)
        return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    /// The page's own text, then the recognized lines it does not already hold. The page
    /// is rendered whole, so recognition reads its typed words a second time. A page that
    /// gains nothing keeps exactly PDFKit's text, which Find needs to highlight a match.
    nonisolated static func stampedPageText(embedded: String, recognized: String) -> String {
        let own = lettersAndDigits(embedded)
        let added = recognized.split(whereSeparator: \.isNewline).filter { line in
            let words = lettersAndDigits(line)
            return !words.isEmpty && !own.contains(words)
        }
        return added.isEmpty ? embedded : embedded + "\n" + added.joined(separator: "\n")
    }

    /// Letters and digits only, case folded: how a recognized line is compared with typed text.
    private nonisolated static func lettersAndDigits(_ text: some StringProtocol) -> String {
        String(text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber })
    }

    /// What `largeImageSearch` decided, and how many XObjects it looked at to decide.
    struct LargeImageSearch: Sendable, Equatable {
        let found: Bool
        let inspected: Int
    }

    /// The most XObjects one page's search looks at. A PDF is untrusted input and its forms
    /// can name each other without end; past this the page is read as its own text.
    static let largeImageSearchBudget = 256

    /// The most entries one page's search reads from forms' XObject lists. Every form that
    /// shares a list reads it again, and a list can name one XObject any number of times, so
    /// the entries are counted as well as the XObjects. This is enough for each XObject in
    /// the budget to name every other; past it no more entries are read.
    static let largeImageSearchEntryBudget = largeImageSearchBudget * largeImageSearchBudget

    /// True when the page draws an image, or draws a form that holds one, with at least the
    /// page's width and height in pixels at 72 per inch: a scanned page. This is the image's
    /// pixel size, not the size it is drawn at, so a picture with that many pixels still
    /// counts when it is drawn small.
    nonisolated static func drawsLargeImage(_ page: CGPDFPage) -> Bool { largeImageSearch(page).found }

    nonisolated static func largeImageSearch(_ page: CGPDFPage) -> LargeImageSearch { largeImageSearchWork(page).search }

    /// The search, with the number of entries it read from forms' XObject lists to decide.
    nonisolated static func largeImageSearchWork(_ page: CGPDFPage) -> (search: LargeImageSearch, entriesRead: Int) {
        let bounds = page.getBoxRect(.cropBox)
        let long = Double(max(bounds.width, bounds.height)), short = Double(min(bounds.width, bounds.height))
        // Resources may be inherited from the page tree. A damaged tree can loop or run long.
        var node = page.dictionary, resources: CGPDFDictionaryRef?
        var ancestors = Set<CGPDFDictionaryRef>()
        for _ in 0..<32 {
            guard let current = node, ancestors.insert(current).inserted else { break }
            if let found = dictionary(current, "Resources") { resources = found; break }
            node = dictionary(current, "Parent")
        }
        guard long > 0, short > 0, let resources, let objects = dictionary(resources, "XObject") else {
            return (LargeImageSearch(found: false, inspected: 0), 0)
        }
        // Pages often share one resource list, so start from what this page's own content
        // draws. Each XObject is looked at once, and no more than the budget are queued. A
        // form's list is read again by every form that shares it, so its entries are counted.
        var queue: [(stream: CGPDFStreamRef, depth: Int)] = []
        var seen = Set<CGPDFStreamRef>()
        for name in drawnXObjectNames(page, limit: largeImageSearchBudget) {
            var stream: CGPDFStreamRef?
            if CGPDFDictionaryGetStream(objects, name, &stream), let stream, seen.insert(stream).inserted {
                queue.append((stream, 0))
            }
        }
        var inspected = 0, entriesRead = 0
        while inspected < queue.count {
            let (stream, depth) = queue[inspected]
            inspected += 1
            guard let header = CGPDFStreamGetDictionary(stream) else { continue }
            var subtype: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(header, "Subtype", &subtype), let subtype else { continue }
            switch String(cString: subtype) {
            case "Image":
                var width: CGPDFInteger = 0, height: CGPDFInteger = 0
                guard CGPDFDictionaryGetInteger(header, "Width", &width),
                      CGPDFDictionaryGetInteger(header, "Height", &height) else { continue }
                let imageLong = Double(max(width, height)), imageShort = Double(min(width, height))
                if imageLong >= long && imageShort >= short { return (LargeImageSearch(found: true, inspected: inspected), entriesRead) }
            case "Form":
                // Follow a form's own XObjects, four levels deep at most.
                guard depth < 3, let nested = dictionary(header, "Resources"),
                      let children = dictionary(nested, "XObject") else { continue }
                CGPDFDictionaryApplyBlock(children, { _, object, _ in
                    guard queue.count < largeImageSearchBudget, entriesRead < largeImageSearchEntryBudget else { return false }
                    entriesRead += 1
                    var child: CGPDFStreamRef?
                    if CGPDFObjectGetValue(object, .stream, &child), let child, seen.insert(child).inserted {
                        queue.append((child, depth + 1))
                    }
                    return true
                }, nil)
            default:
                continue
            }
        }
        return (LargeImageSearch(found: false, inspected: inspected), entriesRead)
    }

    /// The XObject names the page's own content stream draws with `Do`: each once, in the
    /// order first drawn, and no more than `limit` of them.
    private nonisolated static func drawnXObjectNames(_ page: CGPDFPage, limit: Int) -> [[CChar]] {
        struct Names { var list: [[CChar]] = []; var seen = Set<[CChar]>(); let limit: Int }
        guard let table = CGPDFOperatorTableCreate() else { return [] }
        defer { CGPDFOperatorTableRelease(table) }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            var name: UnsafePointer<CChar>?
            guard let names = info?.assumingMemoryBound(to: Names.self), names.pointee.list.count < names.pointee.limit,
                  CGPDFScannerPopName(scanner, &name), let name else { return }
            // The name's own bytes, so a name that is not UTF-8 still finds its XObject.
            let bytes = Array(UnsafeBufferPointer(start: name, count: strlen(name) + 1))
            if names.pointee.seen.insert(bytes).inserted { names.pointee.list.append(bytes) }
            if names.pointee.list.count >= names.pointee.limit { CGPDFScannerStop(scanner) }
        }
        let content = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(content) }
        var names = Names(limit: limit)
        withUnsafeMutablePointer(to: &names) { pointer in
            let scanner = CGPDFScannerCreate(content, table, pointer)
            CGPDFScannerScan(scanner)
            CGPDFScannerRelease(scanner)
        }
        return names.list
    }

    private nonisolated static func dictionary(_ parent: CGPDFDictionaryRef, _ key: String) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(parent, key, &value) ? value : nil
    }

    private func utf8Prefix(_ text: String, bytes: Int) -> String {
        var data = Data(text.utf8.prefix(bytes))
        // A byte budget can end inside a Unicode scalar. Never store broken UTF-8.
        while !data.isEmpty {
            if let prefix = String(data: data, encoding: .utf8) { return prefix }
            data.removeLast()
        }
        return ""
    }

    private nonisolated static func renderPage(document: CGPDFDocument, number: Int) -> CGImage? {
        guard let page = document.page(at: number) else { return nil }
        let bounds = page.getBoxRect(.cropBox)
        // The drawing transform applies the page's /Rotate; give it a bitmap of
        // the rotated shape so landscape scans are not letterboxed before OCR.
        let rotated = page.rotationAngle % 180 != 0
        let boxWidth = Double(rotated ? bounds.height : bounds.width), boxHeight = Double(rotated ? bounds.width : bounds.height)
        guard let rasterSize = PDFOCRRasterSize(width: boxWidth, height: boxHeight) else {
            return nil // Extraction reports the existing recoverable invalidPDF error.
        }
        let width = rasterSize.width
        let height = rasterSize.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    enum ExtractionError: LocalizedError {
        case lockedPDF, unreadablePDF, invalidPDF, unsupportedEncoding, invalidCheckpoint
        var errorDescription: String? {
            switch self {
            case .lockedPDF: "This PDF is password-protected, so Sheaf can't read its text for search. You can still open it and enter its password."
            case .unreadablePDF: "Sheaf couldn't make sense of this file as a PDF, so its text can't be searched. The file in your folder is unchanged."
            case .invalidPDF: "This PDF has no page Sheaf can read, so its text can't be searched. The file in your folder is unchanged."
            case .unsupportedEncoding: "Sheaf couldn't tell how this file's text is encoded, so its text can't be searched. The file in your folder is unchanged."
            case .invalidCheckpoint: "Sheaf's saved place in this PDF no longer fits it. Choose Read this PDF again to read it from the first page."
            }
        }
    }
}

/// Decodes bounded chunks; only the retained UTF-8 prefix and one input chunk live
/// at once. BOM-less UTF-16 requires an alternating-null signal, not just failed
/// UTF-8. A partial final scalar is carried to the next read.
enum BoundedTextDecoder {
    struct Result: Sendable { let text: String; let truncated: Bool; let bytesRead: Int }

    static func read(_ url: URL, maximumBytes: Int, chunkBytes: Int = 65_536,
                     choice: TextDecodingChoice = .automatic) throws -> Result {
        try Task.checkCancellation()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 1_024) ?? Data()
        let encoding: String.Encoding, offset: UInt64
        if let selected = choice.encoding {
            encoding = selected
            if selected == .utf16LittleEndian && header.starts(with: [0xff, 0xfe]) { offset = 2 }
            else if selected == .utf16BigEndian && header.starts(with: [0xfe, 0xff]) { offset = 2 }
            else if selected == .utf8 && header.starts(with: [0xef, 0xbb, 0xbf]) { offset = 3 }
            else { offset = 0 }
        } else if header.starts(with: [0xff, 0xfe]) { encoding = .utf16LittleEndian; offset = 2 }
        else if header.starts(with: [0xfe, 0xff]) { encoding = .utf16BigEndian; offset = 2 }
        else if header.starts(with: [0xef, 0xbb, 0xbf]) { encoding = .utf8; offset = 3 }
        else if let identified = identifiedUTF16(header) { encoding = identified; offset = 0 }
        else {
            guard !header.contains(0) else { throw TextExtractor.ExtractionError.unsupportedEncoding }
            encoding = .utf8; offset = 0
        }
        return try decode(handle, encoding: encoding, header: header, offset: Int(offset),
                          maximumBytes: maximumBytes, chunkBytes: chunkBytes)
    }

    private static func identifiedUTF16(_ sample: Data) -> String.Encoding? {
        let pairs = sample.count / 2
        guard pairs >= 4 else { return nil }
        var evenNulls = 0, oddNulls = 0
        for pair in 0..<pairs {
            if sample[pair * 2] == 0 { evenNulls += 1 }
            if sample[pair * 2 + 1] == 0 { oddNulls += 1 }
        }
        if evenNulls * 10 >= pairs * 6 && oddNulls * 10 <= pairs { return .utf16BigEndian }
        if oddNulls * 10 >= pairs * 6 && evenNulls * 10 <= pairs { return .utf16LittleEndian }
        return nil
    }

    private static func decode(_ handle: FileHandle, encoding: String.Encoding, header: Data, offset: Int,
                               maximumBytes: Int, chunkBytes: Int) throws -> Result {
        var output = "", retained = 0, bytesRead = header.count, pending = Data()
        var initial = Data(header.dropFirst(offset))
        while true {
            try Task.checkCancellation()
            let data: Data
            if !initial.isEmpty {
                let count = min(initial.count, max(4, min(chunkBytes, 65_536)))
                data = Data(initial.prefix(count)); initial.removeFirst(count)
            } else {
                data = try autoreleasepool { try handle.read(upToCount: max(4, min(chunkBytes, 65_536))) ?? Data() }
                bytesRead += data.count
            }
            if data.isEmpty {
                guard pending.isEmpty else { throw TextExtractor.ExtractionError.unsupportedEncoding }
                return Result(text: output, truncated: false, bytesRead: bytesRead)
            }
            pending.append(data)
            var decoded: String?, consumed = 0
            for trailing in 0...min(3, pending.count) {
                let count = pending.count - trailing
                // Foundation accepts odd UTF-16 lengths by dropping the final byte.
                // Keep it pending instead, along with any incomplete surrogate pair.
                if (encoding == .utf16LittleEndian || encoding == .utf16BigEndian) && !count.isMultiple(of: 2) { continue }
                if let text = String(data: pending.prefix(count), encoding: encoding) {
                    decoded = text; consumed = count; break
                }
            }
            guard let decoded else { throw TextExtractor.ExtractionError.unsupportedEncoding }
            pending.removeFirst(consumed)
            let remaining = max(0, maximumBytes - retained)
            if decoded.utf8.count > remaining {
                var prefix = Data(decoded.utf8.prefix(remaining))
                while String(data: prefix, encoding: .utf8) == nil { prefix.removeLast() }
                output += String(decoding: prefix, as: UTF8.self)
                return Result(text: output, truncated: true, bytesRead: bytesRead)
            }
            output += decoded; retained += decoded.utf8.count
            if retained == max(0, maximumBytes) {
                if !pending.isEmpty || !initial.isEmpty { return Result(text: output, truncated: true, bytesRead: bytesRead) }
                try Task.checkCancellation()
                let extra = try handle.read(upToCount: 1) ?? Data()
                return Result(text: output, truncated: !extra.isEmpty, bytesRead: bytesRead + extra.count)
            }
        }
    }
}

enum TextDecodingChoice: String, CaseIterable, Identifiable, Sendable {
    case automatic, utf8, utf16LittleEndian, utf16BigEndian, windows1252, latin1
    var id: String { rawValue }
    var label: String {
        switch self {
        case .automatic: "Automatic"
        case .utf8: "UTF-8"
        case .utf16LittleEndian: "UTF-16 little-endian"
        case .utf16BigEndian: "UTF-16 big-endian"
        case .windows1252: "Windows-1252"
        case .latin1: "ISO Latin-1"
        }
    }
    var encoding: String.Encoding? {
        switch self {
        case .automatic: nil
        case .utf8: .utf8
        case .utf16LittleEndian: .utf16LittleEndian
        case .utf16BigEndian: .utf16BigEndian
        case .windows1252: .windowsCP1252
        case .latin1: .isoLatin1
        }
    }
}
