import Foundation
import CoreGraphics
import os
import Synchronization
import SheafCore

/// One render at a time, for visible pages only. A session briefly reuses one document
/// handle (see `openedDocument`); outside a session, each render opens and releases it.
/// The explicit LRU is a hard bound; NSCache cost limits are advisory.
actor PDFThumbnailRenderer {
    static let policy = PDFThumbnailCachePolicy(physicalMemory: ProcessInfo.processInfo.physicalMemory)
    static var byteLimit: Int { policy.byteLimit }
    private var cache: [String: CGImage] = [:]
    private var order: [String] = []
    private(set) var cachedBytes = 0
    private(set) var renderCount = 0
    private var session: UUID?
    private var sessionURL: URL?
    private var password: String?
    private var sessionAspectRatios: [Double]?

    func beginSession(_ id: UUID, url: URL, password: String?) {
        clear()
        session = id; sessionURL = url; self.password = password; sessionAspectRatios = nil
    }

    func endSession(_ id: UUID) {
        guard session == id else { return }
        session = nil; sessionURL = nil; password = nil; sessionAspectRatios = nil; clear()
    }

    // Reopening a large or scanned PDF re-reads its structure for every tile and
    // scrubber step. During a session, keep one handle for a burst of renders,
    // then release it so CoreGraphics' per-document decoding caches do not grow
    // for the whole reading session.
    static let documentReuseLimit = 48
    static let documentIdleRelease: Duration = .seconds(2)
    private var sessionDocument: CGPDFDocument?
    private var sessionDocumentUses = 0
    private var idleRelease: Task<Void, Never>?

    private func openedDocument(_ url: URL) throws -> CGPDFDocument {
        let reusable = session != nil && sessionURL == url
        if reusable, let sessionDocument, sessionDocumentUses < Self.documentReuseLimit {
            sessionDocumentUses += 1
            scheduleIdleRelease()
            return sessionDocument
        }
        releaseDocument()
        let signpost = ReaderSignposts.signposter.beginInterval("PDF thumbnail document open")
        defer { ReaderSignposts.signposter.endInterval("PDF thumbnail document open", signpost) }
        guard let document = CGPDFDocument(url as CFURL) else { throw ThumbnailError.unreadable }
        if !document.isUnlocked, sessionURL == url, let password {
            _ = password.withCString { document.unlockWithPassword($0) }
        }
        guard document.isUnlocked else { throw ThumbnailError.locked }
        if reusable {
            sessionDocument = document; sessionDocumentUses = 1
            scheduleIdleRelease()
        }
        return document
    }

    private func scheduleIdleRelease() {
        idleRelease?.cancel()
        idleRelease = Task { [weak self] in
            do { try await Task.sleep(for: Self.documentIdleRelease) } catch { return }
            await self?.releaseDocument()
        }
    }

    private func releaseDocument() {
        idleRelease?.cancel(); idleRelease = nil
        sessionDocument = nil; sessionDocumentUses = 0
    }

    func pageCount(url: URL) throws -> Int {
        try Task.checkCancellation()
        return try autoreleasepool {
            let document = try openedDocument(url)
            guard document.numberOfPages > 0 else { throw ThumbnailError.unreadable }
            return document.numberOfPages
        }
    }

    /// Portrait Letter; used for tiles until a document's real page shapes arrive.
    static let fallbackPageAspect = 0.72

    /// Width ÷ height of every page's crop box, honouring each page's /Rotate,
    /// computed once per session so the contact sheet can lay tiles out at real
    /// page shapes. Pages with unusable boxes report the fallback aspect.
    func pageAspectRatios(url: URL) throws -> [Double] {
        try Task.checkCancellation()
        let reusable = session != nil && sessionURL == url
        if reusable, let sessionAspectRatios { return sessionAspectRatios }
        let ratios: [Double] = try autoreleasepool {
            let document = try openedDocument(url)
            guard document.numberOfPages > 0 else { return [] }
            return (1...document.numberOfPages).map { number in
                guard let page = document.page(at: number) else { return Self.fallbackPageAspect }
                let bounds = page.getBoxRect(.cropBox)
                let rotated = page.rotationAngle % 180 != 0
                let width = Double(rotated ? bounds.height : bounds.width)
                let height = Double(rotated ? bounds.width : bounds.height)
                guard width.isFinite, height.isFinite, width > 0, height > 0 else { return Self.fallbackPageAspect }
                return width / height
            }
        }
        if reusable { sessionAspectRatios = ratios }
        return ratios
    }

    private func cacheKey(url: URL, page: Int, dimension: Int) -> String {
        url.absoluteString + "#\(page)@\(dimension)"
    }

    /// Pixels already rendered for this page and tier, or nil. Cells use it to
    /// show a prefetched tile without the anti-flick delay; the LRU is refreshed
    /// exactly as a hit inside `image` would.
    func cachedImage(url: URL, page: Int, maximumPixelDimension: Int) -> CGImage? {
        let dimension = min(max(maximumPixelDimension, 144), PDFThumbnailSize.largestDimension)
        let key = cacheKey(url: url, page: page, dimension: dimension)
        guard let cached = cache[key] else { return nil }
        order.removeAll { $0 == key }; order.append(key)
        return cached
    }

    /// The sizes the contact sheet asks for, smallest first.
    static let contactSheetTiers = [360, 540, 720, 1080, 1440]

    /// Pixels already rendered for this page at the size asked for or, failing that, at
    /// another size the contact sheet uses: a larger one first, then the largest smaller
    /// one. After a pinch changes the size asked for, a tile shows what is already drawn
    /// at once, and is drawn again only if what it shows is smaller than it needs.
    func cachedImage(url: URL, page: Int, near maximumPixelDimension: Int) -> (image: CGImage, dimension: Int)? {
        let wanted = min(max(maximumPixelDimension, 144), PDFThumbnailSize.largestDimension)
        let sizes = [wanted] + Self.contactSheetTiers.filter { $0 > wanted } + Self.contactSheetTiers.filter { $0 < wanted }.reversed()
        for dimension in sizes {
            let key = cacheKey(url: url, page: page, dimension: dimension)
            guard let cached = cache[key] else { continue }
            order.removeAll { $0 == key }; order.append(key)
            return (cached, dimension)
        }
        return nil
    }

    func image(url: URL, page: Int, maximumPixelDimension: Int = 360) throws -> CGImage {
        try Task.checkCancellation()
        let dimension = min(max(maximumPixelDimension, 144), PDFThumbnailSize.largestDimension)
        let key = cacheKey(url: url, page: page, dimension: dimension)
        if let cached = cache[key] {
            order.removeAll { $0 == key }; order.append(key)
            ReaderSignposts.signposter.emitEvent("PDF thumbnail cache hit", "\(dimension)")
            return cached
        }
        let measurement = PerformanceDiagnostics.shared.begin(.pdfThumbnail)
        let signpost = ReaderSignposts.signposter.beginInterval("PDF thumbnail", "\(dimension)")
        var completed = false
        defer {
            ReaderSignposts.signposter.endInterval("PDF thumbnail", signpost)
            PerformanceDiagnostics.shared.end(measurement, outcome: Task.isCancelled ? .cancelled : (completed ? .completed : .failed), items: 1)
        }
        let rendered = try autoreleasepool {
            let document = try openedDocument(url)
            guard let source = document.page(at: page) else { throw ThumbnailError.unreadable }
            let bounds = source.getBoxRect(.cropBox)
            // The drawing transform applies the page's /Rotate; size the bitmap to
            // the rotated shape so rotated pages fill the tile instead of letterboxing.
            let rotated = source.rotationAngle % 180 != 0
            let boxWidth = Double(rotated ? bounds.height : bounds.width), boxHeight = Double(rotated ? bounds.width : bounds.height)
            guard let size = PDFThumbnailSize(width: boxWidth, height: boxHeight,
                                              maximumDimension: dimension) else { throw ThumbnailError.unreadable }
            let width = size.width, height = size.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ThumbnailError.unreadable }
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(rect)
            // `getDrawingTransform` only ever shrinks a page: asked to fill a bitmap larger
            // than the page, it draws the page at its own size in the middle and leaves the
            // rest white. So it is asked only to place and turn the page at its own size,
            // and the scale to the bitmap, up or down, is applied here.
            context.scaleBy(x: Double(width) / boxWidth, y: Double(height) / boxHeight)
            context.concatenate(source.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: boxWidth, height: boxHeight),
                                                           rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(source)
            try Task.checkCancellation()
            guard let image = context.makeImage() else { throw ThumbnailError.unreadable }
            let cost = image.bytesPerRow * image.height
            while !order.isEmpty && (cachedBytes + cost > Self.byteLimit || cache.count >= Self.policy.entryLimit) {
                if let old = cache.removeValue(forKey: order.removeFirst()) { cachedBytes -= old.bytesPerRow * old.height }
            }
            if cost <= Self.byteLimit { cache[key] = image; order.append(key); cachedBytes += cost }
            renderCount += 1
            return image
        }
        completed = true
        return rendered
    }
    /// Also runs on memory warnings and session changes: drop pixels and the open handle.
    func clear() { cache = [:]; order = []; cachedBytes = 0; releaseDocument() }

    // Scrubber and its preview follow the user's finger; contact-sheet tiles can
    // wait. The counter is updated before an interactive request reaches the
    // actor queue, so tiles already queued can step aside for it.
    static let maximumBackgroundDeferrals = 16
    private let interactiveRequests = Mutex(0)
    private(set) var backgroundDeferrals = 0

    /// For thumbnails that track an active gesture (page scrubber and its preview).
    nonisolated func interactiveImage(url: URL, page: Int, maximumPixelDimension: Int) async throws -> CGImage {
        noteInteractiveRequest(1)
        defer { noteInteractiveRequest(-1) }
        return try await image(url: url, page: page, maximumPixelDimension: maximumPixelDimension)
    }

    /// For contact-sheet tiles. Yields the actor while interactive requests are
    /// pending, a bounded number of times so a held scrubber cannot starve tiles.
    func backgroundImage(url: URL, page: Int, maximumPixelDimension: Int) async throws -> CGImage {
        var deferrals = 0
        while deferrals < Self.maximumBackgroundDeferrals, interactiveRequests.withLock({ $0 }) > 0 {
            deferrals += 1; backgroundDeferrals += 1
            await Task.yield()
            try Task.checkCancellation()
        }
        return try image(url: url, page: page, maximumPixelDimension: maximumPixelDimension)
    }

    nonisolated func noteInteractiveRequest(_ delta: Int) {
        interactiveRequests.withLock { $0 = max(0, $0 + delta) }
    }

    enum ThumbnailError: LocalizedError {
        case unreadable, locked
        var errorDescription: String? {
            switch self {
            case .unreadable: "Sheaf can't show this PDF. The file may be damaged. It is unchanged in your folder."
            case .locked: "Enter this PDF’s password to read it for this session."
            }
        }
    }
}
