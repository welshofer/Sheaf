#if os(iOS)
import SwiftUI
import UIKit
import SheafCore

/// Native reusable cells, matching the Mac `PDFContactSheetCollection`. SwiftUI's
/// lazy grid rebuilt tile views and accessibility elements while scrolling long
/// documents; UICollectionView reuses a screenful of cells. Decoding still uses
/// the serial, bounded renderer, and only visible cells request work.
struct PDFContactSheetGrid: UIViewRepresentable {
    let url: URL
    let pageCount: Int
    let selectedPage: Int
    let thumbnailWidth: Double
    let pixelDimension: Int
    let renderer: PDFThumbnailRenderer
    let workBudget: BackgroundWorkBudget?
    /// Width ÷ height per page, in page order. Empty until the renderer reports
    /// them; tiles then fall back to `pageAspect`.
    var pageAspectRatios: [Double] = []
    @Binding var scrollPage: Int?
    let scrollRequestID: UUID?
    let resize: (Double) -> Void
    let select: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UICollectionView {
        let view = context.coordinator.makeView()
        context.coordinator.update(self)
        return view
    }

    func updateUIView(_ view: UICollectionView, context: Context) { context.coordinator.update(self) }
    static func dismantleUIView(_ view: UICollectionView, coordinator: Coordinator) { coordinator.stop() }

    static let spacing: CGFloat = 24
    static let pageAspect = CGFloat(PDFThumbnailRenderer.fallbackPageAspect)
    static let minimumPageAspect: CGFloat = 0.5, maximumPageAspect: CGFloat = 2.0

    @MainActor final class LayoutCollectionView: UICollectionView {
        var didLayout: (() -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            didLayout?()
        }
    }

    @MainActor final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
                                         UICollectionViewDataSourcePrefetching {
        private weak var collection: LayoutCollectionView?
        private var parent: PDFContactSheetGrid?
        private var pendingPage: Int?
        private var reportedPage: Int?
        private var lastInputPage: Int?
        private var pendingReport: Int?
        private var reportTask: Task<Void, Never>?
        private var isAdjustingScroll = false
        private var lastWidth: CGFloat = 0
        private var layoutFit: PDFContactSheetFit?
        private var pinchController: SheafGridPinch?
        /// The width a pinch just chose, until the view is given it as its own.
        private var chosenWidth: Double?
        /// The picture last shown for each page, whatever its size, so a tile that comes back
        /// into view shows it in the same frame instead of waiting on the renderer.
        private var recent: [Int: UIImage] = [:]
        private var recentOrder: [Int] = []
        private var recentBytes = 0
        private var memoryObserver: NSObjectProtocol?
        private var prefetches: [Int: (id: UUID, task: Task<Void, Never>)] = [:]
        private let scrollInteraction = UUID(), pinchInteraction = UUID()

        func makeView(pinch: UIPinchGestureRecognizer = UIPinchGestureRecognizer()) -> UICollectionView {
            let layout = UICollectionViewFlowLayout()
            layout.minimumInteritemSpacing = PDFContactSheetGrid.spacing
            layout.minimumLineSpacing = PDFContactSheetGrid.spacing
            layout.sectionInset = UIEdgeInsets(top: 24, left: 24, bottom: 84, right: 24)
            let collection = LayoutCollectionView(frame: .zero, collectionViewLayout: layout)
            collection.backgroundColor = .clear
            collection.alwaysBounceVertical = true
            collection.accessibilityIdentifier = "reader.contact.grid"
            collection.register(PageCell.self, forCellWithReuseIdentifier: PageCell.reuseID)
            collection.dataSource = self
            collection.delegate = self
            collection.prefetchDataSource = self
            collection.didLayout = { [weak self] in
                self?.resize()
                self?.jumpIfReady()
            }
            self.collection = collection
            pinchController = SheafGridPinch(
                collection: collection, recognizer: pinch,
                currentFit: { [weak self] in self?.layoutFit },
                wantedWidth: { [weak self] in self?.chosenWidth ?? self?.parent?.thumbnailWidth },
                reflow: { [weak self] in self?.resize() },
                commitWidth: { [weak self] width in
                    self?.chosenWidth = width
                    self?.parent?.resize(width)
                },
                interactionChanged: { [weak self] active in
                    guard let self else { return }
                    if active { cancelReport() }
                    parent?.workBudget?.setPDFInteraction(pinchInteraction, active: active)
                },
                didFinish: { [weak self, weak collection] in
                    guard let self, let collection, let page = leadingPage(in: collection) else { return }
                    scheduleReport(page)
                }
            )
            memoryObserver = NotificationCenter.default.addObserver(forName: .gatherMemoryPressure, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.forgetRecent() }
            }
            return collection
        }

        func update(_ value: PDFContactSheetGrid) {
            let old = parent
            let inputPage = value.scrollPage
            let changedDocument = old?.url != value.url || old?.pageCount != value.pageCount || old?.renderer !== value.renderer
            // Remember the input value, not the old Binding (which reads live state).
            // A native scroll report waiting to publish is not an external jump.
            let changedAnchor = inputPage != lastInputPage && inputPage != reportedPage && pinchController?.columns == nil
            lastInputPage = inputPage
            if changedDocument || old?.scrollRequestID != value.scrollRequestID || changedAnchor {
                pinchController?.reset()
                cancelReport()
                pendingPage = inputPage ?? value.selectedPage
            }
            parent = value
            if changedDocument { cancelPrefetches(); forgetRecent(); collection?.reloadData() }
            if old?.thumbnailWidth != value.thumbnailWidth { chosenWidth = nil }
            resize()
            // Ratios arrive once per document, after the first layout at the fallback shape.
            if !changedDocument, old?.pageAspectRatios.count != value.pageAspectRatios.count {
                collection?.collectionViewLayout.invalidateLayout()
            }
            for cell in collection?.visibleCells ?? [] {
                if let cell = cell as? PageCell { configure(cell) }
            }
            collection?.setNeedsLayout()
            jumpIfReady()
        }

        private func jumpIfReady() {
            guard let requested = pendingPage, let collection, let parent, parent.pageCount > 0,
                  collection.bounds.width > 0, collection.bounds.height > 0 else { return }
            pendingPage = nil
            let page = min(max(requested, 1), parent.pageCount)
            // Layout and scrollToItem can synchronously call scrollViewDidScroll.
            // Intermediate offsets must not replace the requested anchor.
            isAdjustingScroll = true
            defer { isAdjustingScroll = false }
            collection.layoutIfNeeded()
            collection.scrollToItem(at: IndexPath(item: page - 1, section: 0), at: .top, animated: false)
            scheduleReport(page)
        }

        /// The first page in view below the bar.
        private func leadingPage(in collection: UICollectionView) -> Int? {
            let top = collection.contentOffset.y + collection.adjustedContentInset.top
            return collection.indexPathsForVisibleItems
                .compactMap { path in collection.layoutAttributesForItem(at: path).map { (path, $0.frame) } }
                .filter { $0.1.maxY > top }
                .min { ($0.1.minY, $0.1.minX) < ($1.1.minY, $1.1.minX) }
                .map { $0.0.item + 1 }
        }

        // MARK: Pictures already shown

        private func remember(_ image: UIImage, page: Int) {
            func bytes(_ image: UIImage) -> Int { image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0 }
            if let old = recent[page] { recentBytes -= bytes(old); recentOrder.removeAll { $0 == page } }
            recent[page] = image; recentOrder.append(page); recentBytes += bytes(image)
            // These are mostly the renderer's own pictures, so they cost little more. Half
            // its limit bounds the ones it has let go of since.
            while recentOrder.count > 1, recentBytes > PDFThumbnailRenderer.byteLimit / 2 || recentOrder.count > 64 {
                if let old = recent.removeValue(forKey: recentOrder.removeFirst()) { recentBytes -= bytes(old) }
            }
        }

        private func forgetRecent() { recent = [:]; recentOrder = []; recentBytes = 0 }

        private func scheduleReport(_ page: Int) {
            reportedPage = page
            pendingReport = page
            guard reportTask == nil else { return }
            // UIKit can notify us inside updateUIView or a SwiftUI-driven layout.
            // Coalesce reports and publish only after that update has unwound.
            reportTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self else { return }
                self.reportTask = nil
                let page = self.pendingReport
                self.pendingReport = nil
                guard let page, let parent = self.parent,
                      parent.scrollPage == self.lastInputPage else { return }
                self.lastInputPage = page
                if parent.scrollPage != page { parent.scrollPage = page }
            }
        }

        private func cancelReport() {
            reportTask?.cancel()
            reportTask = nil
            pendingReport = nil
        }

        private func resize() {
            guard let parent, let collection, let layout = collection.collectionViewLayout as? UICollectionViewFlowLayout else { return }
            let width = SheafGridPinch.contentWidth(of: collection)
            guard width.isFinite, width > 0 else { return }
            let fit = pinchController?.columns.map { PDFContactSheetFit(width: width, columns: $0) }
                ?? PDFContactSheetFit(width: width, wanted: chosenWidth ?? parent.thumbnailWidth)
            guard width != lastWidth || fit != layoutFit else { return }
            // Rotating, folding or Split View reflows the tiles under the old offset, so
            // scroll back to the page that led the view. Not on the first layout; a pinch
            // keeps its own anchor, and a page that is already waiting comes first.
            if width != lastWidth, lastWidth > 0, pinchController?.columns == nil, pendingPage == nil { pendingPage = reportedPage }
            lastWidth = width
            layoutFit = fit
            // The fallback size; `sizeForItemAt` shapes each page once ratios are known.
            layout.itemSize = CGSize(width: fit.thumbnailWidth, height: fit.thumbnailWidth / PDFContactSheetGrid.pageAspect + PageCell.footerHeight)
            layout.invalidateLayout()
        }

        private func aspect(forItem item: Int) -> CGFloat {
            guard let ratios = parent?.pageAspectRatios, ratios.indices.contains(item) else { return PDFContactSheetGrid.pageAspect }
            return min(PDFContactSheetGrid.maximumPageAspect, max(PDFContactSheetGrid.minimumPageAspect, CGFloat(ratios[item])))
        }

        /// Fixed tile width per column; height follows the page's own shape.
        func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> CGSize {
            let width = layoutFit?.thumbnailWidth ?? (collectionViewLayout as? UICollectionViewFlowLayout)?.itemSize.width ?? 144
            return CGSize(width: width, height: width / aspect(forItem: indexPath.item) + PageCell.footerHeight)
        }

        // MARK: Data source and delegate

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { parent?.pageCount ?? 0 }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: PageCell.reuseID, for: indexPath) as! PageCell
            cell.page = indexPath.item + 1
            configure(cell)
            return cell
        }

        func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            (cell as? PageCell)?.stop()
        }

        // MARK: Prefetching

        /// Warm the renderer's LRU for upcoming rows. Cells read the cached pixels
        /// when they appear, so a fast flick shows pages instead of spinners.
        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            guard let parent else { return }
            let url = parent.url, dimension = parent.pixelDimension, renderer = parent.renderer
            for path in indexPaths {
                let page = path.item + 1
                guard prefetches[page] == nil else { continue }
                let id = UUID()
                let task = Task { @MainActor [weak self] in
                    _ = try? await renderer.backgroundImage(url: url, page: page, maximumPixelDimension: dimension)
                    guard let self, self.prefetches[page]?.id == id else { return }
                    self.prefetches[page] = nil
                }
                prefetches[page] = (id, task)
            }
        }

        func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
            for path in indexPaths { prefetches.removeValue(forKey: path.item + 1)?.task.cancel() }
        }

        private func cancelPrefetches() {
            for entry in prefetches.values { entry.task.cancel() }
            prefetches.removeAll()
        }

        private func configure(_ cell: PageCell) {
            guard let parent else { return }
            cell.configure(url: parent.url, dimension: parent.pixelDimension, renderer: parent.renderer,
                           selected: cell.page == parent.selectedPage, known: recent[cell.page],
                           shown: { [weak self] page, image in self?.remember(image, page: page) }) { [weak self] page in
                // Lifting a pinch finger must not open a page.
                guard let self, self.pinchController?.columns == nil else { return }
                self.parent?.select(page)
            }
        }

        // MARK: Scrolling

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isAdjustingScroll, pendingPage == nil, pinchController?.columns == nil, let collection else { return }
            // Until `resize` has seen a new width, the offset lies over other pages:
            // reporting one of them would replace the page to scroll back to.
            guard SheafGridPinch.contentWidth(of: collection) == lastWidth else { return }
            guard let page = leadingPage(in: collection), page != reportedPage else { return }
            scheduleReport(page)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            parent?.workBudget?.setPDFInteraction(scrollInteraction, active: true)
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { parent?.workBudget?.setPDFInteraction(scrollInteraction, active: false) }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            parent?.workBudget?.setPDFInteraction(scrollInteraction, active: false)
        }

        func stop() {
            pinchController?.reset()
            pinchController = nil
            cancelReport()
            cancelPrefetches()
            collection?.prefetchDataSource = nil
            parent?.workBudget?.setPDFInteraction(scrollInteraction, active: false)
            for cell in collection?.visibleCells ?? [] { (cell as? PageCell)?.stop() }
            if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
            memoryObserver = nil
            forgetRecent()
            collection?.didLayout = nil
            collection?.delegate = nil; collection?.dataSource = nil
            parent = nil; collection = nil; pendingPage = nil
            lastInputPage = nil; reportedPage = nil
        }
    }

    @MainActor final class PageCell: UICollectionViewCell {
        static let reuseID = "Gather.PDFPage"
        static let numberFont = UIFontMetrics(forTextStyle: .callout)
            .scaledFont(for: .monospacedDigitSystemFont(ofSize: 16, weight: .regular))
        static var footerHeight: CGFloat { 10 + ceil(numberFont.lineHeight) }

        var page = 1
        private let card = Card(type: .custom)

        /// The card sets its own shadow's outline when it is laid out. Without one the shadow
        /// is worked out from the card's contents off screen, for every tile, every time one
        /// moves; set from the cell, it was the outline of the size the card had before.
        final class Card: UIButton {
            override func layoutSubviews() {
                super.layoutSubviews()
                guard layer.shadowPath?.boundingBox != bounds else { return }
                layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 6).cgPath
            }
        }
        private var activate: ((Int) -> Void)?
        private var selectedPage = false
        private let preview = UIImageView()
        private let number = UILabel()
        private let spinner = UIActivityIndicatorView(style: .medium)
        private let unavailable = UIImageView(image: UIImage(systemName: "doc.questionmark"))
        private var task: Task<Void, Never>?
        private var request: Request?
        private struct Request: Equatable { let url: URL; let page: Int; let dimension: Int; let renderer: ObjectIdentifier }

        override init(frame: CGRect) {
            super.init(frame: frame)
            card.backgroundColor = .white
            card.layer.cornerRadius = 6
            card.layer.cornerCurve = .continuous
            card.layer.shadowColor = UIColor.black.cgColor
            card.layer.shadowOpacity = 0.08
            card.layer.shadowRadius = 5
            card.layer.shadowOffset = CGSize(width: 0, height: 3)
            preview.contentMode = .scaleAspectFit
            preview.layer.cornerRadius = 6
            preview.clipsToBounds = true
            unavailable.tintColor = .gray
            unavailable.isHidden = true
            number.font = Self.numberFont
            number.adjustsFontForContentSizeCategory = true
            number.textAlignment = .center
            for child in [card, number] { child.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview(child) }
            for child in [preview, spinner, unavailable] { child.translatesAutoresizingMaskIntoConstraints = false; card.addSubview(child) }
            NSLayoutConstraint.activate([
                card.topAnchor.constraint(equalTo: contentView.topAnchor),
                card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                // The layout sizes each cell to its page's shape; the card fills it above the number.
                card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Self.footerHeight),
                preview.topAnchor.constraint(equalTo: card.topAnchor),
                preview.bottomAnchor.constraint(equalTo: card.bottomAnchor),
                preview.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                preview.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                spinner.centerXAnchor.constraint(equalTo: card.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: card.centerYAnchor),
                unavailable.centerXAnchor.constraint(equalTo: card.centerXAnchor),
                unavailable.centerYAnchor.constraint(equalTo: card.centerYAnchor),
                number.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 10),
                number.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                number.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
            ])
            for child in [preview, spinner, unavailable] as [UIView] { child.isUserInteractionEnabled = false }
            card.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                self.activate?(self.page)
            }, for: .primaryActionTriggered)
            // The card is the tappable, testable element; the number is decorative.
            card.isAccessibilityElement = true
            card.accessibilityHint = "Open this page in the reader"
            number.isAccessibilityElement = false
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (cell: PageCell, _: UITraitCollection) in
                cell.applyBorder()
            }
        }

        // CGColor borders do not follow appearance changes on their own.
        private func applyBorder() {
            card.layer.borderWidth = selectedPage ? 3 : 1
            card.layer.borderColor = (selectedPage ? UIColor.systemTeal : UIColor.label.withAlphaComponent(0.1))
                .resolvedColor(with: traitCollection).cgColor
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func prepareForReuse() { super.prepareForReuse(); stop() }

        /// `known` is a picture of this page already shown, of whatever size: it is shown at
        /// once, and replaced only if the renderer has or draws a sharper one. `shown` is told
        /// each picture the tile shows.
        func configure(url: URL, dimension: Int, renderer: PDFThumbnailRenderer, selected: Bool,
                       known: UIImage? = nil, shown: @escaping (Int, UIImage) -> Void = { _, _ in },
                       activate: @escaping (Int) -> Void) {
            self.activate = activate
            number.text = String(page)
            number.textColor = selected ? .label : .secondaryLabel
            selectedPage = selected
            applyBorder()
            card.accessibilityLabel = "Page \(page)"
            card.accessibilityIdentifier = "reader.contact.page.\(page)"
            card.accessibilityTraits = selected ? [.button, .selected] : .button
            let next = Request(url: url, page: page, dimension: dimension, renderer: ObjectIdentifier(renderer))
            guard request != next else { return }
            task?.cancel(); request = next
            // Keep a lower-resolution image while a sharper tier renders for the same page.
            if preview.image == nil, let known { preview.image = known }
            if preview.image == nil { spinner.startAnimating() } else { spinner.stopAnimating() }
            unavailable.isHidden = true
            task = Task { @MainActor [weak self] in
                @MainActor func show(_ image: CGImage) {
                    guard let self, self.request == next else { return }
                    let picture = UIImage(cgImage: image, scale: 2, orientation: .up)
                    self.preview.image = picture
                    self.spinner.stopAnimating()
                    shown(next.page, picture)
                }
                do {
                    // Prefetched or revisited pages are already drawn, at this size or another:
                    // show them at once. One as large as is wanted is all the tile needs.
                    // The delay only guards fresh renders during a fast flick.
                    if let cached = await renderer.cachedImage(url: url, page: next.page, near: dimension) {
                        show(cached.image)
                        if cached.dimension >= dimension { return }
                    }
                    try await Task.sleep(for: .milliseconds(120))
                    let image = try await renderer.backgroundImage(url: url, page: next.page, maximumPixelDimension: dimension)
                    try Task.checkCancellation()
                    show(image)
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled, let self, self.request == next else { return }
                    self.spinner.stopAnimating()
                    self.unavailable.isHidden = false
                }
            }
        }

        func stop() {
            task?.cancel(); task = nil; request = nil; activate = nil
            preview.image = nil
            spinner.stopAnimating()
            unavailable.isHidden = true
        }
    }
}
#endif
