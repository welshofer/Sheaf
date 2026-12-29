#if os(macOS)
import SwiftUI
import AppKit
import SheafCore

/// Native reusable cells avoid SwiftUI lazy-grid accessibility enumeration during
/// adaptive-column changes. Decoding still uses the serial, bounded renderer.
struct PDFContactSheetCollection: NSViewRepresentable {
    let url: URL
    let pageCount: Int
    let selectedPage: Int
    let thumbnailWidth: Double
    let pixelDimension: Int
    let renderer: PDFThumbnailRenderer
    let workBudget: BackgroundWorkBudget?
    var scrollRequestID: UUID? = nil
    /// Width ÷ height per page, in page order. Empty until the renderer reports
    /// them; tiles then fall back to the portrait `pageAspect`.
    var pageAspectRatios: [Double] = []
    let select: (Int) -> Void

    static let pageAspect = CGFloat(PDFThumbnailRenderer.fallbackPageAspect)
    static let minimumPageAspect: CGFloat = 0.5, maximumPageAspect: CGFloat = 2.0
    static let footerHeight: CGFloat = 30

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = context.coordinator.makeView()
        context.coordinator.update(self)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(self) }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) { coordinator.stop() }

    @MainActor final class LayoutScrollView: NSScrollView {
        var didLayout: (() -> Void)?
        override func layout() {
            super.layout()
            didLayout?()
        }
    }

    @MainActor final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
        static let itemID = NSUserInterfaceItemIdentifier("Gather.PDFPage")
        func makeView() -> NSScrollView {
            let scroll = LayoutScrollView()
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            let collection = NSCollectionView()
            collection.backgroundColors = [.clear]
            collection.isSelectable = false
            let layout = NSCollectionViewFlowLayout()
            layout.minimumInteritemSpacing = 24
            layout.minimumLineSpacing = 24
            layout.sectionInset = NSEdgeInsets(top: 24, left: 24, bottom: 84, right: 24)
            collection.collectionViewLayout = layout
            collection.register(PageItem.self, forItemWithIdentifier: Coordinator.itemID)
            collection.frame = scroll.contentView.bounds
            collection.autoresizingMask = [.width]
            scroll.documentView = collection
            attach(scroll: scroll, collection: collection)
            scroll.didLayout = { [weak self] in
                self?.resize()
                self?.scheduleJumpIfReady()
            }
            return scroll
        }

        private weak var scroll: NSScrollView?
        private weak var collection: NSCollectionView?
        private var parent: PDFContactSheetCollection?
        private var boundsObserver: NSObjectProtocol?
        private var jumpTask: Task<Void, Never>?
        private var pendingPage: Int?
        /// The first page in view once the layout has settled. A new width reflows the
        /// tiles under the old offset, so `resize` scrolls back to this page.
        private var anchorPage: Int?
        private var lastWidth: CGFloat = 0
        private var tileWidth: CGFloat = 0
        private let items = NSHashTable<PageItem>.weakObjects()

        func attach(scroll: NSScrollView, collection: NSCollectionView) {
            self.scroll = scroll; self.collection = collection
            collection.dataSource = self; collection.delegate = self
            scroll.contentView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                object: scroll.contentView, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.noteAnchor()
                    self?.resize()
                    self?.scheduleJumpIfReady()
                    self?.parent?.workBudget?.pulsePDFInteraction()
                }
            }
        }

        func update(_ value: PDFContactSheetCollection) {
            let old = parent
            parent = value
            let changedDocument = old?.url != value.url || old?.pageCount != value.pageCount || old?.renderer !== value.renderer
            if changedDocument { collection?.reloadData() }
            resize(force: old?.thumbnailWidth != value.thumbnailWidth)
            // Ratios arrive once per document, after the first layout at the fallback shape.
            if !changedDocument, old?.pageAspectRatios.count != value.pageAspectRatios.count {
                collection?.collectionViewLayout?.invalidateLayout()
            }
            for case let item as PageItem in collection?.visibleItems() ?? [] { configure(item) }
            if changedDocument || old?.selectedPage != value.selectedPage || old?.scrollRequestID != value.scrollRequestID {
                jumpTask?.cancel()
                pendingPage = value.selectedPage
                anchorPage = nil
            }
            // Like a page that is asked for, another tile size or new page shapes put other
            // pages in view at the same width. `scheduleJumpIfReady` notes which page leads then.
            if old?.thumbnailWidth != value.thumbnailWidth || old?.pageAspectRatios.count != value.pageAspectRatios.count {
                anchorPage = nil
            }
            scroll?.needsLayout = true
            scheduleJumpIfReady()
        }

        /// Scrolls to the waiting page, if any, and notes the anchor when it is not known.
        private func scheduleJumpIfReady() {
            guard pendingPage != nil || anchorPage == nil, let scroll, scroll.contentSize.width > 0,
                  scroll.contentSize.height > 0 else { return }
            jumpTask?.cancel()
            jumpTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, let current = self.parent, current.pageCount > 0 else { return }
                self.resize()
                let requested = self.pendingPage
                self.pendingPage = nil
                self.collection?.layoutSubtreeIfNeeded()
                if let requested {
                    let page = min(max(requested, 1), current.pageCount)
                    self.collection?.scrollToItems(at: [IndexPath(item: page - 1, section: 0)], scrollPosition: .top)
                }
                self.noteAnchor()
            }
        }

        /// Notes the first page in view, but only at the laid-out width and with no
        /// jump waiting: until then the old offset lies over other pages.
        private func noteAnchor() {
            guard pendingPage == nil, lastWidth > 0, let scroll, scroll.contentSize.width == lastWidth,
                  let layout = collection?.collectionViewLayout else { return }
            // Without the part under a bar: `scrollToItems` puts a page below it, and a row
            // hidden there would become the anchor and move the sheet back at every change.
            var showing = scroll.documentVisibleRect
            showing.origin.y += scroll.contentInsets.top
            showing.size.height -= scroll.contentInsets.top + scroll.contentInsets.bottom
            guard showing.size.height > 0 else { return }
            let tiles = layout.layoutAttributesForElements(in: showing).compactMap { tile -> (page: Int, frame: NSRect)? in
                guard tile.representedElementCategory == .item, tile.frame.intersects(showing),
                      let item = tile.indexPath?.item else { return nil }
                return (item + 1, tile.frame)
            }
            guard let first = tiles.min(by: { $0.page < $1.page }) else { return }
            // Scrolling back to the anchor brings its whole row into view. Keep it while it
            // is in the first row, or every change of width would move it to a row's start.
            if let anchorPage, tiles.contains(where: { $0.page == anchorPage && $0.frame.minY < first.frame.maxY }) { return }
            anchorPage = first.page
        }

        private func resize(force: Bool = false) {
            guard let parent, let scroll, let layout = collection?.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
            let width = scroll.contentSize.width
            guard width.isFinite, width > 0, force || width != lastWidth else { return }
            // A window resize, or the sidebar showing: scroll back to the page that led the
            // view. There is none before the first layout, and a page still waiting comes first.
            if width != lastWidth, pendingPage == nil { pendingPage = anchorPage }
            lastWidth = width
            // A row's tiles fill it, so the blank space is the same at the sides and between.
            let tile = CGFloat(PDFContactSheetFit(width: Double(width), wanted: parent.thumbnailWidth).thumbnailWidth)
            tileWidth = tile
            // The fallback size; `sizeForItemAt` shapes each page once ratios are known.
            layout.itemSize = CGSize(width: tile, height: tile / PDFContactSheetCollection.pageAspect + PDFContactSheetCollection.footerHeight)
            layout.invalidateLayout()
        }

        private func aspect(forItem item: Int) -> CGFloat {
            guard let ratios = parent?.pageAspectRatios, ratios.indices.contains(item) else { return PDFContactSheetCollection.pageAspect }
            return min(PDFContactSheetCollection.maximumPageAspect, max(PDFContactSheetCollection.minimumPageAspect, CGFloat(ratios[item])))
        }

        /// Fixed tile width per column; height follows the page's own shape.
        func collectionView(_ collectionView: NSCollectionView, layout collectionViewLayout: NSCollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> NSSize {
            let width = tileWidth > 0 ? tileWidth : ((collectionViewLayout as? NSCollectionViewFlowLayout)?.itemSize.width ?? 144)
            return NSSize(width: width, height: width / aspect(forItem: indexPath.item) + PDFContactSheetCollection.footerHeight)
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { parent?.pageCount ?? 0 }
        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: Self.itemID, for: indexPath) as! PageItem
            items.add(item)
            item.page = indexPath.item + 1
            configure(item)
            return item
        }
        func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            guard let item = item as? PageItem else { return }
            item.page = indexPath.item + 1
            configure(item)
        }
        func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            (item as? PageItem)?.stop()
        }
        private func configure(_ item: PageItem) {
            guard let parent else { return }
            item.configure(url: parent.url, dimension: parent.pixelDimension, renderer: parent.renderer,
                           selected: item.page == parent.selectedPage) { [weak self] page in
                self?.parent?.select(page)
            }
        }
        func stop() {
            jumpTask?.cancel(); jumpTask = nil
            pendingPage = nil; anchorPage = nil
            (scroll as? LayoutScrollView)?.didLayout = nil
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            boundsObserver = nil
            for item in items.allObjects { item.stop() }
            items.removeAllObjects()
            collection?.delegate = nil; collection?.dataSource = nil
            parent = nil; collection = nil; scroll = nil
        }
    }

    @MainActor final class PageItem: NSCollectionViewItem {
        var page = 1
        private var task: Task<Void, Never>?
        private var request: Request?
        private struct Request: Equatable { let url: URL; let page: Int; let dimension: Int; let renderer: ObjectIdentifier }
        private var card: PageButton { view as! PageButton }
        override func loadView() {
            let button = PageButton(frame: .zero)
            view = button; imageView = button.preview; textField = button.number
        }
        override func prepareForReuse() { super.prepareForReuse(); stop() }
        func configure(url: URL, dimension: Int, renderer: PDFThumbnailRenderer, selected: Bool, select: @escaping (Int) -> Void) {
            card.number.stringValue = String(page)
            card.setAccessibilityLabel("Page \(page)")
            card.setAccessibilityValue(selected ? "Selected" : nil)
            card.setAccessibilityHelp("Open this page in the reader")
            card.layer?.borderWidth = selected ? 3 : 1
            card.layer?.borderColor = (selected ? NSColor.systemTeal : NSColor.separatorColor).cgColor
            card.activate = { [page] in select(page) }
            let next = Request(url: url, page: page, dimension: dimension, renderer: ObjectIdentifier(renderer))
            guard request != next else { return }
            task?.cancel(); request = next; card.preview.image = nil
            card.placeholder.isHidden = false; card.placeholder.stringValue = "…"
            task = Task { @MainActor [weak self] in
                do {
                    // A page already drawn at this size is shown at once.
                    if let cached = await renderer.cachedImage(url: url, page: next.page, maximumPixelDimension: dimension) {
                        guard let self, self.request == next else { return }
                        self.card.preview.image = NSImage(cgImage: cached, size: NSSize(width: cached.width, height: cached.height))
                        self.card.placeholder.isHidden = true
                        return
                    }
                    try await Task.sleep(for: .milliseconds(120))
                    let image = try await renderer.backgroundImage(url: url, page: next.page, maximumPixelDimension: dimension)
                    try Task.checkCancellation()
                    guard let self, self.request == next else { return }
                    self.card.preview.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                    self.card.placeholder.isHidden = true
                } catch is CancellationError { }
                catch {
                    guard !Task.isCancelled, let self, self.request == next else { return }
                    self.card.placeholder.stringValue = "Page unavailable"
                }
            }
        }
        func stop() {
            task?.cancel(); task = nil; request = nil
            card.preview.image = nil; card.activate = nil
        }
        deinit { task?.cancel() }
    }

    @MainActor final class PageButton: NSButton {
        let preview = NSImageView()
        let number = NSTextField(labelWithString: "")
        let placeholder = NSTextField(labelWithString: "…")
        var activate: (() -> Void)?
        override init(frame: NSRect) {
            super.init(frame: frame)
            title = ""; isBordered = false; setButtonType(.momentaryChange)
            target = self; action = #selector(openPage)
            wantsLayer = true
            layer?.backgroundColor = NSColor.white.cgColor
            layer?.cornerRadius = 6
            preview.imageScaling = .scaleProportionallyUpOrDown
            preview.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            preview.setContentHuggingPriority(.defaultLow, for: .vertical)
            // The picture is as large as its tile, never the tile as large as its picture.
            preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            preview.setContentHuggingPriority(.defaultLow, for: .horizontal)
            number.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            number.textColor = .darkGray
            number.setContentCompressionResistancePriority(.required, for: .vertical)
            placeholder.textColor = .gray
            for child in [preview, number, placeholder] {
                child.translatesAutoresizingMaskIntoConstraints = false
                child.setAccessibilityElement(false)
                addSubview(child)
            }
            NSLayoutConstraint.activate([
                preview.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                preview.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                preview.topAnchor.constraint(equalTo: topAnchor, constant: 4),
                preview.bottomAnchor.constraint(equalTo: number.topAnchor, constant: -8),
                number.centerXAnchor.constraint(equalTo: centerXAnchor),
                number.heightAnchor.constraint(equalToConstant: 18),
                number.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
                placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
                placeholder.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        @objc private func openPage() { activate?() }
    }
}
#endif
