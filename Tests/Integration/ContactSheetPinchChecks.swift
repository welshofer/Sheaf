import SwiftUI
import UIKit
import SheafCore
@testable import Sheaf

/// Delivers individual recognizer events so the test can inspect the live collection before lift.
@MainActor private final class TestPinch: UIPinchGestureRecognizer {
    private weak var receiver: NSObject?
    private var action: Selector?
    private var phase: UIGestureRecognizer.State = .possible

    override func addTarget(_ target: Any, action: Selector) {
        super.addTarget(target, action: action)
        receiver = target as? NSObject
        self.action = action
    }

    override var state: UIGestureRecognizer.State {
        get { phase }
        set { phase = newValue }
    }
    override var numberOfTouches: Int { phase == .began || phase == .changed ? 2 : 0 }
    override func location(in view: UIView?) -> CGPoint {
        guard let view else { return .zero }
        return CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    }

    func send(_ phase: UIGestureRecognizer.State, scale: CGFloat) {
        self.phase = phase
        self.scale = scale
        guard let receiver, let action else { preconditionFailure("The grid did not register its pinch action") }
        _ = receiver.perform(action, with: self)
    }
}

@MainActor @main private enum ContactSheetPinchChecks {
    struct Failure: Error { let message: String }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    private static func checkReader() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let page = CGRect(x: 0, y: 0, width: 300, height: 400)
        try UIGraphicsPDFRenderer(bounds: page).writePDF(to: url) { pdf in
            for _ in 0..<30 { pdf.beginPage() }
        }

        let pinch = TestPinch()
        let coordinator = PDFContactSheetGrid.Coordinator()
        let grid = coordinator.makeView(pinch: pinch)
        defer { coordinator.stop() }
        grid.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        var saved: [Double] = []
        var selected: [Int] = []
        let renderer = PDFThumbnailRenderer()
        func update(wanted: Double) {
            coordinator.update(PDFContactSheetGrid(url: url, pageCount: 30, selectedPage: 1,
                thumbnailWidth: wanted, pixelDimension: 360, renderer: renderer, workBudget: nil,
                scrollPage: .constant(1), scrollRequestID: nil,
                resize: { saved.append($0) }, select: { selected.append($0) }))
        }
        func frame(at index: Int) throws -> CGRect {
            let path = IndexPath(item: index, section: 0)
            guard let attributes = grid.layoutAttributesForItem(at: path) else {
                throw Failure(message: "Missing layout attributes for page \(index + 1)")
            }
            return attributes.frame
        }
        func checkRow(_ columns: Int) throws {
            grid.layoutIfNeeded()
            let frames = try (0...columns).map { try frame(at: $0) }
            let row = frames.prefix(columns)
            try require(row.allSatisfy { $0.minY == frames[0].minY } && frames[columns].minY > frames[0].maxY,
                        "Expected \(columns) pages on the first row, got frames \(frames)")
            try require(abs(frames[0].minX - 24) <= 1 && abs(frames[columns - 1].maxX - (grid.bounds.width - 24)) <= 1,
                        "The \(columns)-column row does not fit both edges")
            try require(CATransform3DIsIdentity(grid.layer.sublayerTransform), "The grid enlarged or clipped the laid-out row")
        }

        update(wanted: 155)
        try checkRow(5)
        // Page 13 starts in the middle of the third row. Its center can stay at the
        // fingertips' height through each reflow without hitting either scroll boundary.
        grid.contentOffset.y = try frame(at: 12).midY - grid.bounds.height / 2
        func checkTouchedPage() throws {
            try require(abs(try frame(at: 12).midY - grid.bounds.midY) <= 1, "The touched page moved away from the pinch")
        }
        pinch.send(.began, scale: 1)
        pinch.send(.changed, scale: 1.3)
        try checkRow(4)
        try checkTouchedPage()
        // Rest both fingers, then resume and reverse within the same gesture.
        try await Task.sleep(for: .milliseconds(1200))
        pinch.send(.changed, scale: 1.8)
        try checkRow(3)
        try checkTouchedPage()
        pinch.send(.changed, scale: 1.3)
        try checkRow(4)
        pinch.send(.changed, scale: 1.8)
        try checkRow(3)
        try require(saved.isEmpty, "A live layout was saved before release")
        let beforeLift = grid.contentOffset
        pinch.send(.ended, scale: 1.8)
        try checkRow(3)
        try require(saved.count == 1, "Release did not save exactly one thumbnail width")
        update(wanted: saved[0])
        try checkRow(3)
        try require(grid.contentOffset == beforeLift, "Lifting the fingers moved the grid")

        pinch.send(.began, scale: 1)
        pinch.send(.changed, scale: 0.57)
        try checkRow(5)
        pinch.send(.cancelled, scale: 0.57)
        try checkRow(3)
        try require(saved.count == 1, "A cancelled pinch saved its width")
        try require(selected.isEmpty, "A pinch opened a page")
    }

    private static func checkCovers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PDFLibraryStore(storageDirectory: directory)
        let files = try (1...140).map { index in
            try PDFFileObservation(relativePath: "Cover \(index).pdf", sha256: String(format: "%064x", index), byteCount: 128)
        }
        store.reconcile(observed: files, scanIsComplete: true)
        let documents = store.documents
        try require(documents.count == 140, "Failed to prepare the cover grid fixture")

        let pinch = TestPinch()
        let coordinator = SheafCoverCollection<EmptyView>.Coordinator()
        let grid = coordinator.makeView(pinch: pinch)
        defer { coordinator.stop() }
        grid.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        var saved: [Double] = []
        func update(wanted: Double) {
            coordinator.update(SheafCoverCollection(documents: documents, wantedWidth: wanted,
                itemHeight: { width, _ in width + 44 }, resize: { saved.append($0) },
                open: { _ in preconditionFailure("Pinching opened a cover") }, cover: { _, _, _ in EmptyView() }))
        }
        update(wanted: 155)
        grid.layoutIfNeeded()
        // Document 103 starts in the center column of row 21. Keeping the old
        // offset for even one frame would show entirely different documents.
        let index = 102
        let path = IndexPath(item: index, section: 0)
        guard let original = grid.layoutAttributesForItem(at: path)?.frame else { throw Failure(message: "Missing cover") }
        grid.contentOffset.y = original.midY - grid.bounds.height / 2
        grid.layoutIfNeeded()
        func checkLiveRow(_ columns: Int) throws {
            let width = PDFContactSheetFit(width: grid.bounds.width, columns: columns).thumbnailWidth
            let height = width + 44
            let row = index / columns
            let rowY = 24 + CGFloat(row) * (height + 24)
            // Sample before asking UIKit for another layout pass or yielding the run loop.
            try require(abs(grid.bounds.midY - (rowY + height / 2)) <= 1,
                        "During the pinch, \(columns) columns lost the touched cover at index \(index)")
            let frames = try (0..<columns).map { column in
                let path = IndexPath(item: row * columns + column, section: 0)
                guard let frame = grid.layoutAttributesForItem(at: path)?.frame else { throw Failure(message: "Missing cover row") }
                return frame
            }
            try require(frames.allSatisfy { abs($0.minY - rowY) <= 1 && abs($0.width - width) <= 1 },
                        "Cover frames did not reflow at \(columns) columns: \(frames)")
            try require(abs(frames[0].minX - 24) <= 1 && abs(frames[columns - 1].maxX - (grid.bounds.width - 24)) <= 1,
                        "The live cover row extended outside the grid")
            try require(CATransform3DIsIdentity(grid.layer.sublayerTransform), "The grid scaled its old cover row")
        }

        try checkLiveRow(5)
        pinch.send(.began, scale: 1)
        for (scale, columns) in [(1.3, 4), (1.8, 3), (1.3, 4), (1.8, 3)] {
            pinch.send(.changed, scale: scale)
            try checkLiveRow(columns)
        }
        try require(saved.isEmpty, "A live cover layout was saved before release")
        pinch.send(.ended, scale: 1.8)
        try require(saved.count == 1, "Release should save the cover size once")
        update(wanted: saved[0])
        try checkLiveRow(3)
    }

    static func main() async {
        do {
            let selection = CommandLine.arguments.dropFirst().first ?? "all"
            try require(["reader", "covers", "all"].contains(selection), "Unknown pinch check: \(selection)")
            if selection != "covers" {
                try await checkReader()
                print("PASS: the live reader grid filled each row at five, four and three columns before lift, kept its layout on release, and restored it on cancellation")
            }
            if selection != "reader" {
                try checkCovers()
                print("PASS: the cover grid reflowed around document 103 at five, four and three columns during one pinch and kept the same row on release")
            }
        } catch {
            print("FAILED: \(error)")
            exit(1)
        }
    }
}
