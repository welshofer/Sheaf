import SwiftUI
import Observation
import PDFKit
import QuickLookThumbnailing
import SheafCore
#if os(iOS)
import UIKit
#endif
#if DEBUG
import OSLog

/// Opt-in local diagnostics. Call sites record presentation state, never document content.
enum ReaderTransitionDiagnostics {
    private static let enabled = ProcessInfo.processInfo.environment["GATHER_READER_DIAGNOSTICS"] == "1"
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Sheaf", category: "ReaderTransition")

    static func record(_ state: @autoclosure () -> String) {
        guard enabled else { return }
        let message = state()
        logger.notice("\(message, privacy: .public)")
    }
}
#endif

struct DocumentThumbnail: View {
    let url: URL
    let kind: DocumentKind
    var size = CGSize(width: 120, height: 160)
    @State private var image: Image?
    @Environment(\.scenePhase) private var scenePhase

    private struct Request: Hashable {
        let url: URL
        let background: Bool
    }

    var body: some View {
        ZStack {
            if let image { image.resizable().scaledToFit().padding(3) }
            else { Image(systemName: kind.symbol).font(.title2).foregroundStyle(.secondary) }
        }
        .accessibilityHidden(true)
        .task(id: Request(url: url, background: scenePhase == .background)) {
            image = nil
            guard scenePhase != .background else { return }
            guard kind == .pdf || kind == .image || kind == .video else { return }
            do {
                // Avoid starting provider work for rows swept past during fast scrolling.
                try await Task.sleep(for: .milliseconds(120))
                let thumbnail = try await DocumentThumbnailRequest(url: url, size: size).image()
                try Task.checkCancellation()
                image = Image(decorative: thumbnail, scale: 2)
            } catch is CancellationError {
                // A cancelled old request must not overwrite a newer row's image.
            } catch {
                if !Task.isCancelled { image = nil }
            }
        }
        .onDisappear { image = nil }
    }
}

/// Quick Look work has its own lifetime; cancelling a Swift task alone does not cancel its request.
@MainActor
private final class DocumentThumbnailRequest {
    private let request: QLThumbnailGenerator.Request

    init(url: URL, size: CGSize) {
        request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: 2, representationTypes: .thumbnail)
    }

    func image() async throws -> CGImage {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            try Task.checkCancellation()
            return representation.cgImage
        } onCancel: {
            Task { @MainActor in QLThumbnailGenerator.shared.cancel(self.request) }
        }
    }
}

struct PDFPreview: View {
    let url: URL
    let pageNumber: Int?
    @Binding var savedPage: Int?
    @Binding var contactSheetPage: Int?
    let workBudget: BackgroundWorkBudget
    let passage: PDFSearchPassage?
    let passageJump: UUID?
    @Binding var consumedPassageJump: UUID?
    let externalPageRequest: UUID?
    let documentControls: ReaderDocumentControls
    let findInDocument: () -> Void
    let finding: Bool
    let keepingMatch: Bool
    @Binding var findOrigin: PDFReaderController.FindPosition?
    let rememberPage: (_ page: Int, _ pageCount: Int) -> Void
    var readingHistoryIdentity: String? = nil
    /// Sheaf resumes only when explicitly asked through Continue Reading.
    /// Its normal opens never use the legacy URL-based history.
    var resumesFromHistory = true
    @State private var reader: PDFReaderController?
    @State private var resumePage: Int?
    /// USE-2: where the released reader was on that page, and at what scale, for the next reader
    /// of this PDF. It is taken from the reader with `resumePage`, and dropped when another page
    /// replaces that one.
    @State private var resumePlace: PDFReaderController.Place?
    /// FUNC-1: the note that Sheaf does not fill in forms was closed. Kept here, so that a reader
    /// made again for this PDF, as after the background, does not say it again.
    @State private var formNoteClosed = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            if let reader {
                PDFReaderContent(url: url, pageNumber: resumePage ?? pageNumber, passage: passage,
                                 passageJump: passageJump, consumedPassageJump: $consumedPassageJump,
                                 externalPageRequest: externalPageRequest, documentControls: documentControls, findInDocument: findInDocument,
                                 reader: reader, contactSheetPage: $contactSheetPage, formNoteClosed: $formNoteClosed)
            }
            else { ProgressView("Opening PDF…").frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task(id: scenePhase == .background) {
            #if DEBUG
            ReaderTransitionDiagnostics.record("reader task phase=\(scenePhase) hasReader=\(reader != nil)")
            #endif
            if scenePhase == .background {
                suspendReader()
            } else if reader == nil {
                resumePage = resumePage ?? savedPage ?? pageNumber ?? historyPage
                reader = PDFReaderController(workBudget: workBudget)
                if let resumePlace, resumePlace.url == url, resumePlace.page == resumePage {
                    reader?.resume(at: resumePlace)
                }
                #if DEBUG
                ReaderTransitionDiagnostics.record("reader created")
                #endif
                if workBudget.inputs.memoryPressure { reader?.pauseForMemoryPressure() }
            }
        }
        .onChange(of: finding) {
            if finding, let reader, reader.pageCount > 0 {
                findOrigin = reader.positionBeforeFind()
            }
        }
        .onChange(of: SheafReadingList.Progress(page: reader?.currentPage, finding: finding)) { before, now in
            if let reader, reader.pageCount > 0,
               let page = now.pageToRemember(after: before, keepingMatch: keepingMatch) {
                rememberPage(page, reader.pageCount)
            }
        }
        .onChange(of: reader?.currentPage) {
            if let reader, reader.pageCount > 0 {
                record(page: reader.currentPage)
                savedPage = reader.currentPage
            }
        }
        // REL-3: a PDF that can no longer be read keeps no pages in its reader, and a page
        // is remembered only while there are pages. Keep the page that was being read, so
        // Retry, and the reopening when Sheaf comes back to the front, start there and not
        // at the page this view began on.
        .onChange(of: reader?.pageWhenUnreadable) {
            if let page = reader?.pageWhenUnreadable { resumePage = page; resumePlace = reader?.currentPlace() }
        }
        .onChange(of: url) { resumePage = pageNumber ?? historyPage; resumePlace = nil }
        .onChange(of: pageNumber) { resumePage = nil; resumePlace = nil; savedPage = pageNumber }
        .onChange(of: externalPageRequest) { if externalPageRequest != nil { resumePage = nil; resumePlace = nil; savedPage = pageNumber } }
        .onReceive(NotificationCenter.default.publisher(for: .gatherMemoryPressure)) { _ in
            if let reader {
                reader.pauseForMemoryPressure()
                Task { await reader.thumbnails.clear() }
            }
        }
        .onDisappear { suspendReader() }
    }

    private func suspendReader() {
        #if DEBUG
        ReaderTransitionDiagnostics.record("reader suspended phase=\(scenePhase) hasReader=\(reader != nil)")
        #endif
        if let reader { PDFLifetimeDiagnostics.shared.retire(reader, kind: .controller) }
        // Disappearance can run before the scene-phase task. Remember the page
        // in both paths so releasing the reader never discards the reading position.
        if let reader, reader.pageCount > 0 {
            // USE-2: and the place on that page, which the page number alone does not say.
            resumePlace = reader.currentPlace()
            resumePage = reader.currentPage
            savedPage = reader.currentPage
            record(page: reader.currentPage)
        }
        if resumesFromHistory { PDFReadingHistory.shared.flush() }
        reader?.close(); reader = nil
    }

    private var historyPage: Int? {
        resumesFromHistory ? PDFReadingHistory.shared.page(for: url, identity: readingHistoryIdentity) : nil
    }

    private func record(page: Int) {
        if resumesFromHistory { PDFReadingHistory.shared.record(page: page, for: url, identity: readingHistoryIdentity) }
    }
}

private struct PDFReaderContent: View {
    let url: URL
    let pageNumber: Int?
    let passage: PDFSearchPassage?
    let passageJump: UUID?
    @Binding var consumedPassageJump: UUID?
    let externalPageRequest: UUID?
    let documentControls: ReaderDocumentControls
    let findInDocument: () -> Void
    @AppStorage("pdfReadingLayout") private var layout = PDFReadingLayout.continuous
    /// USE-3: the reading layout the contact sheet was chosen from, which a page chosen in the
    /// sheet opens in. Kept between launches as the layout is, since a PDF can open in the sheet.
    @AppStorage("pdfLayoutBeforeContactSheet") private var layoutBeforeContactSheet = PDFReadingLayout.continuous
    @AppStorage("pdfSeparateCover") private var separateCover = false
    @Environment(ReaderChrome.self) private var readerChrome: ReaderChrome?
    @AppStorage("pdfContactSheetThumbnailWidth") private var savedThumbnailWidth = 144.0
    /// The width the page thumbnails are laid out in, once it has been measured.
    @State private var contactSheetWidth: CGFloat = 0
    let reader: PDFReaderController
    @FocusState private var readerFocused: Bool
    @Binding var contactSheetPage: Int?
    @Binding var formNoteClosed: Bool
    @State private var touchControlsVisible = true
    @State private var scrubJumpID: UUID?
    @State private var pdfPassword = ""
    @State private var unlockingPDF = false
    /// Go to Page is asking for a number, and what has been typed for it.
    @State private var askingForPage = false
    @State private var pageEntry = ""
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    var body: some View {
        readerCanvas
        // Arrow and Page keys turn pages only while the reader itself is focused, so
        // the sidebar outline, search and find fields keep their own arrow handling.
        .focusable()
        .focusEffectDisabled()
        .focused($readerFocused)
        #if os(iOS)
        // iPad hardware keyboards have no Tab-to-focus habit; the reader takes focus
        // when it appears. On the Mac the sidebar keeps focus until the user clicks the reader.
        .onAppear { readerFocused = true }
        // A tap on the page puts the reader's controls away; the clock, battery, and
        // home indicator go with them, so only the page is on screen. They are back
        // whenever the controls are: on the next tap, with VoiceOver, in the page
        // thumbnails, and while a PDF is opening or could not be opened.
        .onChange(of: controlsVisible, initial: true) { readerChrome?.controlsHidden = !controlsVisible }
        .onDisappear { readerChrome?.controlsHidden = false }
        #endif
        .onKeyPress(.leftArrow) { turnPage(-1) }
        .onKeyPress(.rightArrow) { turnPage(1) }
        .onKeyPress(.pageUp) { turnPage(-1) }
        .onKeyPress(.pageDown) { turnPage(1) }
        // Space and Shift-Space turn pages as in every reader; Home and End reach the ends.
        .onKeyPress(.space, phases: .down) { press in turnPage(press.modifiers.contains(.shift) ? -1 : 1) }
        .onKeyPress(.home) { goToEnd(first: true) }
        .onKeyPress(.end) { goToEnd(first: false) }
        #if os(iOS)
        // Nothing to see: the page number for VoiceOver, which also turns the page with it.
        .overlay(alignment: .bottom) { if reader.pageCount > 0, controlsVisible { pageIndicator } }
        #endif
        .toolbar {
            #if os(macOS)
            macReaderToolbar
            #else
            touchReaderToolbar
            #endif
        }
        .task(id: url) { await openDocument() }
        .onDisappear { pdfPassword = "" }
        .alert("Go to Page", isPresented: $askingForPage) {
            TextField("Page number", text: $pageEntry)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            Button("Go") {
                if let page = PDFPageEntry.page(from: pageEntry, pageCount: reader.pageCount) { navigate(to: page) }
            }
            .disabled(PDFPageEntry.page(from: pageEntry, pageCount: reader.pageCount) == nil)
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This PDF has \(reader.pageCount.formatted()) \(reader.pageCount == 1 ? "page" : "pages").")
        }
        .onChange(of: passage) { applyPassage() }
        .onChange(of: passageJump) { applyPassage() }
        .onChange(of: layout) { before, _ in
            reader.workBudget?.pulsePDFInteraction()
            if layout == .contactSheet {
                contactSheetPage = reader.currentPage
                layoutBeforeContactSheet = before
            }
            reader.setLayout(layout, separateCover: separateCover)
        }
        .onChange(of: savedThumbnailWidth) { reader.workBudget?.pulsePDFInteraction() }
        .onChange(of: separateCover) { reader.setLayout(layout, separateCover: separateCover) }
        .onChange(of: pageNumber) { if let pageNumber { navigate(to: pageNumber) } }
        .onChange(of: externalPageRequest) { if externalPageRequest != nil, let pageNumber { navigate(to: pageNumber) } }
        #if DEBUG
        .onChange(of: controlsVisible, initial: true) {
            ReaderTransitionDiagnostics.record("reader controlsVisible=\(controlsVisible)")
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            ReaderTransitionDiagnostics.record("reader viewport=\(size.width)x\(size.height)")
        }
        #endif
        #if os(macOS)
        // The Mac reader has no page indicator on the page; the window says it under the title.
        .navigationSubtitle(reader.pageCount > 0 && !reader.memoryPaused ? pageLabel : "")
        // Sheaf's PDF menu builds Contents from this reader's outline.
        .focusedSceneValue(\.sheafReaderContents, SheafReaderContents(
            outline: reader.outline, goToPage: { navigate(to: $0) }, turnPage: { _ = turnPage($0) },
            currentPage: layout == .contactSheet ? (contactSheetPage ?? reader.currentPage) : reader.currentPage,
            pageCount: reader.pageCount, layout: $layout, separateCover: $separateCover, askForPage: askForPage,
            zoom: { reader.zoom($0) }, zoomToFit: { reader.zoomToFit() },
            canZoomIn: layout != .contactSheet && reader.canZoomIn, canZoomOut: layout != .contactSheet && reader.canZoomOut))
        #endif
    }

    private var readerCanvas: some View {
        VStack(spacing: 0) {
            if reader.memoryPaused {
                ContentUnavailableView {
                    Label("PDF preview paused", systemImage: "pause.circle")
                } description: {
                    Text(reader.resumesAutomatically
                         ? "Your device reported low memory. Reopening at your page in a moment."
                         : "Your device reported low memory. The PDF, your page, and the text read so far are kept.")
                } actions: {
                    Button("Resume PDF") {
                        reader.resumeAfterMemoryPressure()
                    }
                }
            } else if reader.requiresPassword {
                VStack(alignment: .leading, spacing: 16) {
                    Label("Unlock PDF", systemImage: "lock.doc").font(.title2)
                    Text("Enter the password to read this PDF for this session. The PDF stays locked in your folder; the password and the unlocked text are not saved or added to search.")
                        .foregroundStyle(.secondary)
                    SecureField("PDF password", text: $pdfPassword).textFieldStyle(.roundedBorder)
                        .onSubmit(unlockPDF).disabled(unlockingPDF)
                    if let error = reader.errorMessage { Text(error).foregroundStyle(.red) }
                    Button(unlockingPDF ? "Unlocking…" : "Unlock", action: unlockPDF)
                        .disabled(pdfPassword.isEmpty || unlockingPDF)
                        .frame(minHeight: 44)
                }.padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = reader.errorMessage {
                ContentUnavailableView {
                    Label("PDF unavailable", systemImage: "doc.badge.ellipsis")
                } description: {
                    Text(error)
                } actions: {
                    // The original is intact; offer the system viewer and a fresh parse
                    // instead of a dead end.
                    Button("Quick Look", action: documentControls.quickLook)
                        .disabled(!documentControls.canShare)
                        .accessibilityIdentifier("reader.error.quickLook")
                    Button("Retry") { Task { await openDocument() } }
                        .accessibilityIdentifier("reader.error.retry")
                }
            } else if reader.pageCount == 0 || (reader.preparingDocument && layout != .contactSheet) {
                ProgressView("Opening PDF…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if layout == .contactSheet {
                PDFContactSheet(url: url, pageCount: reader.pageCount, selectedPage: reader.currentPage,
                                thumbnailWidth: thumbnailWidth, shownThumbnailWidth: thumbnailFit?.thumbnailWidth ?? thumbnailWidth,
                                renderer: reader.thumbnails, workBudget: reader.workBudget,
                                scrollPage: $contactSheetPage, scrollRequestID: scrubJumpID, resize: { width in savedThumbnailWidth = width }) { page in
                    // USE-3: back to the layout the sheet was chosen from, never the sheet itself.
                    // This used to choose 1-up, which was then saved as the layout of every PDF.
                    layout = layoutBeforeContactSheet == .contactSheet ? .continuous : layoutBeforeContactSheet
                    reader.setLayout(layout, separateCover: separateCover)
                    reader.go(to: page)
                }
                // What the grid lays its tiles out in: its width less the safe area at its sides.
                #if os(macOS)
                // The Mac's grid fills this view; the sidebar is beside it, not over it.
                .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { contactSheetWidth = $0 }
                #else
                .onGeometryChange(for: CGFloat.self) {
                    ($0.size.width - $0.safeAreaInsets.leading - $0.safeAreaInsets.trailing).rounded()
                } action: { contactSheetWidth = $0 }
                #endif
            } else {
                NativePDFView(reader: reader, onPageTap: pageTapAction)
                    #if os(iOS)
                    // The page uses the full height, under the bar. It keeps the
                    // horizontal safe area.
                    .ignoresSafeArea(.container, edges: .vertical)
                    #endif
            }
        }
        // Over the page, so the page keeps its size when the note comes and goes.
        .overlay(alignment: .bottom) { if showsFormNote { formNote } }
    }

    /// FUNC-1: a PDF with a form shows its fields read-only, because Sheaf never writes the file
    /// and what was typed into them would be lost. Said when such a PDF is read, until it is
    /// closed; on iPhone and iPad it comes and goes with the reader's controls.
    private var showsFormNote: Bool {
        reader.hasFormFields && !formNoteClosed && layout != .contactSheet && controlsVisible && reader.pageCount > 0 &&
            !reader.preparingDocument && !reader.memoryPaused && !reader.requiresPassword && reader.errorMessage == nil
    }

    private var formNote: some View {
        HStack(alignment: .top, spacing: 10) {
            Label(formNoteText, systemImage: "pencil.slash")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Button("Close", systemImage: "xmark") { formNoteClosed = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Close")
                .accessibilityIdentifier("reader.formNote.close")
        }
        .padding(12)
        .frame(maxWidth: 520, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
        .padding(12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.formNote")
    }

    /// Where to fill the form in instead: the Mac's default PDF app, or another app the PDF is shared to.
    private var formNoteText: String {
        #if os(macOS)
        "This PDF has form fields. Sheaf shows forms but does not fill them in. To fill this one in, choose Open in Default PDF App."
        #else
        "This PDF has form fields. Sheaf shows forms but does not fill them in. To fill this one in, choose Share PDF and open it in another app."
        #endif
    }

    /// The initial open and the error screen's Retry share one path.
    private func openDocument() async {
        await reader.open(url, layout: layout, separateCover: separateCover)
        guard !Task.isCancelled else { return }
        if let pageNumber { reader.go(to: pageNumber) }
        applyPassage()
    }

    private func unlockPDF() {
        guard !unlockingPDF, !pdfPassword.isEmpty else { return }
        let password = pdfPassword; pdfPassword = ""; unlockingPDF = true
        Task {
            await reader.unlock(password: password)
            unlockingPDF = false
        }
    }

    private var availableLayouts: [PDFReadingLayout] {
        PDFReadingLayout.allCases
    }

    private var pageTapAction: (() -> Void)? {
        #if os(iOS)
        voiceOverEnabled ? nil : { touchControlsVisible.toggle() }
        #else
        nil
        #endif
    }

    private var controlsVisible: Bool {
        #if os(iOS)
        touchControlsVisible || voiceOverEnabled || layout == .contactSheet || reader.pageCount == 0 || reader.memoryPaused || reader.errorMessage != nil
        #else
        true
        #endif
    }

    private var pageLabel: String {
        let page = layout == .contactSheet ? (contactSheetPage ?? reader.currentPage) : reader.currentPage
        return "\(page) of \(reader.pageCount)"
    }

    /// The page being read and how many there are. With VoiceOver it also turns the page.
    private var pageIndicator: some View {
        let page = layout == .contactSheet ? (contactSheetPage ?? reader.currentPage) : reader.currentPage
        return Text("\(page) of \(reader.pageCount)")
            .font(.caption2).lineLimit(1)
            .foregroundStyle(.clear)
            .allowsHitTesting(false)
            .accessibilityIdentifier("reader.page.indicator")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: if page < reader.pageCount { navigate(to: page + 1) }
                case .decrement: if page > 1 { navigate(to: page - 1) }
                @unknown default: break
                }
            }
    }

    private func askForPage() {
        pageEntry = ""
        askingForPage = true
    }

    private func navigate(to page: Int) {
        reader.go(to: page)
        if layout == .contactSheet {
            contactSheetPage = reader.currentPage
            scrubJumpID = UUID()
        }
    }

    #if os(macOS)
    /// The Mac reader has only layout selection and native sharing chrome.
    /// The picker changes the existing reader without replacing its identity.
    @ToolbarContentBuilder private var macReaderToolbar: some ToolbarContent {
        if layout == .contactSheet {
            ToolbarItem(id: "pdf.thumbnailSize", placement: .primaryAction) { thumbnailSizeControls }
        }
        ToolbarItem(id: "pdf.layout", placement: .primaryAction) {
            Picker("PDF layout", selection: layoutSelection) {
                ForEach(PDFReadingLayout.allCases) { mode in
                    Label(mode.title, systemImage: mode.symbol)
                        .labelStyle(.iconOnly)
                        .help(mode.title)
                        .accessibilityLabel(mode.title)
                        .tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .labelStyle(.iconOnly)
            .frame(width: 164)
            .accessibilityLabel("PDF layout")
            .accessibilityValue(layout.title)
            .accessibilityIdentifier("reader.layout")
        }
        ToolbarItem(id: "pdf.share", placement: .primaryAction) {
            ShareLink(item: url) {
                Label("Share PDF", systemImage: "square.and.arrow.up")
            }
            .disabled(!documentControls.canShare)
            .help("Share PDF")
            .accessibilityLabel("Share PDF")
            .accessibilityIdentifier("reader.share")
        }
    }
    #endif

    private var layoutSelection: Binding<PDFReadingLayout> {
        $layout
    }

    #if os(iOS)
    /// The reader's controls are the navigation bar's: the layouts in the middle, and the
    /// rest in one menu at the trailing edge. The thumbnail sizes join them while the grid
    /// shows, in the bottom bar where the top one has no room for them.
    @ToolbarContentBuilder private var touchReaderToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) { layoutControl }
        if layout == .contactSheet, reader.pageCount > 0 {
            ToolbarItem(placement: horizontalSizeClass == .compact ? .bottomBar : .primaryAction) { thumbnailSizeControls }
        }
        ToolbarItem(placement: .primaryAction) { readerOptions }
    }
    #endif

    /// The four ways to show a PDF in one control: one page, continuous, two pages, grid.
    private var layoutControl: some View {
        Picker("PDF layout", selection: layoutSelection) {
            ForEach(availableLayouts) { mode in
                Image(systemName: mode.symbol).accessibilityLabel(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 184)
        .accessibilityLabel("PDF layout")
        .accessibilityIdentifier("reader.layout")
    }

    private var readerOptions: some View {
        Menu {
            readerOptionsContent
        } label: {
            Label("Reader options", systemImage: documentControls.needsAttention ? "exclamationmark.circle" : "ellipsis")
        }
        .accessibilityLabel(documentControls.needsAttention ? "Reader options, needs attention" : "Reader options")
        .accessibilityIdentifier("reader.options")
        .help("Reader options")
    }

    @ViewBuilder private var readerOptionsContent: some View {
            Button("Find in document", systemImage: "magnifyingglass", action: findInDocument)
                .keyboardShortcut("f", modifiers: .command)
                .accessibilityIdentifier("reader.find.open")
            if !reader.outline.isEmpty {
                Menu("Contents", systemImage: "list.bullet.indent") {
                    ForEach(reader.outline) { entry in
                        Button(entry.indentedTitle) { navigate(to: entry.pageNumber) }
                    }
                }
                .accessibilityIdentifier("reader.contents")
            }
            // The page being read is said here: the page itself carries no number a sighted reader can see.
            Button(reader.pageCount > 0 ? "Go to page… (\(pageLabel))" : "Go to page…", systemImage: "arrow.right.to.line", action: askForPage)
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled(reader.pageCount < 2)
                .accessibilityIdentifier("reader.goToPage")
            Divider()
            documentControls.viewOptions
            Divider()
            if passage != nil {
                Text(reader.passageIsHighlighted ? "Matching embedded text is highlighted." :
                     documentControls.unhighlightedPassageNote)
                Divider()
            }
            documentControls.actions
            Divider()
            Toggle("Separate cover page", isOn: $separateCover)
    }

    private func applyPassage() {
        guard reader.pageCount > 0 else { return }
        let jump = passage != nil && passageJump != nil && passageJump != consumedPassageJump
        reader.setPassage(passage, navigate: jump)
        if jump {
            consumedPassageJump = passageJump
            if layout == .contactSheet {
                contactSheetPage = reader.currentPage
                scrubJumpID = UUID()
            }
        }
    }

    private static let defaultThumbnailWidth = 144.0

    /// How many thumbnails go across the grid and how wide each is, once the grid has a
    /// width. A row is always filled, and a wide view never shows fewer than three across.
    private var thumbnailFit: PDFContactSheetFit? {
        contactSheetWidth > 0 ? PDFContactSheetFit(width: Double(contactSheetWidth), wanted: savedThumbnailWidth) : nil
    }

    /// The width asked of the grid, which fits its own width to it.
    private var thumbnailWidth: Double { max(1, savedThumbnailWidth) }

    private func setThumbnailColumns(_ columns: Int) {
        guard contactSheetWidth > 0 else { return }
        savedThumbnailWidth = PDFContactSheetFit.wanted(forColumns: columns, width: Double(contactSheetWidth))
    }

    private var showsUsualThumbnailSize: Bool {
        guard let thumbnailFit else { return true }
        return thumbnailFit == PDFContactSheetFit(width: Double(contactSheetWidth), wanted: Self.defaultThumbnailWidth)
    }

    /// Smaller, the usual size, and larger. Each press puts one more or one fewer across,
    /// from the smallest thumbnails up to three across (two in a narrow view).
    private var thumbnailSizeControls: some View {
        let columns = thumbnailFit?.columns ?? 0, width = Double(contactSheetWidth)
        return ControlGroup {
            Button("Smaller thumbnails", systemImage: "minus.magnifyingglass") { setThumbnailColumns(columns + 1) }
                .disabled(thumbnailFit == nil || columns >= PDFContactSheetFit.mostColumns(width: width))
                .help("Smaller thumbnails")
                .accessibilityIdentifier("reader.thumbnails.smaller")
            Button("Usual thumbnail size", systemImage: "1.magnifyingglass") { savedThumbnailWidth = Self.defaultThumbnailWidth }
                .disabled(showsUsualThumbnailSize)
                .help("Usual thumbnail size")
                .accessibilityIdentifier("reader.thumbnails.usual")
            Button("Larger thumbnails", systemImage: "plus.magnifyingglass") { setThumbnailColumns(columns - 1) }
                .disabled(thumbnailFit == nil || columns <= PDFContactSheetFit.fewestColumns(width: width))
                .help("Larger thumbnails")
                .accessibilityIdentifier("reader.thumbnails.larger")
        }
        .labelStyle(.iconOnly)
    }
    private func goToEnd(first: Bool) -> KeyPress.Result {
        guard reader.pageCount > 0, !reader.memoryPaused else { return .ignored }
        navigate(to: first ? 1 : reader.pageCount)
        return .handled
    }

    private func turnPage(_ delta: Int) -> KeyPress.Result {
        guard reader.pageCount > 0 else { return .ignored }
        if delta < 0 {
            guard layout == .contactSheet ? reader.currentPage > 1 : reader.canTurnPrevious else { return .ignored }
            if layout == .contactSheet { navigate(to: reader.currentPage - 1) } else { reader.previous() }
        } else {
            guard layout == .contactSheet ? reader.currentPage < reader.pageCount : reader.canTurnNext else { return .ignored }
            if layout == .contactSheet { navigate(to: reader.currentPage + 1) } else { reader.next() }
        }
        return .handled
    }


}

#if os(macOS)
private struct NativePDFView: NSViewRepresentable {
    let reader: PDFReaderController
    var onPageTap: (() -> Void)? = nil
    func makeNSView(context: Context) -> PDFView { reader.view }
    func updateNSView(_ view: PDFView, context: Context) { }
}
#else
private struct NativePDFView: UIViewRepresentable {
    let reader: PDFReaderController
    var onPageTap: (() -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator(reader: reader, onPageTap: onPageTap) }
    func makeUIView(context: Context) -> PDFView {
        let view = reader.view
        context.coordinator.attach(to: view)
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) { context.coordinator.onPageTap = onPageTap }
    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        coordinator.detach(from: view)
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var reader: PDFReaderController?
        private weak var pdfView: PDFView?
        private var swipes: [UISwipeGestureRecognizer] = []
        private var observedGestures: [UIGestureRecognizer] = []
        private var pageTap: UITapGestureRecognizer?
        var onPageTap: (() -> Void)?

        init(reader: PDFReaderController, onPageTap: (() -> Void)?) {
            self.reader = reader
            self.onPageTap = onPageTap
        }

        func attach(to view: PDFView) {
            pdfView = view
            observeScrolling(in: view)
            let tap = UITapGestureRecognizer(target: self, action: #selector(toggleControls))
            tap.delegate = self
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            view.addGestureRecognizer(tap)
            pageTap = tap
            for direction: UISwipeGestureRecognizer.Direction in [.left, .right] {
                let swipe = UISwipeGestureRecognizer(target: self, action: #selector(turnPage(_:)))
                swipe.direction = direction
                swipe.numberOfTouchesRequired = 1
                swipe.delegate = self
                swipe.cancelsTouchesInView = false
                swipe.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
                view.addGestureRecognizer(swipe)
                swipes.append(swipe)
            }
        }

        func detach(from view: PDFView) {
            for gesture in observedGestures { gesture.removeTarget(self, action: #selector(noteReading)) }
            observedGestures.removeAll()
            for swipe in swipes { view.removeGestureRecognizer(swipe) }
            swipes.removeAll()
            if let pageTap { view.removeGestureRecognizer(pageTap) }
            pageTap = nil
            onPageTap = nil
            pdfView = nil
        }

        private func observeScrolling(in view: UIView) {
            if let scroll = view as? UIScrollView {
                for gesture in [scroll.panGestureRecognizer, scroll.pinchGestureRecognizer].compactMap({ $0 }) {
                    gesture.addTarget(self, action: #selector(noteReading))
                    observedGestures.append(gesture)
                }
            }
            for child in view.subviews { observeScrolling(in: child) }
        }

        @objc private func noteReading() { reader?.workBudget?.pulsePDFInteraction() }

        private var canTurnPage: Bool {
            guard let view = pdfView,
                  view.displayMode == .singlePage || view.displayMode == .twoUp,
                  !view.isUsingPageViewController,
                  view.currentSelection?.string?.isEmpty != false,
                  let page = view.currentPage, let document = view.document else { return false }
            var pages = [page]
            if view.displayMode == .twoUp {
                let index = document.index(for: page)
                guard index < document.pageCount else { return false }
                let coverOffset = view.displaysAsBook ? 1 : 0
                if index >= coverOffset {
                    let first = coverOffset + ((index - coverOffset) / 2) * 2
                    // Include both pages, even if a zoomed-in spread currently
                    // shows only one. Swiping must not steal that page's pan.
                    pages = (first...min(first + 1, document.pageCount - 1)).compactMap { document.page(at: $0) }
                }
            }
            let frames = pages.map { view.convert($0.bounds(for: view.displayBox), from: $0) }
            return PDFPageTurnGeometry.fits(viewport: view.bounds, pageFrames: frames)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === pageTap {
                return onPageTap != nil && pdfView?.currentSelection?.string?.isEmpty != false
            }
            let allowed = canTurnPage
            #if DEBUG
            ReaderTransitionDiagnostics.record("pageSwipe begin allowed=\(allowed)")
            #endif
            return allowed
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard gestureRecognizer === pageTap else { return true }
            guard onPageTap != nil, let view = pdfView, view.currentSelection?.string?.isEmpty != false else { return false }
            var target = touch.view
            while let candidate = target, candidate !== view {
                if candidate is UIControl { return false }
                target = candidate.superview
            }
            let point = touch.location(in: view)
            if let page = view.page(for: point, nearest: false) {
                let pagePoint = view.convert(point, to: page)
                // Let PDFKit handle links, form widgets, and annotation selection.
                if page.annotations.contains(where: { $0.bounds.contains(pagePoint) }) { return false }
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === pageTap else { return false }
            if let tap = otherGestureRecognizer as? UITapGestureRecognizer { return tap.numberOfTapsRequired > 1 }
            return otherGestureRecognizer is UILongPressGestureRecognizer
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // Allow PDFKit's internal scroll view to observe a fitted-page swipe.
            // Zoomed pages and active text selections retain their normal gestures.
            if gestureRecognizer === pageTap {
                // This is an observer of page taps, never an owner of PDFKit's
                // touch stream. Page-turn swipes and PDFKit pans must not wait
                // for, or be prevented by, the chrome recognizer.
                // Explicit double-tap/long-press failure requirements above
                // still decide when a single tap is eligible to toggle chrome.
                return true
            }
            return canTurnPage && otherGestureRecognizer is UIPanGestureRecognizer
        }

        @objc private func toggleControls(_ tap: UITapGestureRecognizer) {
            guard tap.state == .ended else { return }
            onPageTap?()
        }

        @objc private func turnPage(_ swipe: UISwipeGestureRecognizer) {
            guard swipe.state == .ended, canTurnPage, let view = pdfView else { return }
            let advances = (swipe.direction == .left) != view.displaysRTL
            if advances { reader?.next() } else { reader?.previous() }
            #if DEBUG
            ReaderTransitionDiagnostics.record("pageSwipe completed advances=\(advances)")
            #endif
        }
    }
}
#endif

private struct PDFContactSheet: View {
    let url: URL
    let pageCount: Int
    let selectedPage: Int
    let thumbnailWidth: Double
    /// How wide a thumbnail is on screen, for the pixels to ask for.
    let shownThumbnailWidth: Double
    let renderer: PDFThumbnailRenderer
    let workBudget: BackgroundWorkBudget?
    @Binding var scrollPage: Int?
    let scrollRequestID: UUID?
    let resize: (Double) -> Void
    let select: (Int) -> Void
    @Environment(\.displayScale) private var displayScale
    /// Real page shapes, loaded once per document; tiles use the portrait fallback until then.
    @State private var pageAspectRatios: [Double] = []

    private var pixelDimension: Int {
        // Keep the committed resolution tier throughout a pinch. Reflow existing
        // pixels live; only request sharper thumbnails once the gesture finishes.
        // A thumbnail is drawn for a display of two pixels a point at most. At three, each
        // takes more than twice the memory and time for a page that is opened to be read.
        let requested = shownThumbnailWidth / 0.72 * min(displayScale, 2)
        return PDFThumbnailRenderer.contactSheetTiers.first { requested <= Double($0) } ?? PDFThumbnailSize.largestDimension
    }

    var body: some View {
        #if os(macOS)
        PDFContactSheetCollection(url: url, pageCount: pageCount, selectedPage: selectedPage,
                                  thumbnailWidth: thumbnailWidth, pixelDimension: pixelDimension,
                                  renderer: renderer, workBudget: workBudget, scrollRequestID: scrollRequestID,
                                  pageAspectRatios: pageAspectRatios, select: select)
            .background(.quaternary.opacity(0.3))
            .task(id: url) { await loadPageAspectRatios() }
        #else
        PDFContactSheetGrid(url: url, pageCount: pageCount, selectedPage: selectedPage,
                            thumbnailWidth: thumbnailWidth, pixelDimension: pixelDimension,
                            renderer: renderer, workBudget: workBudget, pageAspectRatios: pageAspectRatios,
                            scrollPage: $scrollPage, scrollRequestID: scrollRequestID, resize: resize, select: select)
            .background(.quaternary.opacity(0.3))
            .task(id: url) { await loadPageAspectRatios() }
        #endif
    }

    private func loadPageAspectRatios() async {
        pageAspectRatios = []
        let ratios = (try? await renderer.pageAspectRatios(url: url)) ?? []
        // A stale document or a cancelled read must not shape another PDF's tiles.
        guard !Task.isCancelled, ratios.count == pageCount else { return }
        pageAspectRatios = ratios
    }
}
