import SheafCore
import AppKit
import CoreGraphics

@MainActor enum ContactSheetCollectionChecks {
    private struct Failure: Error { let message: String }
    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(message: message) }
    }
    private static func waitForImage(_ item: PDFContactSheetCollection.PageItem) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while item.imageView?.image == nil {
            try require(ContinuousClock.now < deadline, "Native contact-sheet image did not arrive")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func run(root: URL) async throws {
        _ = NSApplication.shared
        let url = root.appendingPathComponent("NativeContactSheet.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { throw Failure(message: "Could not create contact-sheet fixture") }
        for page in 1...300 {
            pdf.beginPDFPage(nil)
            pdf.setFillColor(CGColor(red: page.isMultiple(of: 2) ? 0 : 1, green: page.isMultiple(of: 2) ? 1 : 0, blue: 0, alpha: 1))
            pdf.fill(CGRect(x: 10, y: 10, width: 100, height: 180))
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let renderer = PDFThumbnailRenderer()
        var activated: [Int] = []
        func configuration(width: Double = 144, page: Int = 1, dimension: Int = 360) -> PDFContactSheetCollection {
            PDFContactSheetCollection(url: url, pageCount: 300, selectedPage: page,
                thumbnailWidth: width, pixelDimension: dimension, renderer: renderer, workBudget: nil) { activated.append($0) }
        }
        // SwiftUI configures a representable before assigning its final size.
        // Reopening must honor the saved width without another slider edit.
        let reopened = PDFContactSheetCollection.Coordinator()
        let reopenedScroll = reopened.makeView()
        reopened.update(configuration(width: 288, page: 150, dimension: 720))
        reopenedScroll.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        reopenedScroll.tile()
        reopenedScroll.layoutSubtreeIfNeeded()
        let reopenedCollection = reopenedScroll.documentView as! NSCollectionView
        let reopenedLayout = reopenedCollection.collectionViewLayout as! NSCollectionViewFlowLayout
        // 288 asks for two across; a view this wide shows no fewer than three, filling the row.
        let wantedColumns = { (width: Double) in Int((reopenedScroll.contentSize.width - 48 + 24) / (width + 24)) }
        try require(reopenedLayout.itemSize.width == CGFloat(PDFContactSheetFit(width: Double(reopenedScroll.contentSize.width), columns: 3).thumbnailWidth) &&
                    reopenedLayout.itemSize.width > 250 && wantedColumns(288) == 2 && wantedColumns(144) > 3,
                    "First layout ignored the saved thumbnail size, or did not fill the row three across (tile \(reopenedLayout.itemSize.width))")
        reopened.stop()
        let coordinator = PDFContactSheetCollection.Coordinator()
        let scroll = coordinator.makeView()
        defer { coordinator.stop() }
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        scroll.tile()
        coordinator.update(configuration())
        let collection = scroll.documentView as! NSCollectionView
        let layout = collection.collectionViewLayout as! NSCollectionViewFlowLayout
        try require(collection.numberOfItems(inSection: 0) == 300, "Native collection omitted pages")
        let small = layout.itemSize
        coordinator.update(configuration(width: 288, dimension: 720))
        try require(layout.itemSize.width > small.width && layout.itemSize.height.isFinite && layout.itemSize.width <= 360,
                    "Thumbnail resizing produced invalid native cell geometry")

        let item = coordinator.collectionView(collection, itemForRepresentedObjectAt: IndexPath(item: 0, section: 0)) as! PDFContactSheetCollection.PageItem
        try await waitForImage(item)
        item.view.frame = NSRect(origin: .zero, size: layout.itemSize)
        item.view.layoutSubtreeIfNeeded()
        let caption = item.textField!
        // A tile that fills its row is rarely a whole number of points tall, and AppKit
        // puts the caption on whole points: allow it that fraction.
        try require(caption.stringValue == "1" && !caption.isHidden && caption.frame.height >= 16 &&
                    caption.frame.width > 0 && item.view.bounds.insetBy(dx: -1, dy: -1).contains(caption.frame),
                    "Rendered thumbnail compressed or hid its page caption (caption \(caption.frame) in \(item.view.bounds))")
        try require(item.view.accessibilityLabel() == "Page 1", "Page activation lost its accessible label")
        (item.view as! NSButton).performClick(nil)
        try require(activated == [1], "Thumbnail activation selected the wrong page")

        // Reconfigure a cell before its delayed render runs: the old result and
        // activation closure must never replace the reused page.
        item.page = 1
        item.configure(url: url, dimension: 360, renderer: renderer, selected: false) { activated.append($0) }
        item.page = 2
        item.configure(url: url, dimension: 540, renderer: renderer, selected: true) { activated.append($0) }
        try await waitForImage(item)
        let expected = try await renderer.image(url: url, page: 2, maximumPixelDimension: 540)
        let actual = item.imageView!.image!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        try require(actual.width == expected.width && actual.height == expected.height &&
                    (actual.dataProvider!.data! as Data) == (expected.dataProvider!.data! as Data),
                    "Reused cell displayed stale page pixels or resolution")
        try require(item.view.accessibilityLabel() == "Page 2" && item.view.accessibilityValue() as? String == "Selected",
                    "Reused cell retained stale accessibility state")
        (item.view as! NSButton).performClick(nil)
        try require(activated == [1, 2], "Reused cell retained stale page activation")
        coordinator.collectionView(collection, didEndDisplaying: item, forRepresentedObjectAt: IndexPath(item: 1, section: 0))
        try require(item.imageView?.image == nil, "Offscreen cell retained pixels")
        coordinator.collectionView(collection, willDisplay: item, forRepresentedObjectAt: IndexPath(item: 1, section: 0))
        try await waitForImage(item)
        item.prepareForReuse()
        try require(item.imageView?.image == nil, "Recycling retained thumbnail pixels")

        for page in [1, 150, 300] {
            coordinator.update(configuration(width: 96, page: page))
            await Task.yield()
            coordinator.update(configuration(width: 288, page: page, dimension: 720))
            await Task.yield()
        }
        item.page = 3
        item.configure(url: url, dimension: 360, renderer: renderer, selected: false) { activated.append($0) }
        coordinator.stop()
        try await Task.sleep(for: .milliseconds(250))
        try require(item.imageView?.image == nil && collection.dataSource == nil && collection.delegate == nil,
                    "Dismantling retained a cell render or collection callbacks")
        (item.view as! NSButton).performClick(nil)
        try require(activated == [1, 2], "Dismantled cell still activated a page")
        try require(await renderer.cachedBytes <= PDFThumbnailRenderer.byteLimit, "Native collection exceeded the renderer cache budget")
        await renderer.clear()
        print("PASS: native contact-sheet geometry, accessible page activation, stale-render fencing, recycled/offscreen pixels and teardown cancellation; live scrolling remains a separate UI gate")
        try await keepsItsPlaceWhenItsWidthChanges(url: url, renderer: renderer)
        try await fillsAThumbnailLargerThanThePage(url: url, renderer: renderer)
    }

    /// A thumbnail asked for at more pixels than the page has points is the page enlarged
    /// to fill it. It was once the page at its own size in the middle of a white bitmap,
    /// which showed as a small page with very wide margins.
    private static func fillsAThumbnailLargerThanThePage(url: URL, renderer: PDFThumbnailRenderer) async throws {
        // The fixture's pages are 300 by 400 points with a coloured block from (10, 10) to (110, 190).
        for dimension in [360, 1440] {
            let image = try await renderer.image(url: url, page: 1, maximumPixelDimension: dimension)
            try require(image.height == dimension && image.width == dimension * 3 / 4,
                        "A \(dimension)-pixel thumbnail of a 3:4 page is \(image.width) by \(image.height)")
            guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
                throw Failure(message: "The thumbnail's pixels could not be read")
            }
            let scale = Double(dimension) / 400
            /// True where the page is coloured, at a point of the page measured from its bottom left.
            func isColoured(_ x: Double, _ y: Double) -> Bool {
                let column = Int(x * scale), row = image.height - 1 - Int(y * scale)
                let pixel = bytes + row * image.bytesPerRow + column * 4
                return !(pixel[0] > 240 && pixel[1] > 240 && pixel[2] > 240)
            }
            try require(isColoured(15, 15) && isColoured(105, 185) && isColoured(60, 100),
                        "At \(dimension) pixels the page's block is not where the enlarged page puts it")
            try require(!isColoured(5, 5) && !isColoured(120, 100) && !isColoured(60, 200) && !isColoured(290, 390),
                        "At \(dimension) pixels the page is not drawn at the thumbnail's own scale")
        }
        await renderer.clear()
        print("PASS: a thumbnail larger than its page is the page enlarged to fill it")
    }

    /// The pages whose tiles are showing, in page order. What a bar covers is not showing.
    private static func pagesInView(_ scroll: NSScrollView) -> [Int] {
        guard let collection = scroll.documentView as? NSCollectionView else { return [] }
        var showing = scroll.documentVisibleRect
        showing.origin.y += scroll.contentInsets.top
        showing.size.height -= scroll.contentInsets.top + scroll.contentInsets.bottom
        return collection.indexPathsForVisibleItems()
            .filter { collection.layoutAttributesForItem(at: $0)?.frame.intersects(showing) == true }
            .map { $0.item + 1 }.sorted()
    }

    private static func describe(_ pages: [Int]) -> String {
        guard let first = pages.first, let last = pages.last else { return "no pages" }
        return "pages \(first) to \(last)"
    }

    /// Gives the bounds notification, the layout pass and the deferred scroll their turns.
    private static func settle(_ scroll: NSScrollView) async throws {
        for _ in 0..<20 {
            scroll.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Resizing the window or showing the sidebar changes the contact sheet's width
    /// with no SwiftUI update. The tiles reflow, and the old offset then lies over
    /// other pages, so the sheet has to scroll back to the page that led the view.
    private static func keepsItsPlaceWhenItsWidthChanges(url: URL, renderer: PDFThumbnailRenderer) async throws {
        func sheet(tile: Double = 144, shapes: [Double] = []) -> PDFContactSheetCollection {
            PDFContactSheetCollection(url: url, pageCount: 300, selectedPage: 150, thumbnailWidth: tile,
                pixelDimension: 360, renderer: renderer, workBudget: nil, pageAspectRatios: shapes) { _ in }
        }
        // The second pass has the top of the sheet under a bar, as a toolbar would cover it.
        for barHeight in [0, 52] as [CGFloat] {
            let coordinator = PDFContactSheetCollection.Coordinator()
            let scroll = coordinator.makeView()
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: barHeight, left: 0, bottom: 0, right: 0)
            // Never shown. Without a window `scrollToItems` does not move, and nothing would be tested.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: .borderless,
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(scroll)
            defer {
                coordinator.stop()
                scroll.removeFromSuperview()
            }
            func show(width: CGFloat) async throws {
                window.setContentSize(NSSize(width: width, height: 700))
                scroll.frame = NSRect(x: 0, y: 0, width: width, height: 700)
                try await settle(scroll)
            }
            let under = barHeight > 0 ? " under a bar" : ""
            try await show(width: 900)
            coordinator.update(sheet())
            try await settle(scroll)
            let wide = pagesInView(scroll)
            guard let leading = wide.first, leading > 1, wide.contains(150) else {
                throw Failure(message: "The contact sheet\(under) did not scroll to page 150: \(describe(wide)) are showing")
            }

            try await show(width: 480)
            let narrow = pagesInView(scroll)
            try require(narrow.contains(leading),
                        "Narrowing the contact sheet\(under) lost its place: page \(leading) led the view, and now \(describe(narrow)) are showing")
            try await show(width: 1400)
            let wider = pagesInView(scroll)
            try require(wider.contains(leading),
                        "Widening the contact sheet\(under) lost its place: page \(leading) led the view, and now \(describe(wider)) are showing")
            // There and back, twice: the sheet must not creep towards the start a row at a time.
            for width in [900, 480, 900] as [CGFloat] { try await show(width: width) }
            let back = pagesInView(scroll)
            try require(back.first == leading,
                        "Returning the contact sheet\(under) to its first width did not return to page \(leading): \(describe(back)) are showing")

            // Page shapes that arrive late, and another tile size, reflow at the same width and
            // can leave other pages in view. The next width has to keep the pages showing by
            // then, not go back to the page that led before.
            let letter = Array(repeating: 8.5 / 11, count: 300)
            coordinator.update(sheet(shapes: letter))
            try await settle(scroll)
            guard let reshaped = pagesInView(scroll).first else { throw Failure(message: "No page is showing\(under) after the page shapes arrived") }
            try await show(width: 480)
            let afterShapes = pagesInView(scroll)
            try require(afterShapes.contains(reshaped),
                        "Narrowing the contact sheet\(under) after its page shapes arrived lost its place: page \(reshaped) led the view, and now \(describe(afterShapes)) are showing")
            coordinator.update(sheet(tile: 240, shapes: letter))
            try await settle(scroll)
            guard let enlarged = pagesInView(scroll).first else { throw Failure(message: "No page is showing\(under) after the tiles were enlarged") }
            try await show(width: 900)
            let afterTiles = pagesInView(scroll)
            try require(afterTiles.contains(enlarged),
                        "Widening the contact sheet\(under) after its tiles were enlarged lost its place: page \(enlarged) led the view, and now \(describe(afterTiles)) are showing")
        }
        await renderer.clear()
        print("PASS: the contact sheet keeps its place when its width changes")
    }
}
