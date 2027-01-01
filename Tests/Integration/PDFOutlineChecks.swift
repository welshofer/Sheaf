import AppKit
import CoreGraphics
import PDFKit
import SheafCore

/// Runs in the default PDF gate (Scripts/verify_pdf_on_mac.sh, from
/// PDFLibraryStoreChecks) and in SyncIntegration beside
/// `ContactSheetCollectionChecks.run(root:)`. The outlined fixture is written
/// byte by byte because PDFKit on current macOS does not save an outline
/// assigned to `outlineRoot`, while it does read outlines written by other tools.
@MainActor enum PDFOutlineChecks {
    private struct Failure: Error { let message: String }
    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    /// A synthetic four-page PDF (300 x 400 points, one filled square per page).
    /// With `outlined`, its outline is a group heading "Chapters" with no
    /// destination holding "Methods" (page 3), then a sibling "Introduction"
    /// (page 1). Object offsets in the cross-reference table are computed here.
    private static func syntheticPDF(outlined: Bool) -> Data {
        let content = "0 0 0 rg 30 30 40 40 re f"
        let pageObjects = [3, 4, 5, 6]
        var objects: [String] = [
            "<< /Type /Catalog /Pages 2 0 R" + (outlined ? " /Outlines 8 0 R" : "") + " >>",
            "<< /Type /Pages /Kids [" + pageObjects.map { "\($0) 0 R" }.joined(separator: " ") +
                "] /Count 4 /MediaBox [0 0 300 400] >>"
        ]
        objects += pageObjects.map { _ in "<< /Type /Page /Parent 2 0 R /Contents 7 0 R /Resources << >> >>" }
        objects.append("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream")
        if outlined {
            objects += [
                "<< /Type /Outlines /First 9 0 R /Last 11 0 R /Count 3 >>",
                "<< /Title (Chapters) /Parent 8 0 R /Next 11 0 R /First 10 0 R /Last 10 0 R /Count 1 >>",
                "<< /Title (Methods) /Parent 9 0 R /Dest [5 0 R /XYZ 20 100 0] >>",
                "<< /Title (Introduction) /Parent 8 0 R /Prev 9 0 R /Dest [3 0 R /XYZ 20 100 0] >>"
            ]
        }
        return pdfFile(objects: objects)
    }

    /// A synthetic two-page PDF with a form, as other tools write one: its catalog's /AcroForm
    /// lists a text field "Name" and a push button "Next" on page 1, which goes to page 2, and
    /// a check box "Agree" on page 2. PDFKit does not write /AcroForm for a field it is given,
    /// so this one is written byte by byte too.
    private static func syntheticForm() -> Data {
        let content = "0 0 0 rg 30 30 40 40 re f"
        let tick = "0 g 4 4 12 12 re f"
        return pdfFile(objects: [
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [5 0 R 6 0 R 7 0 R] /DA (/Helv 0 Tf 0 g) " +
                "/DR << /Font << /Helv 8 0 R >> >> >> >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 300 400] >>",
            "<< /Type /Page /Parent 2 0 R /Contents 9 0 R /Resources << >> /Annots [5 0 R 7 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /Contents 9 0 R /Resources << >> /Annots [6 0 R] >>",
            "<< /Type /Annot /Subtype /Widget /FT /Tx /T (Name) /Rect [30 300 270 330] /P 3 0 R /F 4 " +
                "/DA (/Helv 12 Tf 0 g) /V () >>",
            "<< /Type /Annot /Subtype /Widget /FT /Btn /T (Agree) /Rect [30 300 50 320] /P 4 0 R /F 4 " +
                "/V /Off /AS /Off /AP << /N << /Yes 10 0 R /Off 11 0 R >> >> >>",
            "<< /Type /Annot /Subtype /Widget /FT /Btn /Ff 65536 /T (Next) /Rect [30 240 130 270] /P 3 0 R /F 4 " +
                "/MK << /CA (Next) >> /A << /S /GoTo /D [4 0 R /Fit] >> >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream",
            "<< /Type /XObject /Subtype /Form /BBox [0 0 20 20] /Length \(tick.utf8.count) >>\nstream\n\(tick)\nendstream",
            "<< /Type /XObject /Subtype /Form /BBox [0 0 20 20] /Length 0 >>\nstream\n\nendstream"
        ])
    }

    /// A synthetic one-page PDF whose form holds nothing that can be filled in: a text field
    /// "Total" that is read-only already, and a signature field "Signature".
    private static func syntheticLockedForm() -> Data {
        let content = "0 0 0 rg 30 30 40 40 re f"
        return pdfFile(objects: [
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /SigFlags 1 /DA (/Helv 0 Tf 0 g) " +
                "/DR << /Font << /Helv 6 0 R >> >> >> >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 300 400] >>",
            "<< /Type /Page /Parent 2 0 R /Contents 7 0 R /Resources << >> /Annots [4 0 R 5 0 R] >>",
            "<< /Type /Annot /Subtype /Widget /FT /Tx /Ff 1 /T (Total) /Rect [30 300 270 330] /P 3 0 R /F 4 " +
                "/DA (/Helv 12 Tf 0 g) /V (42) >>",
            "<< /Type /Annot /Subtype /Widget /FT /Sig /T (Signature) /Rect [30 200 270 260] /P 3 0 R /F 4 >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
        ])
    }

    /// Numbers `objects` from 1, with the first as the catalog, and computes the offsets in
    /// the cross-reference table.
    private static func pdfFile(objects: [String]) -> Data {
        var file = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, body) in objects.enumerated() {
            offsets.append(file.utf8.count)
            file += "\(index + 1) 0 obj\n\(body)\nendobj\n"
        }
        let xref = file.utf8.count
        file += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets {
            let digits = String(offset)
            file += String(repeating: "0", count: 10 - digits.count) + digits + " 00000 n \n"
        }
        file += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(file.utf8)
    }

    static func run(root: URL) async throws {
        _ = NSApplication.shared
        let url = root.appendingPathComponent("OutlinedSynthetic.pdf")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Two levels: a group heading without a destination, a nested chapter, and a sibling.
        let wroteOutlined = (try? syntheticPDF(outlined: true).write(to: url, options: .atomic)) != nil
        try require(wroteOutlined, "Could not persist embedded contents")
        guard let document = PDFDocument(url: url), document.pageCount == 4,
              document.outlineRoot?.numberOfChildren == 2 else {
            throw Failure(message: "Could not read synthetic PDF")
        }
        let bytes = try Data(contentsOf: url)

        // The session owns the budget. Each reader keeps only a weak reference.
        let budget = BackgroundWorkBudget(monitorsSystem: false)
        defer { withExtendedLifetime(budget) {} }
        let reader = PDFReaderController(workBudget: budget)
        await reader.open(url, layout: .singlePage, separateCover: false)
        try require(reader.pageCount == 4 && reader.errorMessage == nil, "Synthetic outlined PDF did not open")
        try require(reader.outline.map(\.title) == ["Methods", "Introduction"] &&
                    reader.outline.map(\.pageNumber) == [3, 1] && reader.outline.map(\.depth) == [1, 0] &&
                    reader.outline.map(\.id) == ["0.0", "1"],
                    "Embedded contents lost order, depth, destination, or identity")
        try require(!reader.hasNativeDocument, "Reading contents created a PDFView")
        try require(try Data(contentsOf: url) == bytes, "Reading contents changed the original PDF")
        reader.go(to: reader.outline[0].pageNumber)
        try require(reader.currentPage == 3, "Contents navigation did not move the reader")
        reader.close()
        try require(reader.outline.isEmpty && reader.pageCount == 0, "Closing retained document headings")

        // The contact sheet never parses with PDFKit, so it carries no contents.
        await reader.open(url, layout: .contactSheet, separateCover: false)
        try require(reader.pageCount == 4 && reader.outline.isEmpty, "Contact sheet parsed a document it does not show")
        reader.close()

        let plainURL = root.appendingPathComponent("PlainSynthetic.pdf")
        let wrotePlain = (try? syntheticPDF(outlined: false).write(to: plainURL, options: .atomic)) != nil
        try require(wrotePlain, "Could not persist plain PDF")
        try require(PDFDocument(url: plainURL)?.outlineRoot == nil, "Plain synthetic PDF carries an outline")
        await reader.open(plainURL, layout: .continuous, separateCover: false)
        try require(reader.pageCount == 4 && reader.outline.isEmpty, "A PDF without headings invented contents")
        reader.close()
        print("PASS: embedded PDF contents order/depth/destinations, no PDFView or original change, go(to:) navigation, contact-sheet and plain-PDF emptiness, close reset")
        try await interactionsEndWithTheView(url: plainURL, budget: budget)
        try await protectedPageRequest(root: root, budget: budget)
        try await damagedPDFWording(root: root, textless: plainURL, budget: budget)
        try await searchResultMatchIsInView(root: root, budget: budget)
        try await unreadableAfterOpening(root: root, budget: budget)
        try await removedAfterOpeningSaysSo(root: root, budget: budget)
        try await continuousKeepsThePageAtTheTop(root: root, budget: budget)
        try await pagedLayoutsNeverShrinkBelowFit(root: root, budget: budget)
        try await formFieldsAreReadOnly(root: root, plain: plainURL, budget: budget)
        try await readerComesBackToItsPlace(root: root, budget: budget)
        try continueReading(root: root)
        try recoverReadingPlaces(root: root)
        try statusesAreSharedWithTheOverview(root: root)
        try savedPassagesRowComesFromTheOutline(root: root)
    }

    private static func interactionsEndWithTheView(url: URL, budget: BackgroundWorkBudget) async throws {
        let reader = PDFReaderController(workBudget: budget)
        var changes = 0
        budget.onChange = { changes += 1 }
        defer { budget.onChange = nil }
        try require(budget.allowsHeavyWork, "The reader fixture started with background work paused")
        await reader.open(url, layout: .singlePage, separateCover: false)
        let retired = reader.view
        try require(retired.document != nil && reader.canZoomIn, "The interaction fixture never had a zoomable view")
        // Both callbacks are queued on the main actor. Close before it can handle either.
        NotificationCenter.default.post(name: .PDFViewScaleChanged, object: retired)
        NotificationCenter.default.post(name: .PDFViewPageChanged, object: retired)
        let closing = reader.close()
        try require(!reader.canZoomIn && !reader.canZoomOut, "A retired view left zoom commands enabled")
        await closing.value
        await Task { @MainActor in }.value
        try require(changes == 0 && budget.allowsHeavyWork, "A retired view paused indexing after close")

        await reader.open(url, layout: .singlePage, separateCover: false)
        let current = reader.view
        NotificationCenter.default.post(name: .PDFViewPageChanged, object: current)
        await Task { @MainActor in }.value
        try require(changes == 1 && budget.deferral == .reading && !budget.allowsHeavyWork,
                    "The new reader did not defer background work while in use")
        await reader.close().value
        let deadline = ContinuousClock.now + .seconds(6)
        while !budget.allowsHeavyWork {
            try require(ContinuousClock.now < deadline, "The last reader interaction did not expire")
            try await Task.sleep(for: .milliseconds(25))
        }
        try require(changes == 2, "A single reader interaction was not balanced")
        withExtendedLifetime(retired) {}
        print("PASS: queued events from a closed PDF do not pause work, and a live reader pauses and releases it")
    }

    /// USE-2: Sheaf releases its reader when it leaves the screen, as on going to the background,
    /// and releases the PDF view when the device is low on memory. The reader made afterwards knew
    /// only the page, so a page that was enlarged, or read lower down, came back at the fit with its
    /// top at the top of the view. The next reader, and the view made again after a low-memory
    /// pause, must show the page at the same scale with the same point of the page at the view's
    /// top-left corner. In a view of another size the zoom limits keep the scale within what that
    /// view allows. A place is not used for another PDF or another layout, or once another page is
    /// asked for: the reader opens at the page, at the fit, as before.
    private static func readerComesBackToItsPlace(root: URL, budget: BackgroundWorkBudget) async throws {
        let url = root.appendingPathComponent("PlaceOnThePage.pdf")
        let copy = root.appendingPathComponent("PlaceOnThePage copy.pdf")
        let document = PDFDocument()
        for index in 0..<12 {
            let page = PDFPage()
            page.setBounds(CGRect(x: 0, y: 0, width: 612, height: 792), for: .mediaBox)
            document.insert(page, at: index)
        }
        try require(document.write(to: url) && document.write(to: copy), "Could not write a 12-page synthetic PDF")
        typealias Place = PDFReaderController.Place

        // Never shown. As in the app, the view exists first and is given its size afterwards.
        var windows: [NSWindow] = []
        func show(_ view: PDFView, size: NSSize) {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(view)
            view.frame = NSRect(origin: .zero, size: size)
            window.contentView?.layoutSubtreeIfNeeded()
            windows.append(window)
        }
        func settled() async throws { try await Task.sleep(for: .milliseconds(400)) }
        func prepared(_ reader: PDFReaderController, _ what: String) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while reader.preparingDocument {
                try require(ContinuousClock.now < deadline, "\(what): the reader never finished reading the file")
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        /// As PDFPreview makes a reader again: the place it is given first, then the PDF, then the
        /// page to start at. The view is given its size last.
        func opened(_ url: URL, _ layout: PDFReadingLayout, at page: Int, place: Place?,
                    size: NSSize) async throws -> PDFReaderController {
            let reader = PDFReaderController(workBudget: budget)
            if let place { reader.resume(at: place) }
            await reader.open(url, layout: layout, separateCover: false)
            try require(reader.pageCount == 12 && reader.errorMessage == nil, "\(url.lastPathComponent) did not open")
            reader.go(to: page)
            show(reader.view, size: size)
            try await settled()
            return reader
        }
        /// Released as when Sheaf goes to the background: the place is taken and the reader closed.
        func released(_ reader: PDFReaderController, _ what: String) async throws -> Place {
            let place = reader.currentPlace()
            reader.view.removeFromSuperview()
            await reader.close().value
            try require(!reader.hasNativeDocument, "\(what): the released reader kept its PDF view")
            guard let place else { throw Failure(message: "\(what): the reader gave no place to come back to") }
            return place
        }
        /// The point of `page` at the view's top-left corner, as the reader takes it.
        func topPoint(of view: PDFView, on page: PDFPage) -> CGPoint {
            view.convert(CGPoint(x: view.bounds.minX, y: view.isFlipped ? view.bounds.minY : view.bounds.maxY), to: page)
        }
        /// What the reader shows: its page, PDFKit's, the scale and the fit, and the point of
        /// page `number` at the view's top-left corner.
        func shown(_ reader: PDFReaderController, page number: Int) throws -> (point: CGPoint, detail: String) {
            let view = reader.view
            guard let page = view.document?.page(at: number - 1) else {
                throw Failure(message: "The reader's view has no page \(number)")
            }
            let point = topPoint(of: view, on: page)
            let pdfKit = view.currentPage.flatMap { view.document?.index(for: $0) }.map { String($0 + 1) } ?? "none"
            let detail = "the reader is on page \(reader.currentPage) (PDFKit's page \(pdfKit)) at scale " +
                String(format: "%.3f", view.scaleFactor) + " (the fit is " + String(format: "%.3f", view.scaleFactorForSizeToFit) +
                (view.autoScales ? ", fitted" : "") + ") with (" + String(format: "%.1f", point.x) + ", " +
                String(format: "%.1f", point.y) + ") of page \(number) at the view's top-left corner"
            return (point, detail)
        }
        func requirePlace(_ reader: PDFReaderController, page number: Int, scale: CGFloat, point: CGPoint,
                          _ what: String) throws {
            let view = reader.view
            let (top, detail) = try shown(reader, page: number)
            let pdfKit = view.currentPage.flatMap { view.document?.index(for: $0) }.map { $0 + 1 }
            try require(reader.currentPage == number && pdfKit == number && abs(view.scaleFactor - scale) < 0.001 &&
                        abs(top.x - point.x) <= 2 && abs(top.y - point.y) <= 2,
                        "\(what): \(detail); it must show page \(number) at scale " + String(format: "%.3f", scale) +
                        " with (" + String(format: "%.1f", point.x) + ", " + String(format: "%.1f", point.y) + ") there")
        }
        /// At the fit, which follows the view's size, with the top of the page at the top of the view.
        func requireFittedAtTop(_ reader: PDFReaderController, page number: Int, _ what: String) throws {
            let view = reader.view
            let (top, detail) = try shown(reader, page: number)
            let pdfKit = view.currentPage.flatMap { view.document?.index(for: $0) }.map { $0 + 1 }
            try require(reader.currentPage == number && pdfKit == number && view.autoScales &&
                        abs(view.scaleFactor - view.scaleFactorForSizeToFit) < 0.001 && abs(top.y - 792) <= 12,
                        "\(what): \(detail); it must show page \(number) at the fit with its top at the view's top")
        }

        // The acceptance: 1-up at page 3, enlarged to twice the fit and moved halfway down the page
        // and a quarter of the way in from its left edge, then released and opened again.
        let size = NSSize(width: 700, height: 900)
        let first = try await opened(url, .singlePage, at: 3, place: nil, size: size)
        let view = first.view
        let fit = view.scaleFactor
        try require(view.autoScales && abs(fit - view.scaleFactorForSizeToFit) < 0.001, "1-up did not open at the fit")
        guard let third = view.document?.page(at: 2) else { throw Failure(message: "PlaceOnThePage.pdf lost page 3") }
        view.autoScales = false
        view.scaleFactor = fit * 2
        view.go(to: PDFDestination(page: third, at: CGPoint(x: 153, y: 396)))
        try await settled()
        try requirePlace(first, page: 3, scale: fit * 2, point: CGPoint(x: 153, y: 396),
                         "1-up enlarged to twice the fit, halfway down page 3")
        let zoomed = topPoint(of: view, on: third)
        let place = try await released(first, "1-up at twice the fit")
        try require(place.url == url && place.layout == .singlePage && place.page == 3 &&
                    place.scale.map { abs($0 - fit * 2) < 0.001 } == true,
                    "The place taken was \(place), not page 3 of PlaceOnThePage.pdf in 1-up at twice the fit")
        let second = try await opened(url, .singlePage, at: place.page, place: place, size: size)
        try requirePlace(second, page: 3, scale: fit * 2, point: zoomed,
                         "A new reader given the place taken as Sheaf went to the background")

        // A low-memory pause releases the PDF view; the view made again comes back to the place,
        // after one warning and after two in a row.
        for warnings in 1...2 {
            let old = second.view
            for _ in 0..<warnings { second.pauseForMemoryPressure() }
            old.removeFromSuperview()
            try require(!second.hasNativeDocument, "A low-memory pause kept the PDF view")
            second.resumeAfterMemoryPressure()
            try await prepared(second, "Reopening after a low-memory pause")
            show(second.view, size: size)
            try await settled()
            try requirePlace(second, page: 3, scale: fit * 2, point: zoomed,
                             "The view made again after \(warnings == 1 ? "a low-memory warning" : "two low-memory warnings")")
        }

        // In a smaller view the scale is kept, and so is the point at the view's corner.
        let again = try await released(second, "1-up at twice the fit after low-memory pauses")
        let smaller = try await opened(url, .singlePage, at: again.page, place: again, size: NSSize(width: 400, height: 500))
        try requirePlace(smaller, page: 3, scale: fit * 2, point: zoomed, "Opened again in a smaller view")
        // In a view whose fit is larger than that scale, the page is shown at the fit.
        let fromSmaller = try await released(smaller, "1-up at twice the fit in a smaller view")
        let larger = try await opened(url, .singlePage, at: fromSmaller.page, place: fromSmaller,
                                      size: NSSize(width: 1600, height: 2000))
        try require(larger.view.scaleFactorForSizeToFit > fit * 2 + 0.01, "The larger view does not fit page 3 at more than twice the smaller fit")
        let (_, largerDetail) = try shown(larger, page: 3)
        try require(larger.currentPage == 3 && larger.view.autoScales &&
                    abs(larger.view.scaleFactor - larger.view.scaleFactorForSizeToFit) < 0.001,
                    "Opened again in a view that fits the page at more than that scale: \(largerDetail); " +
                    "it must show page 3 at the fit")
        larger.view.removeFromSuperview()
        await larger.close().value

        // Not for another layout, another PDF, or once another page is asked for.
        let continuous = try await opened(url, .continuous, at: 3, place: place, size: size)
        try requireFittedAtTop(continuous, page: 3, "Continuous given a place taken in 1-up")
        continuous.view.removeFromSuperview()
        await continuous.close().value
        let another = try await opened(copy, .singlePage, at: 3, place: place, size: size)
        try requireFittedAtTop(another, page: 3, "Another PDF given this one's place")
        another.view.removeFromSuperview()
        await another.close().value
        let elsewhere = try await opened(url, .singlePage, at: 5, place: place, size: size)
        try requireFittedAtTop(elsewhere, page: 5, "Page 5 asked for after the place on page 3 was given")
        elsewhere.view.removeFromSuperview()
        await elsewhere.close().value

        // Continuous at the fit, reading the lower half of a page taller than the view.
        let wide = NSSize(width: 700, height: 500)
        let reading = try await opened(url, .continuous, at: 3, place: nil, size: wide)
        guard let page = reading.view.document?.page(at: 2) else { throw Failure(message: "PlaceOnThePage.pdf lost page 3") }
        reading.view.go(to: PDFDestination(page: page, at: CGPoint(x: 0, y: 396)))
        try await settled()
        let lower = topPoint(of: reading.view, on: page)
        let readingFit = reading.view.scaleFactor
        try require(reading.view.autoScales && reading.currentPage == 3 && abs(lower.y - 396) <= 2,
                    "Continuous at the fit did not show the lower half of page 3: \(try shown(reading, page: 3).detail)")
        let lowerPlace = try await released(reading, "Continuous at the fit, lower on page 3")
        try require(lowerPlace.scale == nil, "A page at the fit was given a scale to come back to: \(lowerPlace)")
        let lowerAgain = try await opened(url, .continuous, at: lowerPlace.page, place: lowerPlace, size: wide)
        try requirePlace(lowerAgain, page: 3, scale: readingFit, point: lower,
                         "Continuous at the fit given the place taken lower on page 3")
        try require(lowerAgain.view.autoScales, "Continuous came back to a page at the fit, but not fitted to the view")
        lowerAgain.view.removeFromSuperview()
        await lowerAgain.close().value

        // 16:9 slides in Continuous in a view the shape of an iPhone held upright. The reader's page
        // is the first page wholly in view, slide 4, with the lower part of slide 3 above it: the
        // view's corner is on slide 3. The next reader shows the same part of slide 3 above slide 4,
        // and its page is still slide 4.
        let slidesURL = root.appendingPathComponent("PlaceSlides.pdf")
        let slidesDocument = PDFDocument()
        for index in 0..<12 {
            let page = PDFPage()
            page.setBounds(CGRect(x: 0, y: 0, width: 960, height: 540), for: .mediaBox)
            slidesDocument.insert(page, at: index)
        }
        try require(slidesDocument.write(to: slidesURL), "Could not write PlaceSlides.pdf")
        let upright = NSSize(width: 402, height: 874)
        let slides = try await opened(slidesURL, .continuous, at: 4, place: nil, size: upright)
        guard let slideThree = slides.view.document?.page(at: 2), let slideFour = slides.view.document?.page(at: 3) else {
            throw Failure(message: "PlaceSlides.pdf lost a page")
        }
        slides.view.go(to: PDFDestination(page: slideThree, at: CGPoint(x: 0, y: 216)))
        try await settled()
        let above = topPoint(of: slides.view, on: slideFour)
        try require(slides.currentPage == 4 && above.y > 540 + 100,
                    "Slides in Continuous did not show the lower part of slide 3 above slide 4 with the reader on slide 4: " +
                    (try shown(slides, page: 4).detail))
        let slidesPlace = try await released(slides, "Slides in Continuous, on slide 4 below part of slide 3")
        let slidesAgain = try await opened(slidesURL, .continuous, at: slidesPlace.page, place: slidesPlace, size: upright)
        let (back, backDetail) = try shown(slidesAgain, page: 4)
        try require(slidesAgain.currentPage == 4 && slidesAgain.view.autoScales &&
                    abs(back.x - above.x) <= 2 && abs(back.y - above.y) <= 2,
                    "Slides in Continuous given the place taken on slide 4 below part of slide 3: \(backDetail); it must be " +
                    "on slide 4 at the fit with (" + String(format: "%.1f", above.x) + ", " + String(format: "%.1f", above.y) +
                    ") of slide 4 at the view's top-left corner")
        slidesAgain.view.removeFromSuperview()
        await slidesAgain.close().value
        print("PASS: a reader made again comes back to its place on the page: 1-up at twice the fit, halfway down page 3, at the same scale with the same point at the view's top-left corner, after Sheaf leaves the screen and after one or two low-memory warnings; in a smaller view at that scale and point, and at the fit in a view whose fit is larger; Continuous at the fit lower on a tall page, and with part of the page before it above the first page wholly in view, which stays the reader's page; a place is not used for Continuous, another PDF or another page, which open at the page at the fit")
    }

    private static func recoverReadingPlaces(root: URL) throws {
        let suite = "Sheaf.RecoverReading." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(message: "No test preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "sheaf.continueReading", digest = String(repeating: "c", count: 64)
        let store = try PDFLibraryStore(storageDirectory: root.appendingPathComponent("ReadingRecovery"))
        let papers = try (1...7).map {
            try PDFFileObservation(relativePath: "Paper\($0).pdf", sha256: digest, byteCount: 42)
        }
        _ = store.reconcile(observed: papers, scanIsComplete: true)
        typealias Entry = SheafReadingList.Entry
        let entries = store.documents.enumerated().map {
            Entry(id: $0.element.id, digest: digest, page: $0.offset + 2, pageCount: 10)
        }
        try require(entries.count == 7, "Missing a reading fixture")
        let invalid = Entry(id: entries[0].id, digest: digest, page: 1, pageCount: 10)
        let duplicate = Entry(id: entries[0].id, digest: digest, page: 9, pageCount: 10)
        let data = try JSONEncoder().encode([invalid, entries[0], duplicate] + entries.dropFirst())
        guard var rows = try JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw Failure(message: "Expected an array of positions")
        }
        rows.insert(["id": entries[1].id.uuidString, "page": "unknown"], at: 3)
        rows.insert(NSNull(), at: 4)
        let mixed = try JSONSerialization.data(withJSONObject: rows)
        defaults.set(mixed, forKey: key)
        let reading = SheafReadingList(preferences: defaults)
        try require(reading.entries(in: store) == Array(entries.prefix(6)) && defaults.data(forKey: key) == mixed,
                    "One malformed position displaced a valid place or rewrote the preference")
        let next = entries[6]
        reading.record(id: next.id, digest: digest, page: next.page, count: next.pageCount)
        let saved = [next] + entries.prefix(5)
        try require(SheafReadingList(preferences: defaults).entries(in: store) == saved,
                    "The next visit lost the recovered order or exceeded six positions")
        let broken = Data("[{".utf8)
        defaults.set(broken, forKey: key)
        try require(SheafReadingList(preferences: defaults).entries(in: store).isEmpty && defaults.data(forKey: key) == broken,
                    "An unreadable list was used or rewritten")
        print("PASS: Continue Reading recovers independent valid positions and preserves their order on the next visit")
    }

    private static func continueReading(root: URL) throws {
        let suite = "SheafReadingChecks." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(message: "No test preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = try PDFLibraryStore(storageDirectory: root.appendingPathComponent("Reading"))
        let digest = String(repeating: "a", count: 64)
        let first = try PDFFileObservation(relativePath: "One.pdf", sha256: digest, byteCount: 42)
        let copy = try PDFFileObservation(relativePath: "Copy.pdf", sha256: digest, byteCount: 42)
        _ = store.reconcile(observed: [first, copy], scanIsComplete: true)
        guard let one = store.documents.first(where: { $0.relativePath == first.relativePath }),
              let two = store.documents.first(where: { $0.relativePath == copy.relativePath }) else {
            throw Failure(message: "Missing reading fixtures")
        }
        let reading = SheafReadingList(preferences: defaults)
        for page in [0, 1, 5] { reading.record(id: one.id, digest: digest, page: page, count: 4) }
        try require(reading.entries(in: store).isEmpty, "A preview or invalid page became reading progress")
        reading.record(id: one.id, digest: digest, page: 2, count: 4)
        reading.record(id: two.id, digest: digest, page: 4, count: 4)
        reading.record(id: one.id, digest: digest, page: 3, count: 4)
        reading.record(id: one.id, digest: digest, page: 1, count: 4)
        // The old reader was released. Dismissal can be observed while the
        // temporary match is still current, before the fallback page request.
        typealias Progress = SheafReadingList.Progress
        let preview = Progress(page: 2, finding: true)
        let dismissed = Progress(page: 2, finding: false)
        let origin = Progress(page: 1, finding: false)
        for (before, now) in [(origin, preview), (preview, dismissed), (dismissed, origin)] {
            if let page = now.pageToRemember(after: before, keepingMatch: false) {
                reading.record(id: one.id, digest: digest, page: page, count: 4)
            }
        }
        try require(dismissed.pageToRemember(after: preview, keepingMatch: true) == 2,
                    "Done failed to keep the match")
        try require(origin.pageToRemember(after: preview, keepingMatch: false) == nil,
                    "Synchronous Return wrote a Find preview")
        try require(Progress(page: 4, finding: false).pageToRemember(after: origin, keepingMatch: false) == 4,
                    "Navigation after Return stopped recording progress")
        let restored = SheafReadingList(preferences: defaults)
        let entries = restored.entries(in: store)
        try require(entries.map(\.id) == [one.id, two.id] && entries.map(\.page) == [3, 4] && entries[0].pageCount == 4,
                    "Continue Reading lost page progress, order or the distinction between two copies")
        store.hide(one)
        try require(restored.entries(in: store).map(\.id) == [two.id], "Continue Reading showed a hidden PDF")
        store.unhide(one)
        let changed = try PDFFileObservation(relativePath: first.relativePath, sha256: String(repeating: "b", count: 64), byteCount: 43)
        _ = store.reconcile(observed: [changed], scanIsComplete: true)
        try require(restored.entries(in: store).isEmpty, "Continue Reading offered a changed or missing PDF")
        _ = store.reconcile(observed: [first, copy], scanIsComplete: true)
        try require(restored.entries(in: store) == entries, "A temporary absence erased reading progress")
        restored.forget(ids: [two.id])
        try require(SheafReadingList(preferences: defaults).entries(in: store).map(\.id) == [one.id],
                    "Removing one place changed another or did not persist")
        for _ in 0..<SheafReadingList.limit { restored.record(id: UUID(), digest: digest, page: 2, count: 4) }
        try require(restored.entries(in: store).isEmpty, "Reading places exceeded the bound or showed an unknown PDF")
        restored.record(id: one.id, digest: digest, page: 2, count: 4)
        restored.clear()
        try require(SheafReadingList(preferences: defaults).entries(in: store).isEmpty, "Cleared reading places returned")
        print("PASS: Continue Reading restores recent places by PDF and version, filters unavailable PDFs and honors removal")
    }

    /// ATTR-2: the sidebar and the overview say the same of a PDF that is not ready to read, from
    /// one mapping. The overview said only whether a PDF was no longer in the folder, so a PDF that
    /// could not be read showed a plain cover with no reason, on screen and to VoiceOver alike. A
    /// PDF no longer in the folder says so first, whatever its reading came to. One that could not
    /// be read or needs review is listed under Needs attention, which the overview marks on its
    /// cover and says in place of its path in the list. One waiting or being read says so, with
    /// its message, and keeps its path. One that is ready says nothing.
    private static func statusesAreSharedWithTheOverview(root: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: root.appendingPathComponent("Statuses"))
        let names = ["Ready", "Waiting", "In iCloud", "Reading", "Partly read", "Review", "Failed", "Missing", "Missing failed"]
        let hex = Array("0123456789abcdef")
        let files = try names.enumerated().map { index, name in
            try PDFFileObservation(relativePath: name + ".pdf", sha256: String(repeating: hex[index + 1], count: 64), byteCount: 42)
        }
        _ = store.reconcile(observed: files, scanIsComplete: true)
        func record(_ name: String) throws -> PDFRecord {
            guard let record = store.documents.first(where: { $0.relativePath == name + ".pdf" }) else {
                throw Failure(message: "No record for \(name).pdf")
            }
            return record
        }
        let ready = try record("Ready"), waiting = try record("Waiting"), inICloud = try record("In iCloud")
        let reading = try record("Reading"), partlyRead = try record("Partly read"), review = try record("Review")
        let failed = try record("Failed"), missing = try record("Missing"), missingFailed = try record("Missing failed")
        let iCloudMessage = "Not on this device yet. Open it to download it from iCloud."
        try require(store.saveProcessing {
            ready.processingState = .ready
            inICloud.processingMessage = iCloudMessage
            reading.processingState = .indexing
            partlyRead.processingState = .indexing
            partlyRead.processingMessage = "Read 4 of 12 pages…"
            review.processingState = .review
            review.processingMessage = "Some pages have no text that can be searched."
            for unreadable in [failed, missingFailed] {
                unreadable.processingState = .failed
                unreadable.processingMessage = "The file could not be opened as a PDF."
            }
        }, "The reading states could not be saved")
        // A complete scan that does not find two of the files.
        _ = store.reconcile(observed: files.filter { !$0.relativePath.hasPrefix("Missing") }, scanIsComplete: true)
        try require(missing.isMissing && missingFailed.isMissing && missingFailed.processingState == .failed &&
                    !failed.isMissing && waiting.processingState == .queued && !waiting.isMissing,
                    "The scan did not leave two PDFs missing, one of them failed, and the rest in the folder")

        // What each PDF must say and with which symbol, whether it needs attention, and the line
        // under its title in the overview's list. The PDF that could not be read comes first.
        let expected: [(what: String, document: PDFRecord, text: String?, image: String?, attention: Bool, line: String)] = [
            ("that could not be read", failed, "Could not be read", "exclamationmark.circle", true, "Could not be read"),
            ("no longer in the folder", missing, "No longer in the folder", "questionmark.folder", true, "No longer in the folder"),
            ("no longer in the folder whose reading failed", missingFailed, "No longer in the folder", "questionmark.folder", true,
             "No longer in the folder"),
            ("that needs review", review, "Needs review", "exclamationmark.circle", true, "Needs review"),
            ("waiting to be read", waiting, "Waiting to be read", "clock", false, "Waiting.pdf"),
            ("waiting in iCloud", inICloud, iCloudMessage, "clock", false, "In iCloud.pdf"),
            ("being read", reading, "Reading…", "text.viewfinder", false, "Reading.pdf"),
            ("partly read", partlyRead, "Read 4 of 12 pages…", "text.viewfinder", false, "Partly read.pdf"),
            ("ready to read", ready, nil, nil, false, "Ready.pdf")
        ]
        let outline = SheafOutline(documents: store.documents, collections: [], topics: [], sort: .newest, now: .now)
        let underAttention = Set(outline.members(of: .needsAttention).map(\.id))
        for item in expected {
            let status = SheafOutline.status(of: item.document)
            let said = status.map { "\"\($0.text)\" with \($0.image)" + ($0.needsAttention ? ", needing attention" : "") } ?? "nothing"
            try require(status?.text == item.text && status?.image == item.image && (status?.needsAttention ?? false) == item.attention,
                        "A PDF \(item.what) must say " + (item.text.map { "\"\($0)\" with \(item.image ?? "")" } ?? "nothing") +
                        (item.attention ? ", needing attention" : "") + "; it says \(said)")
            try require(underAttention.contains(item.document.id) == item.attention,
                        "A PDF \(item.what) is " + (item.attention ? "not listed" : "listed") + " under Needs attention, " +
                        "though its status says it " + (item.attention ? "needs" : "does not need") + " attention")
            let line = SheafOutline.overviewLine(of: item.document)
            try require(line == item.line,
                        "The overview's list must say \"\(item.line)\" under the title of a PDF \(item.what); it says \"\(line)\"")
        }
        print("PASS: the sidebar and the overview say the same of a PDF that is not ready to read, from one mapping: one that could not be read says Could not be read and one that needs review says Needs review, each listed under Needs attention, which the overview marks on its cover and says in place of its path in the list; a PDF no longer in the folder says so first, even after its reading failed; one waiting or being read says so, with its message, and keeps its path; one that is ready says nothing")
    }

    /// PERF-4: the sidebar lists Saved Passages while a shown PDF has saved passages, those that
    /// cannot be read included, and those of a PDF no longer in the folder, which the list still
    /// shows. Each time the sidebar was drawn, it went through every record to find out. The outline
    /// finds out in its one read of each record, so an outline says what was saved when it was
    /// built, and the one built after the next saved change says what is saved then. Each says what
    /// going through every record says at that time.
    private static func savedPassagesRowComesFromTheOutline(root: URL) throws {
        let store = try PDFLibraryStore(storageDirectory: root.appendingPathComponent("PassagesRow"))
        let hex = Array("0123456789abcdef")
        let files = try ["Atlas", "Ledger", "Notebook"].enumerated().map { index, name in
            try PDFFileObservation(relativePath: name + ".pdf", sha256: String(repeating: hex[index + 1], count: 64), byteCount: 42)
        }
        _ = store.reconcile(observed: files, scanIsComplete: true)
        func record(_ name: String) throws -> PDFRecord {
            guard let record = store.documents.first(where: { $0.relativePath == name + ".pdf" }) else {
                throw Failure(message: "No record for \(name).pdf")
            }
            return record
        }
        let atlas = try record("Atlas"), ledger = try record("Ledger"), notebook = try record("Notebook")
        /// An outline built now. It must list Saved Passages as `listed` says, as going through every
        /// record does, and still read each record once.
        func outline(listing listed: Bool, _ what: String) throws -> SheafOutline {
            let built = SheafOutline(documents: store.documents, collections: [], topics: [], sort: .newest, now: .now)
            let walked = store.documents.contains { !$0.isHidden && $0.hasSavedPassages }
            try require(built.hasVisiblePassages == listed && walked == listed,
                        "\(what), the outline " + (built.hasVisiblePassages ? "lists" : "does not list") + " Saved Passages, " +
                        "and going through every record finds " + (walked ? "a shown PDF with saved passages" : "none"))
            try require(built.recordReads == store.documents.count,
                        "\(what), the outline read \(built.recordReads) records for \(store.documents.count) PDFs")
            return built
        }

        let before = try outline(listing: false, "With no passages saved")
        try require(store.savePassage(in: atlas, digest: atlas.sha256, page: 1, quote: "Tide tables", note: ""),
                    "No passage could be saved on Atlas.pdf")
        try require(!before.hasVisiblePassages, "The outline built before a passage was saved lists Saved Passages")
        let saved = try outline(listing: true, "With a passage saved on a shown PDF")
        try require(store.hide(atlas), "Atlas.pdf could not be hidden")
        _ = try outline(listing: false, "With the only PDF that has a passage hidden")
        try require(saved.hasVisiblePassages, "The outline built while Atlas.pdf was shown changed when it was hidden")

        // Passages that cannot be read count, and Saved Passages says they cannot be read.
        try require(store.saveProcessing { ledger.savedPassagesData = Data("[{".utf8) } && ledger.hasUnreadablePassages,
                    "Unreadable passages could not be set up")
        _ = try outline(listing: true, "With unreadable passages on a shown PDF")
        try require(store.hide(ledger), "Ledger.pdf could not be hidden")
        _ = try outline(listing: false, "With every PDF that has passages hidden")

        // So do those of a PDF no longer in the folder.
        try require(store.savePassage(in: notebook, digest: notebook.sha256, page: 2, quote: "Field notes", note: ""),
                    "No passage could be saved on Notebook.pdf")
        _ = store.reconcile(observed: files.filter { $0.relativePath != "Notebook.pdf" }, scanIsComplete: true)
        try require(notebook.isMissing, "Notebook.pdf was not found to be no longer in the folder")
        _ = try outline(listing: true, "With a passage saved on a shown PDF no longer in the folder")
        print("PASS: the outline lists Saved Passages from its one read of each record, as going through every record did: while a shown PDF has saved passages, unreadable ones and those of a PDF no longer in the folder included, and not for a hidden PDF's; an outline built before a passage was saved does not list it, and the next one does")
    }

    /// USE-4: a PDF that is moved, renamed or removed while it is open is not damaged, and
    /// it is not "unchanged in your folder": no file is there. The reader said both, and
    /// Retry said them again, until the next scan of the folder. It must say the PDF is no
    /// longer where it was and that what the user wrote about it is kept. A file that is
    /// there and cannot be read keeps the sentence about a damaged file.
    private static func removedAfterOpeningSaysSo(root: URL, budget: BackgroundWorkBudget) async throws {
        let url = root.appendingPathComponent("RemovedAfterOpening.pdf")
        let renamed = root.appendingPathComponent("RemovedAfterOpening renamed.pdf")
        let document = PDFDocument()
        for index in 0..<12 {
            let page = PDFPage()
            page.setBounds(CGRect(x: 0, y: 0, width: 300, height: 400), for: .mediaBox)
            document.insert(page, at: index)
        }
        try require(document.write(to: url), "Could not write a 12-page synthetic PDF")
        let pdf = try Data(contentsOf: url)
        let damaged = PDFThumbnailRenderer.ThumbnailError.unreadable.localizedDescription

        if getuid() != 0 {
            let path = url.resolvingSymlinksInPath()
            let manager = FileManager.default
            let permissions = try manager.attributesOfItem(atPath: path.path)[.posixPermissions] ?? 0o644
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: path.path)
            defer { try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: path.path) }
            for layout in [PDFReadingLayout.singlePage, .contactSheet] {
                let blocked = PDFReaderController(workBudget: budget)
                await blocked.open(path, layout: layout, separateCover: false)
                try require(blocked.pageCount == 0 && !blocked.requiresPassword &&
                            blocked.errorMessage == PDFFolder.FolderError.fileAccessDenied.localizedDescription,
                            "A permission failure at the final PDF read was reported as damage or a missing file")
                await blocked.close().value
            }
            print("PASS: the reader distinguishes a permission denial during parsing from damage or removal")
        }

        let reader = PDFReaderController(workBudget: budget)
        func prepared(_ what: String) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while reader.preparingDocument {
                try require(ContinuousClock.now < deadline, "\(what): the reader never finished reading the file")
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func requireGone(_ what: String) throws {
            let message = reader.errorMessage ?? "none"
            try require(message.contains("your folder") && !message.contains("damaged") && !message.contains("unchanged"),
                        "\(what): an open PDF whose file is gone must be said to be gone (message: \(message))")
            try require(message.contains("PDF") && message.contains("moved, renamed, or removed") &&
                        message.contains("title, notes, tags, and collections are kept"),
                        "\(what): the reader must say the PDF may have been moved, renamed, or removed, and that " +
                        "its title, notes, tags, and collections are kept (message: \(message))")
            try require(reader.pageCount == 0 && !reader.requiresPassword && !reader.hasNativeDocument,
                        "\(what): a PDF whose file is gone kept pages, a password prompt, or a PDF view")
        }
        func requireOpen(_ what: String) throws {
            try require(reader.pageCount == 12 && reader.errorMessage == nil,
                        "\(what): the PDF must open with 12 pages and no message " +
                        "(message: \(reader.errorMessage ?? "none"), \(reader.pageCount) pages)")
        }

        // Removed while the contact sheet is open, then a reading layout is chosen.
        await reader.open(url, layout: .contactSheet, separateCover: false)
        try requireOpen("Before the file is removed")
        try FileManager.default.removeItem(at: url)
        reader.setLayout(.singlePage, separateCover: false)
        try await prepared("leaving the contact sheet")
        try requireGone("leaving the contact sheet")
        let gone = reader.errorMessage
        try require(PDFReaderController.unreadableMessage(for: url) == gone,
                    "The reader did not say what unreadableMessage(for:) says of a file that is gone")
        // Retry while the file is still gone says the same, whichever layout is chosen by then.
        for layout in [PDFReadingLayout.singlePage, .contactSheet] {
            await reader.open(url, layout: layout, separateCover: false)
            try requireGone("Retry while the file is still gone (\(layout))")
            try require(reader.errorMessage == gone,
                        "Retry (\(layout)) did not repeat what the reader said first: \(reader.errorMessage ?? "none")")
        }

        // Something that is not a PDF is at the path now: a file is there and cannot be shown.
        let notPDF = Data("this is not a pdf".utf8)
        try notPDF.write(to: url, options: .atomic)
        await reader.open(url, layout: .singlePage, separateCover: false)
        try require(reader.errorMessage == damaged && reader.pageCount == 0 &&
                    PDFReaderController.unreadableMessage(for: url) == damaged,
                    "A file that is there and is not a PDF must keep the damaged-file sentence " +
                    "(message: \(reader.errorMessage ?? "none"), \(reader.pageCount) pages)")
        try require(try Data(contentsOf: url) == notPDF, "The reader changed a file it could not read")
        try pdf.write(to: url, options: .atomic)
        await reader.open(url, layout: .singlePage, separateCover: false)
        try requireOpen("After the PDF is written back")

        // Renamed while the reader is paused for low memory, then reopened and retried.
        reader.pauseForMemoryPressure()
        try FileManager.default.moveItem(at: url, to: renamed)
        reader.resumeAfterMemoryPressure()
        try await prepared("reopening a renamed PDF after a low-memory pause")
        try requireGone("reopening a renamed PDF after a low-memory pause")
        await reader.open(url, layout: .singlePage, separateCover: false)
        try requireGone("Retry while the PDF still has another name")
        try require(try Data(contentsOf: renamed) == pdf && !FileManager.default.fileExists(atPath: url.path),
                    "The reader changed or brought back a PDF that was renamed")
        try FileManager.default.moveItem(at: renamed, to: url)
        await reader.open(url, layout: .singlePage, separateCover: false)
        try requireOpen("After the PDF has its name back")
        await reader.close().value
        print("PASS: an open PDF whose file is gone is said to be gone, not damaged: removed while the contact sheet is open, or renamed during a low-memory pause, the reader says the PDF is no longer where it was in your folder, that it may have been moved, renamed, or removed, and that its title, notes, tags, and collections are kept; Retry says the same in 1-up and the contact sheet; a file that is there and is not a PDF keeps the damaged-file sentence; the PDF opens with its 12 pages once it is back")
    }

    /// In 1-up and 2-up a page can be enlarged, never made smaller than it fits the view:
    /// zooming out stops at the fit, at whatever size the view has and whichever page is
    /// shown. Continuous can still be zoomed out.
    private static func pagedLayoutsNeverShrinkBelowFit(root: URL, budget: BackgroundWorkBudget) async throws {
        let url = root.appendingPathComponent("MixedPageSizes.pdf")
        let document = PDFDocument()
        let sizes = [CGSize(width: 612, height: 792), CGSize(width: 306, height: 396), CGSize(width: 612, height: 792),
                     CGSize(width: 612, height: 792)]
        for (index, size) in sizes.enumerated() {
            let page = PDFPage()
            page.setBounds(CGRect(origin: .zero, size: size), for: .mediaBox)
            document.insert(page, at: index)
        }
        try require(document.write(to: url), "Could not write MixedPageSizes.pdf")

        let reader = PDFReaderController(workBudget: budget)
        await reader.open(url, layout: .singlePage, separateCover: false)
        try require(reader.pageCount == 4 && reader.errorMessage == nil, "MixedPageSizes.pdf did not open")
        let view = reader.view
        var size = NSSize(width: 700, height: 900)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        func resize(_ new: NSSize) {
            size = new
            window.setContentSize(new)
            view.frame = NSRect(origin: .zero, size: new)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func settled() async throws { try await Task.sleep(for: .milliseconds(400)) }
        /// The page's size on screen, against the view's.
        func requireFitted(_ what: String) throws {
            guard let page = view.currentPage else { throw Failure(message: "\(what): no page is shown") }
            let frame = view.convert(page.bounds(for: view.displayBox), from: page)
            let detail = " (scale \(view.scaleFactor), fit \(view.scaleFactorForSizeToFit), smallest \(view.minScaleFactor), " +
                "page \(Int(frame.width)) x \(Int(frame.height)) in \(Int(size.width)) x \(Int(size.height)))"
            try require(abs(view.scaleFactor - view.scaleFactorForSizeToFit) < 0.001,
                        "\(what): the page must be at the scale that fits" + detail)
            try require(frame.width <= size.width + 1 && frame.height <= size.height + 1 &&
                        (frame.width >= size.width * 0.8 || frame.height >= size.height * 0.8),
                        "\(what): the page must fill the view in one direction and fit in the other" + detail)
        }
        func tryToShrink(_ what: String) async throws {
            view.scaleFactor = view.scaleFactorForSizeToFit * 0.4
            try await settled()
            try requireFitted(what + ", asked for 40% of the fit")
            for _ in 0..<4 { view.zoomOut(nil) }
            try await settled()
            try requireFitted(what + ", Zoom Out four times")
        }

        resize(size)
        try await settled()
        try requireFitted("1-up, first shown")
        try await tryToShrink("1-up")

        // Enlarging still works, and zooming back out stops at the fit.
        let fit = view.scaleFactorForSizeToFit
        view.scaleFactor = fit * 2
        try await settled()
        try require(abs(view.scaleFactor - fit * 2) < 0.001, "1-up could not be enlarged to twice the fit (scale \(view.scaleFactor), fit \(fit))")
        try await tryToShrink("1-up after enlarging")

        // A smaller view fits at a smaller scale; a larger one at a larger.
        for new in [NSSize(width: 400, height: 500), NSSize(width: 1100, height: 1300), NSSize(width: 900, height: 500)] {
            resize(new)
            try await settled()
            try requireFitted("1-up resized to \(Int(new.width)) x \(Int(new.height))")
            try await tryToShrink("1-up at \(Int(new.width)) x \(Int(new.height))")
        }

        // Page 2 is half the size, so it fits at twice the scale; page 3 at the first again.
        for number in [2, 3] {
            reader.go(to: number)
            try await settled()
            try requireFitted("1-up on page \(number)")
            try await tryToShrink("1-up on page \(number)")
        }
        // Enlarged on a large page, then a turn to the small one: never smaller than its fit.
        view.scaleFactor = view.scaleFactorForSizeToFit * 1.3
        try await settled()
        reader.go(to: 2)
        try await settled()
        try require(view.scaleFactor >= view.scaleFactorForSizeToFit - 0.001,
                    "A turn to a smaller page left it smaller than it fits (scale \(view.scaleFactor), fit \(view.scaleFactorForSizeToFit))")

        reader.setLayout(.twoUp, separateCover: false)
        reader.go(to: 3)
        try await settled()
        try require(abs(view.scaleFactor - view.scaleFactorForSizeToFit) < 0.001, "2-up is not at the scale that fits")
        view.scaleFactor = view.scaleFactorForSizeToFit * 0.4
        try await settled()
        try require(view.scaleFactor >= view.scaleFactorForSizeToFit - 0.001,
                    "2-up was made smaller than it fits (scale \(view.scaleFactor), fit \(view.scaleFactorForSizeToFit))")

        reader.setLayout(.continuous, separateCover: false)
        try await settled()
        let continuousFit = view.scaleFactorForSizeToFit
        view.scaleFactor = continuousFit * 0.5
        try await settled()
        try require(view.scaleFactor < continuousFit * 0.75,
                    "Continuous could not be zoomed out (scale \(view.scaleFactor), fit \(continuousFit))")
        reader.setLayout(.singlePage, separateCover: false)
        try await settled()
        try requireFitted("Back to 1-up from a zoomed-out Continuous")

        view.removeFromSuperview()
        await reader.close().value
        window.close()
        print("PASS: in 1-up and 2-up a page is never smaller than it fits: asking for a smaller scale or Zoom Out stops at the fit, after enlarging, at four view sizes, and on a page half the size of its neighbours; a page can still be enlarged; Continuous can still be zoomed out, and going back to 1-up fits the page again")
    }

    /// FUNC-1: PDFKit fills in a form as its fields are typed into, but only in the reader's copy
    /// of the PDF. Sheaf never writes the file, so what was typed was lost without a word when that
    /// copy went: at Contact sheet, a low-memory pause, the background, or another PDF. In the
    /// reader's document each field that holds a value must be read-only, however the document was
    /// read, and the reader must say the PDF has form fields. A push button holds no value, and
    /// PDFKit does nothing when a read-only one is clicked, so it keeps its action. The file is never
    /// changed. A form with nothing left to fill in is not said to have fields, and a PDF whose
    /// catalog has no form is not looked through page by page.
    private static func formFieldsAreReadOnly(root: URL, plain: URL, budget: BackgroundWorkBudget) async throws {
        let url = root.appendingPathComponent("FormSynthetic.pdf")
        let locked = root.appendingPathComponent("LockedFormSynthetic.pdf")
        try syntheticForm().write(to: url, options: .atomic)
        try syntheticLockedForm().write(to: locked, options: .atomic)
        let bytes = try Data(contentsOf: url)
        for (fixture, name) in [(url, "form"), (locked, "locked form")] {
            guard let document = CGPDFDocument(fixture as CFURL) else {
                throw Failure(message: "CoreGraphics could not read the \(name) fixture")
            }
            // The catalog belongs to its document, which must outlive the lookup.
            let hasForm = withExtendedLifetime(document) {
                var form: CGPDFDictionaryRef?
                return document.catalog.map { CGPDFDictionaryGetDictionary($0, "AcroForm", &form) } ?? false
            }
            try require(hasForm, "The \(name) fixture's catalog has no /AcroForm")
        }
        /// The form fields of `document`, by name.
        func fields(of document: PDFDocument?) -> [String: PDFAnnotation] {
            guard let document else { return [:] }
            var fields: [String: PDFAnnotation] = [:]
            for index in 0..<document.pageCount {
                for annotation in document.page(at: index)?.annotations ?? [] where annotation.type == "Widget" {
                    fields[annotation.fieldName ?? ""] = annotation
                }
            }
            return fields
        }
        // Read by PDFKit alone, the text field and the check box can be filled in.
        let own = fields(of: PDFDocument(url: url))
        try require(own["Name"]?.isActivatableTextField == true && own["Agree"]?.isReadOnly == false &&
                    own["Agree"]?.widgetControlType == .checkBoxControl &&
                    own["Next"]?.widgetControlType == .pushButtonControl && own["Next"]?.action is PDFActionGoTo,
                    "PDFKit does not read the form fixture as a text field and a check box that can be filled in " +
                    "and a push button (fields: \(own.keys.sorted()))")

        let reader = PDFReaderController(workBudget: budget)
        func prepared(_ what: String) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while reader.preparingDocument {
                try require(ContinuousClock.now < deadline, "\(what): the reader never finished reading the file")
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        /// Asks for the reader's view, which reads the document on the main actor when no read is ready.
        func requireReadOnly(_ what: String) throws {
            let shown = fields(of: reader.view.document)
            try require(shown.count == 3, "\(what): the reader's document has \(shown.count) form fields, not 3")
            let fillable = ["Name", "Agree"].filter {
                shown[$0]?.isReadOnly != true || shown[$0]?.isActivatableTextField == true
            }
            try require(fillable.isEmpty, "\(what): \(fillable.joined(separator: " and ")) can still be filled in; " +
                        "each field that holds a value must be read-only in the reader's document")
            try require(shown["Next"]?.isReadOnly == false && shown["Next"]?.action is PDFActionGoTo,
                        "\(what): the push button was made read-only or lost its action, so it would do nothing when clicked")
            try require(reader.hasFormFields, "\(what): the reader does not say this PDF has form fields")
            try require(try Data(contentsOf: url) == bytes, "\(what): the PDF in the folder was changed")
        }

        // Opened in 1-up: the document is read off the main actor before the view asks for it.
        await reader.open(url, layout: .singlePage, separateCover: false)
        try require(reader.pageCount == 2 && reader.errorMessage == nil, "The form fixture did not open")
        try requireReadOnly("Opened in 1-up")
        try require(reader.formPagesExamined == 2,
                    "Opening the form looked through \(reader.formPagesExamined) pages for fields, not its 2")
        // To the contact sheet and back: once after the reading layout's own read, and once with
        // the view asked for at once, which reads the document on the main actor.
        reader.setLayout(.contactSheet, separateCover: false)
        try require(!reader.hasNativeDocument, "The contact sheet kept a PDF view")
        reader.setLayout(.singlePage, separateCover: false)
        try await prepared("Back in 1-up from the contact sheet")
        try requireReadOnly("Back in 1-up from the contact sheet")
        reader.setLayout(.contactSheet, separateCover: false)
        reader.setLayout(.singlePage, separateCover: false)
        try requireReadOnly("Back in 1-up from the contact sheet, the view asked for at once")
        try await prepared("Back in 1-up from the contact sheet, the view asked for at once")
        reader.pauseForMemoryPressure()
        reader.resumeAfterMemoryPressure()
        try await prepared("Reopened after a low-memory pause")
        try requireReadOnly("Reopened after a low-memory pause")
        await reader.close().value
        try require(!reader.hasFormFields, "A closed reader still says its PDF has form fields")

        // The contact sheet reads no document, so nothing is known of fields until a reading layout
        // reads it: by its own read, or on the main actor when the view is asked for at once.
        for atOnce in [false, true] {
            let what = "Opened in the contact sheet, then 1-up" + (atOnce ? " with the view asked for at once" : "")
            await reader.open(url, layout: .contactSheet, separateCover: false)
            try require(reader.pageCount == 2 && !reader.hasFormFields, "\(what): the contact sheet said the PDF has form fields")
            reader.setLayout(.singlePage, separateCover: false)
            if !atOnce { try await prepared(what) }
            try requireReadOnly(what)
            try await prepared(what)
            await reader.close().value
        }

        // A form with nothing left to fill in: its fields are read-only, and it is not said to have any.
        await reader.open(locked, layout: .singlePage, separateCover: false)
        let lockedFields = fields(of: reader.view.document)
        try require(lockedFields.count == 2 && lockedFields.values.allSatisfy(\.isReadOnly) && !reader.hasFormFields,
                    "A form whose only fields are a read-only text field and a signature was said to have fields " +
                    "to fill in, or its fields are not read-only (\(lockedFields.mapValues(\.isReadOnly)), " +
                    "said to have fields: \(reader.hasFormFields))")
        await reader.close().value

        // A PDF without a form is not looked through, whichever way the reader reads it.
        let examined = reader.formPagesExamined
        await reader.open(plain, layout: .singlePage, separateCover: false)
        try require(reader.pageCount == 4 && reader.view.document != nil, "The plain PDF did not open")
        reader.setLayout(.contactSheet, separateCover: false)
        reader.setLayout(.singlePage, separateCover: false)
        try require(reader.view.document != nil, "The plain PDF did not open again at once from the contact sheet")
        try await prepared("The plain PDF, back from the contact sheet at once")
        reader.setLayout(.contactSheet, separateCover: false)
        reader.setLayout(.singlePage, separateCover: false)
        try await prepared("The plain PDF, back from the contact sheet")
        try require(reader.view.document != nil, "The plain PDF did not open again from the contact sheet")
        try require(reader.formPagesExamined == examined && !reader.hasFormFields,
                    "A PDF without a form was looked through page by page for fields " +
                    "(\(reader.formPagesExamined - examined) pages), or was said to have form fields")
        await reader.close().value
        try require(try Data(contentsOf: url) == bytes, "The form PDF in the folder was changed")
        print("PASS: a PDF with a form shows each field that holds a value read-only in the reader, opened in 1-up, back from the contact sheet after either read, after a low-memory pause, and opened in the contact sheet first; the reader says it has form fields, the push button keeps its action, and the file is unchanged; a form with nothing left to fill in is not said to have fields; a PDF without a form is not looked through page by page")
    }

    /// FUNC-2: in Continuous, PDFKit's own page is the one under the middle of the view.
    /// When a page is shorter than half the view (slides on an iPhone held upright, letter
    /// pages in a narrow iPad column), that is the page after the one at the top. The
    /// reader said and saved PDFKit's page, so each reopening moved the reading position a
    /// page on, Next page went from page 1 to page 3, and a resize moved it further. The
    /// reader's page must be the page at the top of the view, and must stay it.
    private static func continuousKeepsThePageAtTheTop(root: URL, budget: BackgroundWorkBudget) async throws {
        func twelvePages(_ name: String, _ size: CGSize) throws -> URL {
            let url = root.appendingPathComponent(name)
            let document = PDFDocument()
            for index in 0..<12 {
                let page = PDFPage()
                page.setBounds(CGRect(origin: .zero, size: size), for: .mediaBox)
                document.insert(page, at: index)
            }
            try require(document.write(to: url), "Could not write \(name)")
            let written = PDFDocument(url: url)
            try require(written?.pageCount == 12 && written?.page(at: 3)?.bounds(for: .cropBox).size == size,
                        "\(name) is not 12 pages of \(Int(size.width)) x \(Int(size.height))")
            return url
        }
        // Never shown. As in the app, the view exists first and is given its size afterwards.
        var windows: [NSWindow] = []
        func show(_ view: PDFView, size: NSSize) -> NSWindow {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(view)
            view.frame = NSRect(origin: .zero, size: size)
            window.contentView?.layoutSubtreeIfNeeded()
            windows.append(window)
            return window
        }
        func opened(_ url: URL, at page: Int, size: NSSize) async throws -> (reader: PDFReaderController, window: NSWindow) {
            let reader = PDFReaderController(workBudget: budget)
            await reader.open(url, layout: .continuous, separateCover: false)
            try require(reader.pageCount == 12 && reader.errorMessage == nil, "\(url.lastPathComponent) did not open")
            // The reading position: asked for before the PDF view exists, as the app does.
            reader.go(to: page)
            return (reader, show(reader.view, size: size))
        }
        func closed(_ reader: PDFReaderController) async {
            reader.view.removeFromSuperview()
            await reader.close().value
        }
        /// The page under the view's top edge, and how far below that edge the page starts
        /// (negative when the page starts above it).
        func topPage(of view: PDFView) -> (page: Int, starts: CGFloat)? {
            let inside: CGFloat = 12
            let edge = view.isFlipped ? view.bounds.minY : view.bounds.maxY
            let point = CGPoint(x: view.bounds.midX, y: view.isFlipped ? edge + inside : edge - inside)
            guard let page = view.page(for: point, nearest: true), let document = view.document else { return nil }
            let frame = view.convert(page.bounds(for: view.displayBox), from: page)
            return (document.index(for: page) + 1, view.isFlipped ? frame.minY - edge : edge - frame.maxY)
        }
        /// `atTop`: the page is also the one under the view's top edge and starts at that
        /// edge, as a page the reader was sent to does unless the PDF ends first.
        func requirePage(_ page: Int, in reader: PDFReaderController, atTop: Bool = true, _ what: String) throws {
            let view = reader.view
            let top = topPage(of: view)
            let pdfKit = view.currentPage.flatMap { view.document?.index(for: $0) }.map { $0 + 1 }
            let found = "the reader is on page \(reader.currentPage) with page \(top.map { String($0.page) } ?? "none") " +
                "at the top of the view"
            let detail = " (the top page starts \(top.map { String(Int($0.starts.rounded())) } ?? "?") points below the " +
                "view's top edge; PDFKit's page is \(pdfKit.map(String.init) ?? "none"); the view is " +
                "\(Int(view.bounds.width)) x \(Int(view.bounds.height)))"
            guard atTop else {
                try require(reader.currentPage == page, "\(what): \(found); it must be on page \(page)" + detail)
                return
            }
            try require(reader.currentPage == page && top?.page == page && abs(top?.starts ?? .infinity) <= 12,
                        "\(what): \(found); it must be on page \(page) with that page at the top" + detail)
        }
        func settled() async throws { try await Task.sleep(for: .milliseconds(500)) }

        // 16:9 slides in a view the shape of an iPhone held upright: nearly four to a view.
        let slides = try twelvePages("Slides.pdf", CGSize(width: 960, height: 540))
        let letter = try twelvePages("LetterInANarrowColumn.pdf", CGSize(width: 612, height: 792))
        let upright = NSSize(width: 402, height: 874)
        // Letter pages in a view the shape of a narrow iPad column: nearly two and a half.
        let column = try await opened(letter, at: 4, size: NSSize(width: 320, height: 1032))

        // Opened three times, each time at the page the reader last reported, as the saved
        // reading position is: the position must not move.
        var position = 4
        var current = try await opened(slides, at: position, size: upright)
        for opening in 1...3 {
            try await Task.sleep(for: .seconds(1))
            try requirePage(4, in: current.reader,
                            "Slides opened at page \(position) in an upright view (opening \(opening))")
            position = current.reader.currentPage
            guard opening < 3 else { break }
            if opening == 2 {
                // PDFKit's own page is the next one here, so its own turn back would stay.
                current.reader.previous()
                try await settled()
                try requirePage(3, in: current.reader, "Previous page from page 4")
            }
            await closed(current.reader)
            current = try await opened(slides, at: position, size: upright)
        }
        try requirePage(4, in: column.reader, "Letter pages opened at page 4 in a narrow column")
        await closed(column.reader)

        // PDFKit's own turn forward would go two pages on.
        let reader = current.reader, window = current.window, view = reader.view
        reader.next()
        try await settled()
        try requirePage(5, in: reader, "Next page from page 4")

        // PDFKit moves the view itself when a link inside the PDF is followed.
        guard let third = view.document?.page(at: 2) else { throw Failure(message: "Slides.pdf lost page 3") }
        view.go(to: third)
        try await settled()
        try requirePage(3, in: reader, "A link inside the PDF back to page 3")

        // PDFKit puts its own page at the top when the view's size changes.
        reader.go(to: 5)
        try await settled()
        try requirePage(5, in: reader, "Sent to page 5")
        for size in [NSSize(width: 874, height: 402), NSSize(width: 320, height: 834), upright] {
            window.setContentSize(size)
            view.frame = NSRect(origin: .zero, size: size)
            window.contentView?.layoutSubtreeIfNeeded()
            try await settled()
            try requirePage(5, in: reader, "On page 5, the view resized to \(Int(size.width)) x \(Int(size.height))")
        }

        // Issue the navigation after layout but before the delayed correction.
        // The label alone can be right even though the view has gone back.
        let beforeFind = reader.positionBeforeFind()
        let narrower = NSSize(width: 345, height: 815)
        window.setContentSize(narrower)
        view.frame = NSRect(origin: .zero, size: narrower)
        window.contentView?.layoutSubtreeIfNeeded()
        reader.go(to: 7)
        try await settled()
        try requirePage(7, in: reader, "A page chosen just after resizing")

        reader.go(to: 6)
        try await settled()
        window.setContentSize(upright)
        view.frame = NSRect(origin: .zero, size: upright)
        window.contentView?.layoutSubtreeIfNeeded()
        try require(beforeFind.restore(), "The position before Find could not be restored")
        try await settled()
        try requirePage(5, in: reader, "The page restored from Find while the view settled")

        // The last pages cannot reach the top of the view: a page asked for there stays the page.
        reader.go(to: 12)
        try await settled()
        try requirePage(12, in: reader, atTop: false, "Sent to the last page")
        reader.previous()
        try await settled()
        try requirePage(11, in: reader, atTop: false, "Previous page from the last page")
        reader.next()
        try await settled()
        try requirePage(12, in: reader, atTop: false, "Next page back to the last page")
        reader.next()
        try await settled()
        try requirePage(12, in: reader, atTop: false, "Next page on the last page")
        await closed(reader)
        print("PASS: in Continuous a page shorter than half the view stays the page read: 16:9 slides opened at page 4 in an upright view are on page 4 with that page at the top, and again when reopened twice at the page reported; Next page and Previous page move one page from there; a link inside the PDF and three resizes leave the reader on the page at the top; the last pages stay the page once asked for; letter pages in a narrow column open on page 4")
    }

    /// REL-3: a PDF that opened and then stops being readable (removed, renamed, or
    /// overwritten with something that is not a PDF while Sheaf stays in front) used to
    /// leave an empty page that still counted its pages, with no message and no Retry,
    /// when the reader left the contact sheet or reopened after a low-memory pause. It
    /// must say what a fresh open of the same file says, and Retry must open the PDF at
    /// the page being read once the file can be read again.
    ///
    /// The view remembers a page only while the reader has pages, and it has none while
    /// it says this. So the reader must report the page that was being read, for the view
    /// to keep: without it, Retry and the reopening when Sheaf comes back to the front
    /// went to the page the view had started at. The view's half is the interface test
    /// `SheafSmokeTests/testAPDFThatStopsBeingReadableComesBackAtThePageBeingRead`.
    private static func unreadableAfterOpening(root: URL, budget: BackgroundWorkBudget) async throws {
        let url = root.appendingPathComponent("UnreadableAfterOpening.pdf")
        let document = PDFDocument()
        for index in 0..<12 {
            let page = PDFPage()
            page.setBounds(CGRect(x: 0, y: 0, width: 300, height: 400), for: .mediaBox)
            document.insert(page, at: index)
        }
        try require(document.write(to: url), "Could not write a 12-page synthetic PDF")
        let pdf = try Data(contentsOf: url)
        let notPDF = Data("this is not a pdf".utf8)

        let reader = PDFReaderController(workBudget: budget)
        func state() -> String {
            "message: \(reader.errorMessage ?? "none"), \(reader.pageCount) pages, page \(reader.currentPage)"
        }
        func prepared(_ what: String) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while reader.preparingDocument {
                try require(ContinuousClock.now < deadline, "\(what): the reader never finished reading the file")
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        // Checked before `view` is asked for, which would read the file again on the main actor.
        func requireUnreadable(_ what: String) throws {
            try require(reader.errorMessage?.contains("your folder") == true && reader.pageCount == 0,
                        "\(what): the reader must say the PDF cannot be shown and count no pages (\(state()))")
            try require(reader.view.document == nil && !reader.hasNativeDocument,
                        "\(what): the reader kept a PDF view with a document")
        }
        // Nil at every time but while the reader says an open PDF can no longer be read.
        func requireReported(_ page: Int?, _ what: String) throws {
            try require(reader.pageWhenUnreadable == page,
                        "\(what): the reader must report \(page.map { "page \($0)" } ?? "no page") as the page " +
                        "that was being read, not \(reader.pageWhenUnreadable.map { "page \($0)" } ?? "none") (\(state()))")
        }
        func retry(page: Int, _ what: String) async throws {
            await reader.open(url, layout: .singlePage, separateCover: false)
            try require(reader.pageCount == 12 && reader.errorMessage == nil && reader.currentPage == page,
                        "\(what): Retry must open 12 pages at page \(page) with no message (\(state()))")
            try requireReported(nil, what)
            let view = reader.view
            let shown = view.currentPage.flatMap { view.document?.index(for: $0) }.map { $0 + 1 }
            try require(view.document?.pageCount == 12 && shown == page,
                        "\(what): Retry showed page \(shown.map(String.init) ?? "none") of " +
                        "\(view.document?.pageCount ?? 0) in the PDF view, not page \(page) of 12")
        }

        // Overwritten while the contact sheet is open, then a reading layout is chosen.
        await reader.open(url, layout: .contactSheet, separateCover: false)
        try require(reader.pageCount == 12 && reader.errorMessage == nil, "The 12-page synthetic PDF did not open")
        reader.go(to: 5)
        try requireReported(nil, "While the PDF can be read")
        try notPDF.write(to: url, options: .atomic)
        reader.setLayout(.singlePage, separateCover: false)
        try await prepared("Leaving the contact sheet for an overwritten PDF")
        try requireUnreadable("Leaving the contact sheet for an overwritten PDF")
        try requireReported(5, "Leaving the contact sheet for an overwritten PDF")
        try require(try Data(contentsOf: url) == notPDF, "The reader changed a file it could not read")
        // Retry while the file is still not a PDF keeps the message and the page being read.
        // The page is reported until that Retry only: the view has kept it by then.
        await reader.open(url, layout: .singlePage, separateCover: false)
        try requireUnreadable("Retry while the file is still not a PDF")
        try requireReported(nil, "Retry while the file is still not a PDF")
        try pdf.write(to: url, options: .atomic)
        try await retry(page: 5, "After the PDF is put back")

        // Overwritten while the reader is paused for low memory, then reopened.
        reader.pauseForMemoryPressure()
        try notPDF.write(to: url, options: .atomic)
        reader.resumeAfterMemoryPressure()
        try await prepared("Reopening an overwritten PDF after a low-memory pause")
        try requireUnreadable("Reopening an overwritten PDF after a low-memory pause")
        try requireReported(5, "Reopening an overwritten PDF after a low-memory pause")
        try pdf.write(to: url, options: .atomic)
        try await retry(page: 5, "After the PDF is put back following a low-memory pause")

        // Removed while the contact sheet is open, then a page is tapped there: the app
        // chooses the reading layout first and goes to the tapped page second.
        reader.setLayout(.contactSheet, separateCover: false)
        try FileManager.default.removeItem(at: url)
        reader.setLayout(.singlePage, separateCover: false)
        reader.go(to: 9)
        try await prepared("Tapping a page in the contact sheet of a removed PDF")
        try requireUnreadable("Tapping a page in the contact sheet of a removed PDF")
        try requireReported(9, "Tapping a page in the contact sheet of a removed PDF")
        try pdf.write(to: url, options: .atomic)
        try await retry(page: 9, "After the removed PDF is put back")

        // Closed while it says the PDF can no longer be read: a closed reader reports no page.
        reader.pauseForMemoryPressure()
        try FileManager.default.removeItem(at: url)
        reader.resumeAfterMemoryPressure()
        try await prepared("Reopening a removed PDF after a low-memory pause")
        try requireReported(9, "Reopening a removed PDF after a low-memory pause")
        await reader.close().value
        try requireReported(nil, "After the reader is closed")
        print("PASS: leaving the contact sheet for a PDF that can no longer be read says so, with no pages and no empty PDF view, and so does reopening after a low-memory pause (overwritten with text, or removed); Retry keeps the message while the file is unreadable and opens the PDF at the page being read, or the page tapped in the contact sheet, once it is back; while the reader says so it reports the page that was being read (5, then the tapped page 9) for the view to keep, and reports none while the PDF can be read, after the next Retry, and once it is closed")
    }

    /// FUNC-1: a PDF opened from a search result is sent to its page and to its match
    /// before the PDF view has a size. PDFKit cannot scroll then, and the first layout
    /// used to bring up the top of the page only. In Continuous a page is taller than a
    /// Mac window, so a match low on the page was out of sight. Showing the match must
    /// not turn the reader to the next page, which would then be saved as the page read.
    private static func searchResultMatchIsInView(root: URL, budget: BackgroundWorkBudget) async throws {
        let url = root.appendingPathComponent("MatchLowOnPage.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw Failure(message: "Could not create the match fixture")
        }
        func type(_ string: String, x: CGFloat = 72, y: CGFloat) {
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 18, nil)
            ])), context)
        }
        for number in 1...5 {
            context.beginPDFPage(nil)
            type("Synthetic page \(number)", y: 400)
            // Near the top, 40 points above the bottom, and on the last line of page 3. The
            // word at the right is low on the page once the page is turned on its side.
            if number == 3 {
                type("aubergine", y: 740); type("zucchini", y: 40); type("courgette", y: 8)
                type("marrow", x: 500, y: 250)
            }
            context.endPDFPage()
        }
        context.closePDF()
        guard let document = PDFDocument(url: url), document.pageCount == 5 else {
            throw Failure(message: "Could not read the match fixture")
        }
        // The same pages turned a quarter turn, as a scanner saves a sheet fed sideways.
        let turnedURL = root.appendingPathComponent("MatchLowOnTurnedPage.pdf")
        for index in 0..<document.pageCount { document.page(at: index)?.rotation = 90 }
        try require(document.write(to: turnedURL) && PDFDocument(url: turnedURL)?.page(at: 2)?.rotation == 90,
                    "Could not write the turned match fixture")
        func passage(_ word: String, in url: URL) throws -> PDFSearchPassage {
            guard let text = PDFDocument(url: url)?.page(at: 2)?.string else {
                throw Failure(message: "Could not read page 3 of \(url.lastPathComponent)")
            }
            let range = (text as NSString).range(of: word)
            try require(range.location != NSNotFound, "\(url.lastPathComponent) lost the word \(word)")
            return PDFSearchPassage(cursor: PassageCursor(page: 3, range: range),
                                    pageTextDigest: PDFPassageFinder.digest(text), pageUTF16Count: text.utf16.count,
                                    matchedText: word, excerpt: word)
        }
        func opened(_ url: URL) async throws -> PDFReaderController {
            let reader = PDFReaderController(workBudget: budget)
            await reader.open(url, layout: .continuous, separateCover: false)
            try require(reader.pageCount == 5 && reader.errorMessage == nil, "\(url.lastPathComponent) did not open")
            return reader
        }
        // Never shown. As in the app, the view exists first and is given its size afterwards.
        var windows: [NSWindow] = []
        func show(_ view: PDFView, size: NSSize) {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(view)
            view.frame = NSRect(origin: .zero, size: size)
            window.contentView?.layoutSubtreeIfNeeded()
            windows.append(window)
        }
        func requireMatchInView(_ reader: PDFReaderController, _ what: String) throws {
            let view = reader.view
            guard let selection = view.highlightedSelections?.first, let page = selection.pages.first else {
                throw Failure(message: "\(what): the match is not highlighted")
            }
            let match = view.convert(selection.bounds(for: page), from: page)
            let pdfKitPage = view.currentPage.flatMap { view.document?.index(for: $0) }.map { $0 + 1 }
            try require(view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(match) && reader.currentPage == 3 && pdfKitPage == 3,
                        "\(what): the match is at y=\(Int(match.minY))..\(Int(match.maxY)) in a view \(Int(view.bounds.height)) high, " +
                        "the reader is on page \(reader.currentPage) and PDFKit on page \(pdfKitPage.map(String.init) ?? "none"); " +
                        "the match must be in view on page 3")
        }

        // A search result: the page and the match are asked for before the view exists.
        // The upright view is the shape of an iPhone held upright, where the whole page fits.
        let wide = NSSize(width: 1000, height: 600), upright = NSSize(width: 400, height: 900)
        let openings: [(word: String, url: URL, size: NSSize, what: String)] = [
            ("zucchini", url, wide, "A match low on its page"),
            ("aubergine", url, wide, "A match near the top of its page"),
            ("courgette", url, wide, "A match on the last line of its page"),
            ("marrow", turnedURL, wide, "A match low on a page turned on its side"),
            ("zucchini", url, upright, "A match low on a page that fits the view"),
            ("courgette", url, upright, "A match on the last line of a page that fits the view")
        ]
        var readers: [PDFReaderController] = []
        for opening in openings {
            let reader = try await opened(opening.url)
            reader.go(to: 3)
            reader.setPassage(try passage(opening.word, in: opening.url), navigate: true)
            show(reader.view, size: opening.size)
            readers.append(reader)
        }
        // The same match found on a reader that is already on screen.
        let alreadyOpen = try await opened(url)
        show(alreadyOpen.view, size: wide)
        try await Task.sleep(for: .seconds(1))
        for (reader, opening) in zip(readers, openings) {
            try requireMatchInView(reader, opening.what + " (\(Int(opening.size.width)) x \(Int(opening.size.height)))")
        }
        try require(alreadyOpen.currentPage == 1,
                    "A reader opened without a page asked for is on page \(alreadyOpen.currentPage)")
        alreadyOpen.setPassage(try passage("zucchini", in: url), navigate: true)
        try await Task.sleep(for: .seconds(1))
        try requireMatchInView(alreadyOpen, "A match low on its page, found with the PDF already open")

        // A page number alone cannot bring the reader back to a zoomed passage.
        let view = alreadyOpen.view
        view.autoScales = false
        view.scaleFactor *= 1.4
        alreadyOpen.setPassage(try passage("zucchini", in: url), navigate: true)
        try await Task.sleep(for: .milliseconds(350))
        let origin = alreadyOpen.positionBeforeFind()
        guard let sourcePage = view.document?.page(at: 2) else { throw Failure(message: "Missing source page") }
        let point = view.convert(.zero as CGPoint, from: sourcePage)
        let scale = view.scaleFactor
        alreadyOpen.setPassage(try passage("aubergine", in: url), navigate: true)
        try await Task.sleep(for: .milliseconds(350))
        try require(abs(view.convert(.zero as CGPoint, from: sourcePage).y - point.y) > 30,
                    "The second match did not move the zoomed reader")
        try require(origin.restore(), "Find lost the same-page return position")
        try await Task.sleep(for: .milliseconds(350))
        let restored = view.convert(.zero as CGPoint, from: sourcePage)
        try require(abs(restored.x - point.x) < 2 && abs(restored.y - point.y) < 2 && view.scaleFactor == scale,
                    "Find restored \(restored) instead of \(point) at scale \(scale)")
        alreadyOpen.go(to: 1)
        try require(origin.restore() && alreadyOpen.currentPage == 3, "Return from another page lost the starting page")

        for reader in readers + [alreadyOpen] {
            reader.view.removeFromSuperview()
            await reader.close().value
        }
        try require(!origin.restore(), "Find tried to return to a closed reader")
        print("PASS: Return from Find restores the zoomed location even after a match on the same page")
        print("PASS: a search result's match is in view when its PDF opens in Continuous (low on its page, near the top, on the last line, on a page turned on its side, on a page that fits the view, and found with the PDF already open), and the reader stays on the match's page")
    }

    /// USE-5: the reader, Details and Settings show these sentences as they are, so
    /// they speak of the PDF, your folder, notes and search. A file that is not a
    /// PDF at all must not be blamed on one page, and Sheaf keeps no "original".
    private static func damagedPDFWording(root: URL, textless: URL, budget: BackgroundWorkBudget) async throws {
        let damaged = root.appendingPathComponent("Damaged.pdf")
        let bytes = Data("this is not a pdf".utf8)
        try bytes.write(to: damaged, options: .atomic)
        for layout in [PDFReadingLayout.singlePage, .contactSheet] {
            let reader = PDFReaderController(workBudget: budget)
            await reader.open(damaged, layout: layout, separateCover: false)
            guard let message = reader.errorMessage, reader.pageCount == 0, !reader.requiresPassword else {
                throw Failure(message: "A damaged PDF opened without a message (\(layout))")
            }
            try require(message.contains("PDF") && message.contains("your folder"),
                        "The reader did not say a damaged PDF is unchanged in your folder (\(layout)): \(message)")
            try require(!message.contains("page could not be rendered") && !message.contains("original"),
                        "The reader blamed one page or spoke of an original (\(layout)): \(message)")
            await reader.close().value
        }
        try require(try Data(contentsOf: damaged) == bytes, "Opening a damaged PDF changed the file")

        let noText = ExtractionResult.noReadableTextNotice
        try require(noText.contains("PDF") && noText.contains("notes") &&
                    !noText.contains("item") && !noText.contains("context"),
                    "The no-text notice does not use Sheaf's words: \(noText)")
        let cache = SearchIndexError.unavailable.localizedDescription
        try require(cache.contains("search cache") && cache.contains("PDFs") && cache.contains("notes") &&
                    !cache.contains("Originals") && !cache.contains("organization"),
                    "The search-cache message does not use Sheaf's words: \(cache)")

        // The fixture's pages hold a drawn square and no text, so each one goes to recognition.
        let limited = TextExtractor(maximumPDFTextBytes: 4, recognizeText: { _ in "synthetic words" })
        let cut = try await limited.extract(url: textless, kind: .pdf)
        let cutNotice = cut.notice ?? ""
        try require(cut.requiresReview && cut.nextPage == nil &&
                    cutNotice.contains("Sheaf stopped reading text on page 1 of 4") && cutNotice.contains("still opens") &&
                    !cutNotice.contains("indexing") && !cutNotice.contains("original"),
                    "The text-limit notice does not use Sheaf's words: \(cutNotice)")
        for (batch, pages) in [(1, "Page 1"), (2, "Pages 1, 2")] {
            let unrendered = TextExtractor(pdfBatchPageCount: batch, openOCRDocument: { _ in nil })
            let result = try await unrendered.extract(url: textless, kind: .pdf)
            let notice = result.notice ?? ""
            try require(result.requiresReview && notice.hasPrefix(pages + " could not be read for search.") &&
                        notice.contains("can be searched") && !notice.contains("OCR") && !notice.contains("indexed"),
                        "The unread-page notice does not use Sheaf's words: \(notice)")
        }
        print("PASS: the reader says a damaged PDF cannot be shown and is unchanged in your folder; the no-text, text-limit, unread-page and search-cache messages use Sheaf's words")
    }

    /// FUNC-5: the reading position is asked for while the password prompt is up.
    /// It must survive a wrong password and be shown once the PDF is unlocked,
    /// in a reading layout and in the contact sheet, and must not carry over to
    /// another PDF opened before unlocking.
    private static func protectedPageRequest(root: URL, budget: BackgroundWorkBudget) async throws {
        func writeTwelvePages(to url: URL, password: String?) throws {
            let document = PDFDocument()
            for index in 0..<12 {
                let page = PDFPage()
                page.setBounds(CGRect(x: 0, y: 0, width: 300, height: 400), for: .mediaBox)
                document.insert(page, at: index)
            }
            var options: [PDFDocumentWriteOption: Any] = [:]
            if let password { options = [.ownerPasswordOption: "synthetic-owner", .userPasswordOption: password] }
            try require(document.write(to: url, withOptions: options), "Could not write a 12-page synthetic PDF")
        }
        let protected = root.appendingPathComponent("ProtectedTwelvePages.pdf")
        let plain = root.appendingPathComponent("PlainTwelvePages.pdf")
        try writeTwelvePages(to: protected, password: "synthetic-reader")
        try writeTwelvePages(to: plain, password: nil)
        try require(PDFDocument(url: protected)?.isLocked == true, "Protected fixture was not encrypted")

        for layout in [PDFReadingLayout.singlePage, .contactSheet] {
            let reader = PDFReaderController(workBudget: budget)
            await reader.open(protected, layout: layout, separateCover: false)
            try require(reader.requiresPassword && reader.pageCount == 0, "Protected PDF did not ask for its password (\(layout))")
            reader.go(to: 5)
            await reader.unlock(password: "wrong")
            try require(reader.requiresPassword && reader.pageCount == 0, "Wrong password unlocked the PDF (\(layout))")
            await reader.unlock(password: "synthetic-reader")
            try require(!reader.requiresPassword && reader.pageCount == 12,
                        "Correct password did not unlock the PDF (\(layout))")
            try require(reader.currentPage == 5,
                        "Unlocked PDF showed page \(reader.currentPage), not the page asked for (\(layout))")
            if layout != .contactSheet, let document = reader.view.document, let page = reader.view.currentPage {
                try require(document.index(for: page) == 4, "Native reader did not start at the page asked for")
            }
            await reader.close().value

            await reader.open(protected, layout: layout, separateCover: false)
            try require(reader.requiresPassword, "Reopening reused a discarded password (\(layout))")
            reader.go(to: 7)
            await reader.open(plain, layout: layout, separateCover: false)
            try require(!reader.requiresPassword && reader.pageCount == 12,
                        "Unprotected PDF did not open after a protected one (\(layout))")
            try require(reader.currentPage == 1,
                        "A page asked for in a locked PDF carried over to another PDF (\(layout))")
            await reader.close().value
        }
        print("PASS: a protected PDF opens at the page asked for once it is unlocked (a wrong password keeps the request, 1-up and contact sheet, never carried to another PDF)")
    }
}
