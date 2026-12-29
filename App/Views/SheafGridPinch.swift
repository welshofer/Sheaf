#if os(iOS)
import UIKit
import SheafCore

/// Reflows a collection at each pinch threshold, keeping the touched part of the
/// same item at the fingers' height. The owner supplies its layout and saved width.
@MainActor final class SheafGridPinch: NSObject {
    private struct Pinch {
        let initialFit: PDFContactSheetFit
        let item: IndexPath
        let fractionDownItem: CGFloat
        var viewportY: CGFloat
        var columns: Int
    }

    private weak var collection: UICollectionView?
    private weak var recognizer: UIPinchGestureRecognizer?
    private let currentFit: () -> PDFContactSheetFit?
    private let wantedWidth: () -> Double?
    private let reflow: () -> Void
    private let commitWidth: (Double) -> Void
    private let interactionChanged: (Bool) -> Void
    private let didFinish: () -> Void
    private var pinch: Pinch?
    private var watch: Task<Void, Never>?

    /// During a pinch the owner sizes its collection to this column count.
    var columns: Int? { pinch?.columns }

    init(collection: UICollectionView, recognizer: UIPinchGestureRecognizer = UIPinchGestureRecognizer(),
         currentFit: @escaping () -> PDFContactSheetFit?, wantedWidth: @escaping () -> Double?,
         reflow: @escaping () -> Void, commitWidth: @escaping (Double) -> Void,
         interactionChanged: @escaping (Bool) -> Void = { _ in }, didFinish: @escaping () -> Void = {}) {
        self.collection = collection
        self.recognizer = recognizer
        self.currentFit = currentFit
        self.wantedWidth = wantedWidth
        self.reflow = reflow
        self.commitWidth = commitWidth
        self.interactionChanged = interactionChanged
        self.didFinish = didFinish
        super.init()
        recognizer.addTarget(self, action: #selector(pinched(_:)))
        collection.addGestureRecognizer(recognizer)
    }

    static func contentWidth(of collection: UICollectionView) -> CGFloat {
        collection.bounds.width - collection.adjustedContentInset.left - collection.adjustedContentInset.right
    }

    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        guard let collection else { return }
        switch recognizer.state {
        case .began:
            collection.layoutIfNeeded()
            let point = recognizer.location(in: collection)
            // A pinch can begin in the gutter between items.
            let layout = collection.collectionViewLayout
            let touched = collection.indexPathForItem(at: point).flatMap { layout.layoutAttributesForItem(at: $0) }
            let anchor = touched ?? layout.layoutAttributesForElements(in: collection.bounds)?.min {
                hypot($0.center.x - point.x, $0.center.y - point.y) < hypot($1.center.x - point.x, $1.center.y - point.y)
            }
            guard let fit = currentFit(), let anchor, anchor.frame.height > 0 else { return }
            let fraction = (point.y - anchor.frame.minY) / anchor.frame.height
            pinch = Pinch(initialFit: fit, item: anchor.indexPath, fractionDownItem: min(1, max(0, fraction)),
                          viewportY: point.y - collection.bounds.minY, columns: fit.columns)
            interactionChanged(true)
            watchTouches()
            fallthrough
        case .changed:
            guard var pinch else { return }
            guard recognizer.numberOfTouches >= 2 else { finish(commit: true); return }
            let fit = pinch.initialFit.pinched(by: recognizer.scale, in: Self.contentWidth(of: collection))
            guard fit.columns != pinch.columns else { return }
            pinch.columns = fit.columns
            pinch.viewportY = recognizer.location(in: collection).y - collection.bounds.minY
            self.pinch = pinch
            reflow(around: pinch, in: collection)
        case .ended:
            finish(commit: true)
        default:
            finish(commit: false)
        }
    }

    private func reflow(around anchor: Pinch, in collection: UICollectionView) {
        reflow()
        collection.layoutIfNeeded()
        guard let frame = collection.layoutAttributesForItem(at: anchor.item)?.frame else { return }
        let inset = collection.adjustedContentInset
        let y = frame.minY + anchor.fractionDownItem * frame.height - anchor.viewportY
        let bottom = collection.contentSize.height - collection.bounds.height + inset.bottom
        collection.contentOffset.y = max(-inset.top, min(y, bottom))
    }

    /// Some pinches lose the end callback after a finger lifts. A stationary two-finger
    /// hold is still active and can reverse direction from the same starting fit.
    private func watchTouches() {
        watch?.cancel()
        watch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, let recognizer = self.recognizer else { return }
                let tracking = recognizer.state == .began || recognizer.state == .changed
                if tracking && recognizer.numberOfTouches >= 2 { continue }
                self.finish(commit: recognizer.state != .cancelled && recognizer.state != .failed)
                if tracking {
                    recognizer.isEnabled = false
                    recognizer.isEnabled = true
                }
                return
            }
        }
    }

    private func finish(commit: Bool) {
        guard let pinch else { return }
        guard let collection, let fit = currentFit(), let wanted = wantedWidth() else {
            reset()
            return
        }
        let width = Self.contentWidth(of: collection)
        let saved = PDFContactSheetFit(width: width, wanted: wanted)
        reset()
        if fit != saved {
            if commit {
                // The collection already has these frames. Save the width once on finger-up.
                commitWidth(PDFContactSheetFit.wanted(forColumns: fit.columns, width: width))
            } else {
                reflow(around: pinch, in: collection)
            }
        }
        didFinish()
    }

    /// An explicit jump, a data-source replacement or teardown supersedes the gesture.
    func reset() {
        guard pinch != nil else { return }
        pinch = nil
        watch?.cancel()
        watch = nil
        interactionChanged(false)
    }
}
#endif
