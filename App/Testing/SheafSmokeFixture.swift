#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import CoreText
import Foundation
import Synchronization
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Opt-in synthetic data for the actual SheafApp, never the legacy reader host.
/// Release and device builds contain neither this generator nor its launch-flag path;
/// a Debug build on the Mac does, for the Mac interface checks.
@MainActor
enum SheafSmokeFixture {
    private struct FixtureError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    #if os(iOS)
    static let scanRecovery = ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-fixture") &&
        ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-scan-recovery")

    static func scanPage(_ index: Int) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 240, height: 320)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 240, height: 320))
            (("Scan page " + String(index + 1)) as NSString).draw(at: CGPoint(x: 24, y: 24), withAttributes: nil)
        }
    }
    #endif

    static let replacementID: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--sheaf-smoke-fixture"), let arg = args.firstIndex(of: "--sheaf-smoke-replacement"),
              let id = args.dropFirst(arg + 1).first else { return nil }
        return UUID(uuidString: id)?.uuidString
    }()

    static func makeSession(coverGrid: Bool) async throws -> SheafSession {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
        // `writePDF` never replaces a file, so a change to what the PDFs say needs a new
        // folder and suite: raise both versions together. v2 was used by an earlier attempt.
        let partial = ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-partial")
        let scan = ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-scan")
        let lostAccess = ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-lost-access")
        let missingID = UserDefaults.standard.string(forKey: "SheafMissingCovers").flatMap { UUID(uuidString: $0)?.uuidString }
        let passageID = UserDefaults.standard.string(forKey: "SheafPassageFixture").flatMap { UUID(uuidString: $0)?.uuidString }
        let isolatedID = missingID ?? passageID ?? (partial || scan || lostAccess ? UUID().uuidString : replacementID)
        let root = support.appendingPathComponent(isolatedID ?? (coverGrid ? "Sheaf Cover Grid Fixture v1" : "Sheaf Smoke Fixture v3"),
                                                 isDirectory: true)
        let folder = root.appendingPathComponent("Synthetic PDFs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let prefix = Bundle.main.bundleIdentifier ?? "Sheaf"
        let suite = prefix + (coverGrid ? ".SheafCoverGridFixture.v1" : ".SheafSmokeFixture.v3")
        guard let preferences = UserDefaults(suiteName: isolatedID ?? suite) else {
            throw FixtureError(message: "The isolated smoke-test preferences could not be opened.")
        }
        if coverGrid { preferences.register(defaults: ["sheafSort": SheafSort.title.rawValue]) }
        // A repeat flagged launch preserves its isolated metadata and resumes text
        // processing. No app-group intake or normal Sheaf library is used.
        let guide = folder.appendingPathComponent("Reader Smoke Guide.pdf")
        if replacementID != nil {
            try writePDF(at: guide, title: "Guide", pages: 2, topic: "indigo indigo indigo indigo orchard")
            try writePDF(at: root.appendingPathComponent("Next.pdf"), title: "Guide", pages: 2, topic: "indigo meadow")
        } else {
            try writePDF(at: guide, title: "Sheaf Reader Smoke Guide", pages: 12,
                         topic: "Machine learning improves retrieval. Machine learning organizes documents.",
                         includeScan: scan)
        }
        let earlier = missingID == nil ? folder : root.appendingPathComponent("Earlier")
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        try writePDF(at: earlier.appendingPathComponent("Machine Learning Notes.pdf"), title: "Machine Learning Notes",
                     pages: 1, topic: "Machine learning improves retrieval. Machine learning organizes documents.")
        try writePDF(at: earlier.appendingPathComponent("Garden Notes.pdf"), title: "Garden Notes",
                     pages: 1, topic: "Gardening compost planting. Gardening compost planting.")
        let covers = coverGrid ? (1...18).map { String(format: "Cover %02d", $0) } : []
        for title in covers {
            try writePDF(at: folder.appendingPathComponent(title + ".pdf"), title: title,
                         pages: 1, topic: "Synthetic cover for checking the library grid layout.")
        }
        let library = root.appendingPathComponent("Library")
        if partial || scan {
            // Finish real OCR before opening the reader. Only the partial fixture
            // limits extraction to force a review state.
            let store = try PDFLibraryStore(storageDirectory: library)
            let indexer = PDFLibraryIndexer(store: store, storageDirectory: library,
                workBudget: BackgroundWorkBudget(monitorsSystem: false), preferences: preferences,
                extractor: partial ? TextExtractor(maximumPDFTextBytes: 512) : TextExtractor())
            guard await store.connectFolder(folder) else { throw FixtureError(message: "Could not open the indexing fixture.") }
            indexer.start()
            await indexer.waitUntilIdle()
            await indexer.stop()
        }
        var services = PDFFolderFileServices.system
        #if os(iOS)
        if scanRecovery {
            let first = Mutex(true)
            services.sha256 = { url in
                if url.deletingLastPathComponent().lastPathComponent.hasPrefix("GatherScan-"),
                   first.withLock({ value in defer { value = false }; return value }) {
                    throw CocoaError(.fileReadNoPermission)
                }
                return try PDFFolderFileServices.system.sha256(url)
            }
        }
        #endif
        if ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-scan-issues"), passageID != nil {
            for index in 1...43 {
                let suffix = index == 43 ? String(repeating: " with a long name", count: 6) : ""
                let file = folder.appendingPathComponent(String(format: "Issue %02d", index) + suffix + ".pdf")
                if !FileManager.default.fileExists(atPath: file.path) {
                    try Data("synthetic inaccessible PDF".utf8).write(to: file, options: .withoutOverwriting)
                }
            }
            services.sha256 = { url in
                if url.lastPathComponent.hasPrefix("Issue ") {
                    throw FixtureError(message: "This synthetic PDF could not be read.")
                }
                return try PDFFolderFileServices.system.sha256(url)
            }
        }
        var inbox: URL?
        if ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-held-share"), passageID != nil {
            let root = library.appendingPathComponent("Synthetic Inbox")
            let batch = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)
            try Data("invalid".utf8).write(to: batch.appendingPathComponent("manifest.json"))
            inbox = root
        }
        let session = try SheafSession(storageDirectory: library, preferences: preferences,
                                       intakeDirectory: inbox, fileServices: services)
        if missingID != nil {
            // Switching between two synthetic folders leaves real missing records.
            // Only Garden has a remembered cover when the second folder is chosen.
            guard await session.store.connectFolder(earlier),
                  let garden = session.store.documents.first(where: { $0.relativePath == "Garden Notes.pdf" }),
                  await SheafCoverStore.shared.cover(sha256: garden.sha256, relativePath: garden.relativePath,
                                                     in: session.store.folder) != nil else {
                throw FixtureError(message: "Could not seed the remembered cover.")
            }
        }
        let existingPaths = Set(session.store.documents.map(\.relativePath))
        guard await session.store.connectFolder(folder) else {
            throw FixtureError(message: session.store.folderError ?? "The synthetic PDF folder could not be opened.")
        }
        let collection = session.store.collections.first { $0.name == "Smoke Reading List" }
            ?? session.store.addCollection("Smoke Reading List")
        guard let collection,
              let document = session.store.documents.first(where: { $0.relativePath == "Reader Smoke Guide.pdf" }) else {
            throw FixtureError(message: session.store.errorMessage ?? "The smoke-test library could not be prepared.")
        }
        // A new library, or one a check cleared with Start Over, gets its notes, tags, and
        // collection again; edits a check made to them are otherwise left alone.
        let cleared = document.context.isEmpty && document.tags.isEmpty && document.collectionIDs.isEmpty
        if !existingPaths.contains(document.relativePath) || cleared {
            guard session.store.update(document, title: "Reader Smoke Guide",
                context: "Synthetic test notes. Check page navigation, layouts, search, and the return to the library.",
                tags: ["smoke-test", "reading"], collectionIDs: [collection.id]) else {
                throw FixtureError(message: session.store.errorMessage ?? "The synthetic metadata could not be saved.")
            }
        }
        if coverGrid, preferences.string(forKey: "seededCoverCollection") != collection.id.uuidString {
            for title in covers.prefix(12) {
                guard let cover = session.store.documents.first(where: { $0.relativePath == title + ".pdf" }),
                      session.store.setCollectionMembership(true, of: cover, in: collection) else {
                    throw FixtureError(message: session.store.errorMessage ?? "The synthetic cover collection could not be prepared.")
                }
            }
            preferences.set(collection.id.uuidString, forKey: "seededCoverCollection")
        }
        if ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-search-failure") {
            session.indexer.simulatePageSearchFailure = true
        }
        if ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-download-loss") {
            let arrived = Mutex(false)
            services.isDownloaded = { url in
                url.lastPathComponent != "Reader Smoke Guide.pdf" || arrived.withLock { $0 }
            }
            services.requestDownload = { _ in arrived.withLock { $0 = true } }
            services.simulateRevokedDownloadLease = true
            return try SheafSession(storageDirectory: library, preferences: preferences,
                                    intakeDirectory: nil, fileServices: services)
        }
        if lostAccess {
            // Reopen the saved records with an unusable grant. No real file
            // permissions or picker interaction are needed in an interface test.
            var services = PDFFolderFileServices.system
            services.resolveBookmark = { _ in throw CocoaError(.fileReadNoPermission) }
            return try SheafSession(storageDirectory: library, preferences: preferences,
                                    intakeDirectory: nil, fileServices: services)
        }
        #if os(macOS)
        if let run = replacementID, isolatedID == run {
            // The sandboxed test runner has its own Application Support directory.
            // Accept a single signal for this UUID, never a path or file from the sender.
            let signal = Notification.Name("SheafReplaceFixture-" + run)
            let requests = DistributedNotificationCenter.default().notifications(named: signal)
            Task { @MainActor [weak session] in
                for await _ in requests {
                    guard let session else { return }
                    do {
                        try Data(contentsOf: root.appendingPathComponent("Next.pdf")).write(to: guide, options: .atomic)
                        try FileManager.default.copyItem(at: folder.appendingPathComponent("Garden Notes.pdf"),
                                                         to: folder.appendingPathComponent("Marker.pdf"))
                        await session.store.scanFolder()
                    } catch {
                        assertionFailure("Could not replace the synthetic guide: \(error)")
                    }
                    return
                }
            }
        }
        #endif
        return session
    }

    private static func writePDF(at url: URL, title: String, pages: Int, topic: String, includeScan: Bool = false) throws {
        // Only create missing synthetic documents. Repeat runs never overwrite
        // even this isolated folder's files or erase edits made during a check.
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let scan = includeScan ? try scannedPage(in: bounds) : nil
        #if os(iOS)
        let renderer = UIGraphicsPDFRenderer(bounds: bounds)
        try renderer.writePDF(to: url) { context in
            for page in 1...pages {
                context.beginPage()
                if page == 7, let scan {
                    UIImage(cgImage: scan).draw(in: bounds)
                    continue
                }
                UIColor.white.setFill()
                context.cgContext.fill(bounds)
                UIColor.systemTeal.setFill()
                context.cgContext.fill(CGRect(x: 0, y: 0, width: 612, height: 24))
                drawPage(page, of: pages, title: title, topic: topic)
            }
        }
        #else
        guard let context = CGContext(url as CFURL, mediaBox: &bounds, nil) else {
            throw FixtureError(message: "A synthetic PDF could not be written.")
        }
        for page in 1...pages {
            context.beginPDFPage(nil)
            if page == 7, let scan {
                context.draw(scan, in: bounds)
                context.endPDFPage()
                continue
            }
            // Text is laid out from the top, as on iPhone and iPad.
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(bounds)
            context.setFillColor(NSColor.systemTeal.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 612, height: 24))
            drawPage(page, of: pages, title: title, topic: topic)
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        #endif
    }

    /// Rasterize the entire page before adding it to the PDF, so no text layer
    /// can satisfy Find or supply native highlight geometry.
    private static func scannedPage(in bounds: CGRect) throws -> CGImage {
        guard let bitmap = CGContext(data: nil, width: Int(bounds.width) * 2, height: Int(bounds.height) * 2,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw FixtureError(message: "Could not prepare the scanned page.")
        }
        bitmap.scaleBy(x: 2, y: 2)
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(bounds)
        func line(_ text: String, top: CGFloat, size: CGFloat) {
            let label = NSAttributedString(string: text, attributes: [
                .font: FixtureFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: FixtureColor.black
            ])
            bitmap.textPosition = CGPoint(x: 48, y: bounds.height - top)
            CTLineDraw(CTLineCreateWithAttributedString(label), bitmap)
        }
        line("Page 7 of 12", top: 90, size: 24)
        line("Orchard inspection", top: 210, size: 44)
        line("Reference 4826", top: 310, size: 36)
        line("April 18, 2026", top: 380, size: 36)
        line("The north gate opens at noon.", top: 510, size: 28)
        guard let image = bitmap.makeImage() else { throw FixtureError(message: "Could not draw the scanned page.") }
        return image
    }

    private static func drawPage(_ page: Int, of pages: Int, title: String, topic: String) {
        draw(title, in: CGRect(x: 48, y: 62, width: 516, height: 80), size: 28, weight: .bold)
        draw("Page \(page) of \(pages)", in: CGRect(x: 48, y: 150, width: 516, height: 72),
             size: 48, weight: .bold)
        draw("SYNTHETIC SIMULATOR CHECK — NO PERSONAL DOCUMENTS",
             in: CGRect(x: 48, y: 240, width: 516, height: 50), size: 13, weight: .semibold)
        draw(topic == "indigo meadow" && page == 2 ? "meadow" : topic,
             in: CGRect(x: 48, y: 312, width: 516, height: 130), size: 21)
        draw("Use this numbered page to verify that thumbnails, page controls, and layout changes keep the same document open.",
             in: CGRect(x: 48, y: 470, width: 516, height: 130), size: 19)
        if pages == 12, page == 7 {
            draw("Search marker: zucchini", in: CGRect(x: 48, y: 650, width: 516, height: 50),
                 size: 23, weight: .bold)
            // Gives the guide a suggested keyword, "Photography", found on page 7 only,
            // so Details offers a Page 7 button.
            draw("Photography log: Photography notes.", in: CGRect(x: 48, y: 700, width: 516, height: 60),
                 size: 15)
        }
    }

    #if os(iOS)
    private typealias FixtureFont = UIFont
    private typealias FixtureColor = UIColor
    #else
    private typealias FixtureFont = NSFont
    private typealias FixtureColor = NSColor
    #endif

    private static func draw(_ text: String, in rect: CGRect, size: CGFloat,
                             weight: FixtureFont.Weight = .regular) {
        (text as NSString).draw(in: rect, withAttributes: [
            .font: FixtureFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: FixtureColor.black
        ])
    }
}
#endif
