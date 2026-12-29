#if os(iOS)
import SwiftUI
import UIKit
import SheafCore

/// Hosts each SwiftUI cover and its menu in a reusable cell. UIKit reflows the rows
/// and positions the touched document in the same layout pass as the reader's grid.
@MainActor
struct SheafCoverCollection<Cover: View>: UIViewRepresentable {
    let documents: [PDFRecord]
    let wantedWidth: Double
    let itemHeight: (CGFloat, UITraitCollection) -> CGFloat
    let resize: (Double) -> Void
    let open: (PDFRecord) -> Void
    @ViewBuilder let cover: (PDFRecord, CGFloat, @escaping () -> Void) -> Cover

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UICollectionView {
        let view = context.coordinator.makeView()
        context.coordinator.update(self)
        return view
    }

    func updateUIView(_ view: UICollectionView, context: Context) { context.coordinator.update(self) }
    static func dismantleUIView(_ view: UICollectionView, coordinator: Coordinator) { coordinator.stop() }

    @MainActor final class Coordinator: NSObject {
        private var parent: SheafCoverCollection?
        private weak var collection: SheafCoverCollectionView?
        private var source: UICollectionViewDiffableDataSource<Int, UUID>?
        private var records: [UUID: PDFRecord] = [:]
        private var fit: PDFContactSheetFit?
        private var pinchController: SheafGridPinch?
        private var chosenWidth: Double?

        func makeView(pinch: UIPinchGestureRecognizer = UIPinchGestureRecognizer()) -> UICollectionView {
            let layout = UICollectionViewFlowLayout()
            layout.estimatedItemSize = .zero
            layout.minimumInteritemSpacing = PDFContactSheetFit.spacing
            layout.minimumLineSpacing = PDFContactSheetFit.spacing
            let inset = PDFContactSheetFit.sideMargins / 2
            layout.sectionInset = UIEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
            let view = SheafCoverCollectionView(frame: .zero, collectionViewLayout: layout)
            view.backgroundColor = .clear
            view.alwaysBounceVertical = true
            view.allowsSelection = false
            view.accessibilityIdentifier = "covers.grid"
            view.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "sheaf.cover")
            source = UICollectionViewDiffableDataSource(collectionView: view) { [weak self] view, path, id in
                let cell = view.dequeueReusableCell(withReuseIdentifier: "sheaf.cover", for: path)
                self?.configure(cell, id: id)
                return cell
            }
            view.willLayout = { [weak self] in self?.sizeItems() }
            collection = view
            pinchController = SheafGridPinch(collection: view, recognizer: pinch,
                currentFit: { [weak self] in self?.fit },
                wantedWidth: { [weak self] in self?.chosenWidth ?? self?.parent?.wantedWidth },
                reflow: { [weak self] in self?.sizeItems() },
                commitWidth: { [weak self] width in
                    self?.chosenWidth = width
                    self?.parent?.resize(width)
                })
            // One finger may land on each of two hosted covers. Resolve activation
            // once for the whole grid so lifting those fingers cannot open either PDF.
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.require(toFail: pinch)
            view.addGestureRecognizer(tap)
            return view
        }

        @objc private func tapped(_ tap: UITapGestureRecognizer) {
            guard tap.state == .ended, let collection,
                  let path = collection.indexPathForItem(at: tap.location(in: collection)),
                  let id = source?.itemIdentifier(for: path), let document = records[id] else { return }
            parent?.open(document)
        }

        func update(_ value: SheafCoverCollection) {
            let previous = parent
            parent = value
            if previous?.wantedWidth != value.wantedWidth { chosenWidth = nil }
            guard let source, let collection else { return }
            // The outline supplies a cached array, so equality is constant time when
            // the array shares storage. Read model IDs only for a new set/order.
            if previous?.documents != value.documents {
                let items = value.documents.map { ($0.id, $0) }
                records = Dictionary(uniqueKeysWithValues: items)
                pinchController?.reset()
                var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
                snapshot.appendSections([0])
                snapshot.appendItems(items.map(\.0))
                source.apply(snapshot, animatingDifferences: false)
            }
            sizeItems()
            // The same PDFs can appear in two different collections. Refresh visible
            // menus when the caller's scope changes even if the IDs remain the same.
            for path in collection.indexPathsForVisibleItems {
                if let cell = collection.cellForItem(at: path), let id = source.itemIdentifier(for: path) {
                    configure(cell, id: id)
                }
            }
        }

        private func configure(_ cell: UICollectionViewCell, id: UUID) {
            guard let parent, let document = records[id] else { return }
            let content = parent.cover
            let activate: () -> Void = { [weak self] in
                guard let self, self.pinchController?.columns == nil, let current = self.records[id] else { return }
                self.parent?.open(current)
            }
            cell.contentConfiguration = UIHostingConfiguration {
                GeometryReader { geometry in
                    content(document, geometry.size.width, activate)
                }
                .id(id)
            }
            .margins(.all, 0)
        }

        private func sizeItems() {
            guard let parent, let collection,
                  let layout = collection.collectionViewLayout as? UICollectionViewFlowLayout else { return }
            let width = SheafGridPinch.contentWidth(of: collection)
            guard width.isFinite, width > 0 else { return }
            let next = pinchController?.columns.map { PDFContactSheetFit(width: width, columns: $0) }
                ?? PDFContactSheetFit(width: width, wanted: chosenWidth ?? parent.wantedWidth)
            let size = CGSize(width: next.thumbnailWidth, height: parent.itemHeight(next.thumbnailWidth, collection.traitCollection))
            guard next != fit || layout.itemSize != size else { return }
            fit = next
            layout.itemSize = size
            layout.invalidateLayout()
        }

        func stop() {
            pinchController?.reset()
            pinchController = nil
            collection?.willLayout = nil
            collection?.dataSource = nil
            source = nil
            records.removeAll()
            parent = nil
        }
    }
}

@MainActor private final class SheafCoverCollectionView: UICollectionView {
    var willLayout: (() -> Void)?
    override func layoutSubviews() {
        willLayout?()
        super.layoutSubviews()
    }
}
#endif
