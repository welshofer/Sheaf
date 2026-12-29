import SwiftUI
import SheafCore
#if os(iOS)
import UIKit
#endif

/// One PDF's cover, or a plain page until it is drawn. Decorative: the title beside
/// or under it is what names the PDF.
struct SheafCover: View {
    let document: PDFRecord
    let folder: PDFFolder
    var cornerRadius: CGFloat = 3
    /// `.row` for a cover a few dozen points tall, which gets a small picture of its own.
    var size = SheafCoverStore.Size.full
    /// A PDF no longer in the folder is always marked in the corner. With this, so is one that
    /// could not be read or needs review, as in the overview; a sidebar row says so beside its title.
    var marksReadingProblems = false
    @State private var loaded: (request: Request, image: CGImage)?

    private struct Request: Equatable { let sha256: String; let path: String; let missing: Bool; let size: SheafCoverStore.Size }
    private var request: Request {
        Request(sha256: document.sha256, path: document.relativePath, missing: document.isMissing, size: size)
    }

    var body: some View {
        let target = request
        let image = loaded?.request == target ? loaded?.image : nil
        ZStack {
            // A reflow creates new tile views. Draw cached covers in their first frame.
            if let image = image ?? SheafCoverStore.shared.remembered(document.sha256, size: size) {
                Image(decorative: image, scale: 1).resizable().interpolation(.medium).scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.15), lineWidth: 0.5))
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(.quaternary)
                    .aspectRatio(0.77, contentMode: .fit)
                    .overlay(Image(systemName: "doc.text")
                        .imageScale(.small).foregroundStyle(.secondary))
            }
        }
        .overlay(alignment: .topTrailing) {
            if let badge {
                Image(systemName: badge.image)
                    .font(.system(size: size == .row ? 10 : 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: size == .row ? 18 : 28, height: size == .row ? 18 : 28)
                    .background(.background, in: Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.2), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                    .help(badge.text)
                    .padding(size == .row ? 2 : 5)
            }
        }
        .accessibilityHidden(true)
        .task(id: target) {
            guard target == request, !Task.isCancelled else { return }
            loaded = nil
            if let saved = SheafCoverStore.shared.remembered(target.sha256, size: target.size) {
                loaded = (target, saved)
                return
            }
            // A PDF that cannot be read yet (still arriving from iCloud, or the folder
            // is still being opened) is tried again a few times while it is on screen.
            // One no longer in the folder is not opened: its saved cover is looked for once.
            for wait in target.missing ? [0] : [0, 2, 6, 20] {
                if wait > 0 { do { try await Task.sleep(for: .seconds(wait)) } catch { return } }
                guard !Task.isCancelled, request == target else { return }
                let result = await SheafCoverStore.shared.load(sha256: target.sha256, relativePath: target.path,
                                                              missing: target.missing, in: folder, size: target.size)
                guard !Task.isCancelled, request == target else { return }
                if let result { loaded = (target, result); return }
            }
        }
    }

    /// What the corner marks, or nil for nothing. A cover that marks only a PDF no longer in the
    /// folder reads nothing else of one that is there, so it is not drawn again as that PDF is read.
    private var badge: SheafOutline.Status? {
        guard document.isMissing || marksReadingProblems,
              let status = SheafOutline.status(of: document), status.needsAttention else { return nil }
        return status
    }
}

/// How the PDFs of a branch are laid out while no PDF is open.
enum SheafOverviewLayout: String, CaseIterable, Identifiable {
    case covers, list
    var id: String { rawValue }
    var label: String { self == .covers ? "Covers" : "List" }
    var image: String { self == .covers ? "square.grid.2x2" : "list.bullet" }
}

/// The PDFs of the Library or of one collection, shown where the reader is while
/// no PDF is open: as covers or as a list, whichever was last chosen.
struct SheafOverview<MenuItems: View>: View {
    let store: PDFLibraryStore
    let title: String
    let documents: [PDFRecord]
    @Binding var layout: SheafOverviewLayout
    /// The order `documents` is in.
    var sort = SheafSort.newest
    let open: (PDFRecord) -> Void
    @ViewBuilder let menu: (PDFRecord) -> MenuItems
    /// The cover size the grid keeps, and the width the covers are laid out in once it is measured.
    @AppStorage("sheafOverviewThumbnailWidth") private var wantedCoverWidth = 132.0
    @State private var gridWidth: CGFloat = 0

    var body: some View {
        Group {
            if documents.isEmpty {
                ContentUnavailableView("No PDFs here", systemImage: "tray",
                                       description: Text("Choose Library or another collection in the sidebar."))
            } else if layout == .covers {
                SheafCoverGrid(folder: store.folder, documents: documents, open: open, menu: menu)
            } else {
                list
            }
        }
        .navigationTitle(title)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { gridWidth = $0 }
        .toolbar {
            #if os(macOS)
            // A pinch on a trackpad changes the covers' size; these do it for a mouse and the keyboard.
            if layout == .covers, !documents.isEmpty {
                ToolbarItem(id: "overview.coverSize", placement: .primaryAction) { coverSizeControls }
            }
            #endif
            ToolbarItem(placement: .primaryAction) {
                Picker("Show as", selection: $layout) {
                    ForEach(SheafOverviewLayout.allCases) { Label($0.label, systemImage: $0.image).accessibilityLabel($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Show these PDFs as covers or as a list")
                .accessibilityIdentifier("overview.layout")
            }
        }
    }

    #if os(macOS)
    /// One more or one fewer cover across, within what the grid takes at this width.
    private var coverSizeControls: some View {
        let width = Double(gridWidth)
        let fit = gridWidth > 0 ? PDFContactSheetFit(width: width, wanted: wantedCoverWidth) : nil
        let columns = fit?.columns ?? 0
        return ControlGroup {
            Button("Smaller covers", systemImage: "minus.magnifyingglass") {
                wantedCoverWidth = PDFContactSheetFit.wanted(forColumns: columns + 1, width: width)
            }
            .disabled(fit == nil || columns >= PDFContactSheetFit.mostColumns(width: width))
            .help("Smaller covers")
            .accessibilityIdentifier("overview.covers.smaller")
            Button("Larger covers", systemImage: "plus.magnifyingglass") {
                wantedCoverWidth = PDFContactSheetFit.wanted(forColumns: columns - 1, width: width)
            }
            .disabled(fit == nil || columns <= PDFContactSheetFit.fewestColumns(width: width))
            .help("Larger covers")
            .accessibilityIdentifier("overview.covers.larger")
        }
        .labelStyle(.iconOnly)
    }
    #endif

    private var list: some View {
        List(documents, id: \.id) { document in
            Button { open(document) } label: {
                HStack(spacing: 12) {
                    SheafCover(document: document, folder: store.folder, cornerRadius: 3, size: .row, marksReadingProblems: true)
                        .frame(width: 40, height: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(document.title).lineLimit(2)
                        Text(SheafOutline.overviewLine(of: document))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 12)
                    // The value the list is sorted by, so the order explains itself.
                    Text(sort.listDetail(byteCount: document.byteCount, addedAt: document.addedAt, modifiedAt: document.fileModifiedAt))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { menu(document) }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("overview.document." + document.filename)
        }
        .listStyle(.plain)
        .accessibilityIdentifier("overview.list")
    }
}

/// Library and collection covers share their zoom level. The reader has a separate preference.
private struct SheafCoverGrid<MenuItems: View>: View {
    let folder: PDFFolder
    let documents: [PDFRecord]
    let open: (PDFRecord) -> Void
    @ViewBuilder let menu: (PDFRecord) -> MenuItems

    @AppStorage("sheafOverviewThumbnailWidth") private var wantedWidth = 132.0
    @Environment(\.displayScale) private var displayScale
    #if os(macOS)
    @State private var position = ScrollPosition(idType: UUID.self)
    @State private var pinch: Pinch?
    @GestureState private var magnifying = false

    // Scrolling updates these measurements without rebuilding the grid on every scroll tick.
    @State private var measurements = Measurements()
    private final class Measurements {
        var gridOrigin = CGPoint.zero
        var titleHeight: CGFloat = 0
    }

    private struct Pinch {
        let initialFit: PDFContactSheetFit
        let documentID: UUID
        let fractionDownTile: CGFloat
        let viewportY: CGFloat
        var columns: Int
    }

    private let spacing = PDFContactSheetFit.spacing
    private let inset = PDFContactSheetFit.sideMargins / 2
    #endif
    private let titleSpacing = 8.0

    var body: some View {
        #if os(iOS)
        SheafCoverCollection(documents: documents, wantedWidth: wantedWidth, itemHeight: { width, traits in
            let captionLine = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: traits).lineHeight
            return coverHeight(width) + titleSpacing + 2 * ceil(captionLine)
        }, resize: { wantedWidth = $0 }, open: open) { document, width, activate in
            cover(document, width: width, activate: activate)
        }
        #else
        GeometryReader { viewport in
            let width = viewport.size.width
            let saved = PDFContactSheetFit(width: width, wanted: wantedWidth)
            let fit = pinch.map { PDFContactSheetFit(width: width, columns: $0.columns) } ?? saved
            let column = GridItem(.flexible(minimum: 1), spacing: spacing, alignment: .top)
            ScrollView {
                LazyVGrid(columns: Array(repeating: column, count: fit.columns), spacing: spacing) {
                    ForEach(documents, id: \.id) { document in
                        cover(document, width: fit.thumbnailWidth) { if pinch == nil { open(document) } }
                    }
                }
                .scrollTargetLayout()
                // Retire the old rows together. Otherwise offscreen cells from the previous
                // column count can briefly draw over the newly visible covers during reflow.
                .id(fit.columns)
                .transition(.identity)
                .onGeometryChange(for: CGPoint.self) { $0.frame(in: .scrollView).origin } action: {
                    measurements.gridOrigin = $0
                }
                .padding(inset)
            }
            .scrollPosition($position)
            .contentShape(Rectangle())
            .accessibilityIdentifier("covers.grid")
            .highPriorityGesture(magnification(in: viewport.size))
            .onChange(of: magnifying) {
                // SwiftUI resets gesture state on cancellation as well as on finger-up.
                if !magnifying, let cancelled = pinch {
                    pinch = nil
                    if cancelled.columns != saved.columns { restoreAnchor(cancelled, fit: saved, viewportHeight: viewport.size.height) }
                }
            }
        }
        #endif
    }

    private func cover(_ document: PDFRecord, width: CGFloat, activate: @escaping () -> Void) -> some View {
        Group {
            #if os(iOS)
            // The collection handles single-finger taps. VoiceOver can activate the same cover.
            coverLabel(document, width: width)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { activate() }
            #else
            Button(action: activate) { coverLabel(document, width: width) }
                .buttonStyle(.plain)
            #endif
        }
        .contextMenu { menu(document) }
        .help(document.title + "\n" + document.relativePath)
        .accessibilityLabel(document.title)
        .accessibilityValue(SheafOutline.status(of: document)?.text ?? "")
        .accessibilityIdentifier("covers.document." + document.filename)
    }

    private func coverLabel(_ document: PDFRecord, width: CGFloat) -> some View {
        VStack(spacing: titleSpacing) {
            SheafCover(document: document, folder: folder, cornerRadius: 6, marksReadingProblems: true)
                .frame(height: coverHeight(width), alignment: .bottom)
                .shadow(color: .black.opacity(0.18), radius: 5, y: 3)
            Text(document.title).font(.callout).lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                #if os(macOS)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measurements.titleHeight = $0 }
                #endif
        }
        .contentShape(Rectangle())
    }

    private func coverHeight(_ width: CGFloat) -> CGFloat {
        // Integral pixels keep row rounding from accumulating far down the library.
        (width / 0.77 * displayScale).rounded() / displayScale
    }

    #if os(macOS)
    private func magnification(in viewport: CGSize) -> some Gesture {
        let width = viewport.width
        return MagnifyGesture()
            .updating($magnifying) { _, active, _ in active = true }
            .onChanged { value in
                guard width > 0, !documents.isEmpty else { return }
                let start = pinch ?? beginPinch(at: value.startLocation, width: width)
                let next = start.initialFit.pinched(by: value.magnification, in: width)
                if pinch == nil || next.columns != start.columns {
                    var live = start
                    live.columns = next.columns
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        pinch = live
                        if next.columns != start.columns { restoreAnchor(live, fit: next, viewportHeight: viewport.height) }
                    }
                }
            }
            .onEnded { _ in
                guard let finished = pinch else { return }
                if finished.columns != finished.initialFit.columns {
                    wantedWidth = PDFContactSheetFit.wanted(forColumns: finished.columns, width: width)
                }
                pinch = nil
            }
    }

    private func tileHeight(_ fit: PDFContactSheetFit) -> CGFloat {
        coverHeight(fit.thumbnailWidth) + titleSpacing + measurements.titleHeight
    }

    private func beginPinch(at point: CGPoint, width: CGFloat) -> Pinch {
        let fit = PDFContactSheetFit(width: width, wanted: wantedWidth)
        let height = tileHeight(fit)
        let y = point.y - measurements.gridOrigin.y
        let columnStride = max(1, (width - 2 * inset + spacing) / CGFloat(fit.columns))
        let column = min(fit.columns - 1, max(0, Int(floor((point.x - measurements.gridOrigin.x + spacing / 2) / columnStride))))
        let row = max(0, Int(floor((y + spacing / 2) / (height + spacing))))
        let index = min(documents.count - 1, row * fit.columns + column)
        let tileTop = CGFloat(index / fit.columns) * (height + spacing)
        return Pinch(initialFit: fit, documentID: documents[index].id,
                     fractionDownTile: min(1, max(0, (y - tileTop) / height)), viewportY: point.y, columns: fit.columns)
    }

    private func restoreAnchor(_ pinch: Pinch, fit: PDFContactSheetFit, viewportHeight: CGFloat) {
        // Align the document in its new row. An absolute offset can briefly scroll the
        // outgoing grid to a different document before SwiftUI installs the new columns.
        let height = tileHeight(fit)
        let remaining = viewportHeight - height
        let alignment = abs(remaining) > 1 ? (pinch.viewportY - pinch.fractionDownTile * height) / remaining : 0.5
        position.scrollTo(id: pinch.documentID, anchor: UnitPoint(x: 0.5, y: alignment))
    }
    #endif
}
