import Foundation
import Observation
import os
import PDFKit
#if os(iOS)
import UIKit
#endif
import SheafCore

enum PDFReadingLayout: String, CaseIterable, Identifiable {
    case singlePage, continuous, twoUp, contactSheet
    var id: String { rawValue }
    var title: String {
        switch self {
        case .singlePage: "1-up"
        case .continuous: "Continuous"
        case .twoUp: "2-up"
        case .contactSheet: "Contact sheet"
        }
    }
    var symbol: String {
        switch self {
        case .singlePage: "rectangle.portrait"
        case .continuous: "rectangle.portrait.on.rectangle.portrait"
        case .twoUp: "book"
        case .contactSheet: "square.grid.2x2"
        }
    }
}

/// PDFKit objects are UI-owned. Re-renders never reset the current page or scroll position.
@MainActor @Observable
final class PDFReaderController {
    @ObservationIgnored weak var workBudget: BackgroundWorkBudget?
    let thumbnails: PDFThumbnailRenderer
    // Native PDFKit reads may outlive the SwiftUI source wrapper.
    private(set) var currentPage = 1
    private(set) var pageCount = 0
    private(set) var errorMessage: String?
    /// REL-3: the page that was being read when this PDF, open until then, could no longer
    /// be read. Set with that message and cleared by the next open, so it is nil at every
    /// other time. The view remembers a page only while there are pages, and there are
    /// none while the reader says this, so the view keeps this page instead.
    private(set) var pageWhenUnreadable: Int?
    private(set) var requiresPassword = false
    private(set) var passageIsHighlighted = false
    private(set) var memoryPaused = false
    /// Embedded table of contents, read with the document off the main actor.
    /// Empty for PDFs without an outline and while only the contact sheet is open.
    private(set) var outline: [PDFOutlineEntry] = []
    /// FUNC-1: the PDF has a form with fields that could be filled in. Sheaf shows forms but
    /// does not fill them: those fields are read-only in the reader, and the view says so.
    /// Found as the document is read for a reading layout, so false while only the contact
    /// sheet has been open.
    private(set) var hasFormFields = false
    /// Pages looked through for form fields since this reader was made. Only a PDF whose
    /// catalog has a form is looked through.
    @ObservationIgnored private(set) var formPagesExamined = 0
    /// Whether the menu's Zoom In and Zoom Out would change anything now. Kept current as the scale changes.
    private(set) var canZoomIn = false
    private(set) var canZoomOut = false
    var hasNativeDocument: Bool { nativeView?.document != nil }
    // Read the existing view only: accessibility queries must not reopen a
    // released PDF. Native availability also handles a final two-page spread.
    var canTurnPrevious: Bool {
        currentPage > 1 && !memoryPaused && nativeView?.canGoToPreviousPage == true
    }
    var canTurnNext: Bool {
        currentPage < pageCount && !memoryPaused && nativeView?.canGoToNextPage == true
    }
    private var nativeView: PDFView?
    @ObservationIgnored private var preparedDocument: PDFDocument?
    @ObservationIgnored private var pageObserver: NSObjectProtocol?
    @ObservationIgnored private var interactionObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var url: URL?
    @ObservationIgnored private var layout = PDFReadingLayout.continuous
    @ObservationIgnored private var separateCover = false
    @ObservationIgnored private var passage: PDFSearchPassage?
    @ObservationIgnored private var pendingPassageScroll = false
    @ObservationIgnored private var operation = UUID()
    @ObservationIgnored private var password: String?
    /// A page asked for while no pages are known, such as the reading position
    /// requested while the password prompt is up. Shown once the PDF opens.
    @ObservationIgnored private var pendingPage: Int?
    /// The page a new PDFView was created at, until its first layout with a real
    /// size. SwiftUI creates the view before giving it a size; on iPhone in
    /// Continuous, PDFKit cannot scroll there yet and reports page 1 after that
    /// layout. Until then its reports are ignored, and the page is sent again.
    @ObservationIgnored private var awaitingFirstFit: Int?
    /// A match was asked for before that first layout. A view with no size ignores
    /// the scroll, so it is made when the start page is sent again.
    @ObservationIgnored private var scrollsToPassageAfterFit = false
    /// The reader's page while the view is changing size, and the wait for the size to settle.
    @ObservationIgnored private var resizeHold: Int?
    @ObservationIgnored private var resizeSettle: Task<Void, Never>?
    @ObservationIgnored private let pageCountOverride: (@Sendable (URL) async throws -> Int)?

    init(workBudget: BackgroundWorkBudget,
         pageCountOverride: (@Sendable (URL) async throws -> Int)? = nil) {
        self.workBudget = workBudget
        self.pageCountOverride = pageCountOverride
        thumbnails = PDFThumbnailRenderer()
    }

    var view: PDFView {
        // A disappearing representable must not reopen PDFKit after pressure.
        guard !memoryPaused, pageCount > 0, !requiresPassword else { return PDFView() }
        if let nativeView { return nativeView }
        let result = FittedPDFView()
        result.autoScales = true; result.displayBox = .cropBox
        nativeView = result
        // Observer removal stops new notifications. Already queued callbacks
        // must still belong to this view, even within the same PDF session.
        let interactingReader: @MainActor @Sendable () -> PDFReaderController? = { [weak self, weak result] in
            guard let self, let result, nativeView === result else { return nil }
            workBudget?.pulsePDFInteraction()
            return self
        }
        pageObserver = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: result, queue: .main) { _ in
            ReaderSignposts.signposter.emitEvent("PDF page changed")
            Task { @MainActor in
                guard let reader = interactingReader() else { return }
                reader.updateCurrentPage()
                // Pages differ in size, so the scale that fits one differs too.
                (reader.nativeView as? FittedPDFView)?.limitZoomOut()
            }
        }
        if let preparedDocument {
            result.document = preparedDocument
            self.preparedDocument = nil
        } else if let url {
            // Resuming after memory pressure or leaving the contact sheet has no
            // prepared document. This read blocks the main actor; keep it visible.
            let read = ReaderSignposts.signposter.beginInterval("PDF document read on main")
            if let document = PDFDocument(url: url) {
                if document.isLocked, let password { _ = document.unlock(withPassword: password) }
                if !document.isLocked {
                    let form = Self.makeFieldsReadOnly(in: document)
                    formPagesExamined += form.pagesExamined
                    if hasFormFields != form.fillable { hasFormFields = form.fillable }
                    result.document = document
                }
            }
            ReaderSignposts.signposter.endInterval("PDF document read on main", read)
        }
        awaitingFirstFit = currentPage
        result.afterFit = { [weak self] in self?.restoreStartPage() }
        result.afterResize = { [weak self] in self?.restoreAfterResize() }
        result.beforeResize = { [weak self] in
            guard let self, self.layout == .continuous, self.awaitingFirstFit == nil, self.resizeHold == nil else { return }
            self.resizeHold = self.currentPage
        }
        configure(result)
        applyPassage(to: result)
        interactionObservers.append(NotificationCenter.default.addObserver(forName: .PDFViewScaleChanged, object: result, queue: .main) { _ in
            Task { @MainActor in interactingReader()?.noteZoom() }
        })
        #if os(macOS)
        func scrollView(in view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        if let clip = scrollView(in: result)?.contentView {
            clip.postsBoundsChangedNotifications = true
            interactionObservers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { _ in
                Task { @MainActor in _ = interactingReader() }
            })
        }
        #endif
        return result
    }

    func open(_ url: URL, layout: PDFReadingLayout, separateCover: Bool) async {
        guard self.url != url || pageCount == 0 else { return }
        if self.url != url { pendingPage = nil }
        // USE-2: a place is shown only for the PDF and in the layout it was taken in.
        if let startPlace, startPlace.url != url || startPlace.layout != layout { self.startPlace = nil }
        self.layout = layout; self.separateCover = separateCover
        await load(url, password: nil)
    }

    func unlock(password: String) async {
        guard requiresPassword, let url else { return }
        await load(url, password: password)
    }

    private func load(_ url: URL, password: String?) async {
        let previous = operation
        let id = UUID(); operation = id
        cancelPreparation()
        releaseNativeView()
        self.url = url; self.password = nil
        pageCount = 0; currentPage = 1; errorMessage = nil; requiresPassword = false; memoryPaused = false
        pageWhenUnreadable = nil
        outline = []
        hasFormFields = false
        // A pending open already supersedes the old reading session. Retire it
        // before debouncing so closing/cancelling this request cannot orphan it.
        await thumbnails.endSession(previous)
        ReaderSignposts.signposter.emitEvent("PDF open requested")
        var signpost: OSSignpostIntervalState?
        var measurement: PerformanceDiagnostics.Span?
        func finish(_ outcome: PerformanceDiagnostics.Outcome) {
            if let signpost { ReaderSignposts.signposter.endInterval("PDF open", signpost) }
            PerformanceDiagnostics.shared.end(measurement, outcome: outcome, items: pageCount)
            signpost = nil; measurement = nil
        }
        do {
            // Fast selection changes should not create transient PDFKit readers and analyzers.
            try await Task.sleep(for: Self.openDebounce)
            guard operation == id else { return }
            signpost = ReaderSignposts.signposter.beginInterval("PDF open")
            measurement = PerformanceDiagnostics.shared.begin(.pdfOpen)
            await thumbnails.beginSession(id, url: url, password: password)
            let count: Int
            if let pageCountOverride { count = try await pageCountOverride(url) }
            else { count = try await thumbnails.pageCount(url: url) }
            try Task.checkCancellation()
            guard operation == id else { finish(.cancelled); return }
            // Parse for PDFKit before publishing pageCount, which makes SwiftUI
            // request the native view. The view then attaches without a main-actor read.
            // The contact sheet never creates a native view; do not hold an unused document.
            let read = layout == .contactSheet ? nil : await Self.readDocument(url, password: password)
            formPagesExamined += read?.form.pagesExamined ?? 0
            try Task.checkCancellation()
            guard operation == id else { finish(.cancelled); return }
            // REL-4: the page-count hook stands in for real PDF bytes in checks, so a
            // missing PDFKit document is expected there and publishes the count as before.
            if layout != .contactSheet, read == nil, pageCountOverride == nil {
                // CoreGraphics counted pages PDFKit cannot parse. Say so instead of
                // publishing a count that mounts an empty PDFView with no message.
                self.password = password
                errorMessage = Self.unreadableMessage(for: url)
                finish(.failed)
                await thumbnails.endSession(id)
                return
            }
            preparedDocument = read?.document
            outline = read?.outline ?? []
            hasFormFields = read?.form.fillable ?? false
            if let pendingPage, count > 0 { currentPage = min(max(pendingPage, 1), count) }
            pendingPage = nil
            self.password = password; pageCount = count
            finish(.completed)
        } catch is CancellationError { finish(.cancelled); await thumbnails.endSession(id) }
        catch {
            finish(.failed)
            guard operation == id, !Task.isCancelled else { await thumbnails.endSession(id); return }
            if case PDFThumbnailRenderer.ThumbnailError.locked = error {
                requiresPassword = true
                errorMessage = password == nil ? nil : "That password did not unlock this PDF. Try again."
            } else if case PDFThumbnailRenderer.ThumbnailError.unreadable = error {
                // USE-4: Retry and a fresh open say what the open reader said.
                errorMessage = Self.unreadableMessage(for: url)
            } else { errorMessage = error.localizedDescription }
            await thumbnails.endSession(id)
        }
    }

    /// USE-4: what the reader says about a PDF it cannot show. With no file at `url`, the
    /// PDF was moved, renamed or removed after Sheaf last looked in the folder: it is not
    /// damaged, and it is not unchanged in the folder, so the sentence for a damaged file
    /// would be wrong twice. Permission can also be lost after the initial
    /// folder check, including when reopening a suspended reader.
    static func unreadableMessage(for url: URL) -> String {
        if PDFFolder.readAccessDenied(at: url) {
            return PDFFolder.FolderError.fileAccessDenied.localizedDescription
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return "This PDF is no longer where it was in your folder. It may have been moved, renamed, or removed. Your title, notes, tags, and collections are kept."
        }
        return PDFThumbnailRenderer.ThumbnailError.unreadable.localizedDescription
    }

    /// Mac and iPad selection can change rapidly with the keyboard; an iPhone
    /// opens a document from one tap, so waiting only delays the first page.
    private static var openDebounce: Duration {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? .zero : .milliseconds(150)
        #else
        .milliseconds(150)
        #endif
    }

    /// Off the main actor. The returned document is new and unshared, so it is
    /// safe to send to the main actor, where PDFKit owns it from then on. The
    /// outline is read in the same pass so no second parse is needed, and the
    /// form fields are made read-only before the view gets the document.
    @concurrent private static func readDocument(_ url: URL, password: String?) async -> sending ReadPDFDocument? {
        let read = ReaderSignposts.signposter.beginInterval("PDF document read")
        defer { ReaderSignposts.signposter.endInterval("PDF document read", read) }
        guard let document = PDFDocument(url: url) else { return nil }
        if document.isLocked, let password { _ = document.unlock(withPassword: password) }
        guard !document.isLocked else { return nil }
        let form = makeFieldsReadOnly(in: document)
        return ReadPDFDocument(document: document, outline: readOutline(of: document), form: form)
    }

    /// FUNC-1: PDFKit fills in a form as its fields are typed into, but only in the reader's
    /// copy of the document, and Sheaf never writes the file: what was typed would be lost
    /// without a word when that copy goes, at Contact sheet, a low-memory pause, the background
    /// or another PDF. So each field that holds a value is made read-only in the copy before the
    /// view gets it. The file is not changed. A push button holds no value, and PDFKit does
    /// nothing when a read-only one is clicked, so it keeps its action, such as going to a page.
    /// A PDF whose catalog has no form (/AcroForm) is not looked through page by page.
    nonisolated private static func makeFieldsReadOnly(in document: PDFDocument) -> ReadOnlyForm {
        guard let catalog = document.documentRef?.catalog else { return ReadOnlyForm() }
        var acroForm: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &acroForm) else { return ReadOnlyForm() }
        var form = ReadOnlyForm(pagesExamined: document.pageCount)
        for index in 0..<document.pageCount {
            // PDFKit names a widget's type without the slash of `PDFAnnotationSubtype.widget`.
            for field in document.page(at: index)?.annotations ?? [] where field.type == "Widget" {
                let kind = field.widgetFieldType
                if kind == .button, field.widgetControlType == .pushButtonControl { continue }
                // A signature, or a field that was read-only already, could not be filled in here.
                if !field.isReadOnly, kind == .text || kind == .choice || kind == .button { form.fillable = true }
                field.isReadOnly = true
            }
        }
        return form
    }

    /// Depth-first in document order. Bounded depth, children, and node counts
    /// keep malformed or cyclic outline trees from stalling the open. Headings
    /// without a destination in this document are skipped; their children keep
    /// their own depth. Never follows remote or URL actions.
    nonisolated private static func readOutline(of document: PDFDocument) -> [PDFOutlineEntry] {
        guard let root = document.outlineRoot else { return [] }
        let depthLimit = 6, entryLimit = 500, nodeLimit = 2_000
        struct Frame { let node: PDFOutline; let path: String; let depth: Int }
        func children(of node: PDFOutline, path: String, depth: Int) -> [Frame] {
            let count = min(node.numberOfChildren, entryLimit)
            guard count > 0 else { return [] }
            // Reversed so popping the stack visits siblings in document order.
            return (0..<count).reversed().compactMap { index in
                node.child(at: index).map {
                    Frame(node: $0, path: path.isEmpty ? String(index) : path + "." + String(index), depth: depth)
                }
            }
        }
        var stack = children(of: root, path: "", depth: 0)
        var entries: [PDFOutlineEntry] = []
        var examined = 0
        while let frame = stack.popLast(), entries.count < entryLimit, examined < nodeLimit {
            examined += 1
            let title = (frame.node.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, let page = frame.node.destination?.page, page.document === document {
                let index = document.index(for: page)
                if (0..<document.pageCount).contains(index) {
                    entries.append(PDFOutlineEntry(id: frame.path, title: String(title.prefix(200)),
                                                   depth: frame.depth, pageNumber: index + 1))
                }
            }
            if frame.depth + 1 < depthLimit {
                stack.append(contentsOf: children(of: frame.node, path: frame.path, depth: frame.depth + 1))
            }
        }
        return entries
    }

    func setLayout(_ layout: PDFReadingLayout, separateCover: Bool) {
        if layout != self.layout { startPlace = nil }
        self.layout = layout; self.separateCover = separateCover
        if layout == .contactSheet { pendingPassageScroll = false; cancelPreparation(); releaseNativeView() }
        else if let nativeView { configure(nativeView) }
        else { prepareDocumentIfNeeded() }
    }

    func pauseForMemoryPressure() {
        ReaderSignposts.signposter.emitEvent("PDF memory pause")
        updateCurrentPage()
        // USE-2: the view made again after the pause comes back to this place, not only to the page.
        startPlace = currentPlace()
        memoryPaused = true
        cancelPreparation()
        releaseNativeView()
        passageIsHighlighted = false; pendingPassageScroll = false
        // Releasing PDFKit returns most of the memory. After an isolated warning,
        // reopen at the same page without a tap; repeated warnings mean the
        // device is still under pressure, so wait for the reader's Resume button.
        let now = ContinuousClock.now
        recentMemoryPauses = recentMemoryPauses.filter { $0.duration(to: now) < Self.repeatedPressureWindow } + [now]
        autoResume?.cancel()
        resumesAutomatically = recentMemoryPauses.count < 2
        guard resumesAutomatically else { autoResume = nil; return }
        autoResume = Task { [weak self] in
            do { try await Task.sleep(for: Self.automaticResumeDelay) } catch { return }
            guard let self, self.memoryPaused else { return }
            self.resumeAfterMemoryPressure()
        }
    }

    // Recreate the native reader lazily at the retained page and layout. Never
    // persist a lower-quality backend in response to a transient memory warning.
    func resumeAfterMemoryPressure() {
        autoResume?.cancel(); autoResume = nil
        resumesAutomatically = false
        memoryPaused = false
        prepareDocumentIfNeeded()
    }

    /// True while a reading layout waits for an off-main document parse.
    /// The view shows "Opening PDF…" instead of creating PDFView meanwhile.
    private(set) var preparingDocument = false
    @ObservationIgnored private var prepareTask: Task<Void, Never>?

    /// Reopening after memory pressure or leaving the contact sheet would
    /// otherwise parse the document on the main actor inside `view`. A caller
    /// that requests `view` before this finishes still gets the synchronous read.
    private func prepareDocumentIfNeeded() {
        guard nativeView == nil, preparedDocument == nil, !preparingDocument, let url, pageCount > 0,
              !requiresPassword, !memoryPaused, layout != .contactSheet else { return }
        let id = operation, password = self.password
        preparingDocument = true
        prepareTask = Task { [weak self] in
            let read = await Self.readDocument(url, password: password)
            guard let self else { return }
            self.formPagesExamined += read?.form.pagesExamined ?? 0
            guard self.operation == id, !Task.isCancelled else { return }
            self.preparingDocument = false
            // REL-3: the PDF opened earlier and cannot be read now: removed, renamed, or
            // overwritten with something that is not a PDF. Say so, as a fresh open does,
            // instead of mounting an empty PDFView that still counts pages. With no pages,
            // Retry gets past the guard in `open`, and starts at the page being read. A
            // view that got its document from the read in `view` meanwhile is left alone.
            // The view starts its own Retry and reopening at `pageWhenUnreadable`.
            if read == nil, self.pageCountOverride == nil, self.nativeView?.document == nil {
                self.pendingPage = self.currentPage
                self.pageWhenUnreadable = self.currentPage
                self.errorMessage = Self.unreadableMessage(for: url)
                self.pageCount = 0
                return
            }
            if self.nativeView == nil, !self.memoryPaused, self.layout != .contactSheet {
                self.preparedDocument = read?.document
                if self.outline.isEmpty { self.outline = read?.outline ?? [] }
                let fillable = read?.form.fillable ?? false
                if self.hasFormFields != fillable { self.hasFormFields = fillable }
            }
        }
    }

    private func cancelPreparation() {
        prepareTask?.cancel(); prepareTask = nil
        preparingDocument = false
    }

    static let automaticResumeDelay: Duration = .seconds(2)
    static let repeatedPressureWindow: Duration = .seconds(30)
    /// True while a paused reader will reopen by itself.
    private(set) var resumesAutomatically = false
    @ObservationIgnored private var recentMemoryPauses: [ContinuousClock.Instant] = []
    @ObservationIgnored private var autoResume: Task<Void, Never>?

    /// Only valid for the reader that started Find. Do not retain a PDFPage
    /// or its document when the reader closes or releases it under pressure.
    struct FindPosition {
        let page: Int
        var restore: @MainActor () -> Bool = { false }
    }

    func positionBeforeFind() -> FindPosition {
        let number = currentPage
        guard let view = nativeView, let page = view.document?.page(at: number - 1), !view.bounds.isEmpty else {
            return FindPosition(page: number)
        }
        // PDFKit's currentDestination need not be the top of the viewport on
        // iOS. Use the same top edge that go(to: PDFDestination) will align.
        let top = CGPoint(x: view.bounds.minX, y: view.measuresFromTop ? view.bounds.minY : view.bounds.maxY)
        let point = view.convert(top, to: page)
        let scale = view.autoScales ? nil : view.scaleFactor
        let session = operation
        return FindPosition(page: number) { [weak self, weak view] in
            guard let self, let view, self.nativeView === view, self.operation == session,
                  let page = view.document?.page(at: number - 1) else { return false }
            if let scale, scale.isFinite, scale > 0 {
                view.autoScales = false
                view.scaleFactor = scale
            }
            self.currentPage = number
            if self.resizeHold != nil { self.resizeHold = number }
            view.go(to: PDFDestination(page: page, at: point))
            return true
        }
    }

    /// USE-2: where the reader is on its page, kept when the reader is released, as when Sheaf
    /// leaves the screen or the device is low on memory, for the reader that shows the PDF next:
    /// the page, the point of that page at the view's top-left corner, and the scale unless the
    /// page is fitted to the view. With the page alone, a page that was enlarged, or read lower
    /// down, came back at the fit with its top at the top of the view. It holds no PDFKit object,
    /// so the PDF's memory is still released.
    struct Place: Equatable {
        let url: URL
        let layout: PDFReadingLayout
        /// The reader's page, which the next reader starts at.
        let page: Int
        /// The page under the view's top-left corner. In Continuous it is the page before the
        /// reader's when the reader's page is the first page wholly in view and the lower part of
        /// the page before it shows above. PDFKit goes exactly to a point on its own page only.
        let cornerPage: Int
        /// The view's top-left corner in `cornerPage`'s own space, taken as `positionBeforeFind` takes it.
        let point: CGPoint
        /// Nil while the page is fitted to the view: a new view fits it again, at its own size.
        let scale: CGFloat?
    }

    /// USE-2: the place the view's first fit shows: the place of the reader this one replaces,
    /// or of the view a low-memory pause released. Dropped when another PDF, layout, page or
    /// match is asked for first.
    @ObservationIgnored private var startPlace: Place?

    /// USE-2: the place to come back to once this reader is released. While the reader has no
    /// view that has been fitted, the place it is to start at: it has not moved from there.
    func currentPlace() -> Place? {
        guard let url, pageCount > 0, layout != .contactSheet, !memoryPaused, awaitingFirstFit == nil,
              let view = nativeView, !view.bounds.isEmpty, let document = view.document,
              let page = document.page(at: currentPage - 1) else {
            return startPlace
        }
        let top = CGPoint(x: view.bounds.minX, y: view.measuresFromTop ? view.bounds.minY : view.bounds.maxY)
        let corner = view.page(for: top, nearest: true) ?? page
        return Place(url: url, layout: layout, page: currentPage, cornerPage: document.index(for: corner) + 1,
                     point: view.convert(top, to: corner), scale: view.autoScales ? nil : view.scaleFactor)
    }

    /// USE-2: the place of the reader this one replaces. The view's first fit shows it when this
    /// reader opens the same PDF in the same layout at the place's page.
    func resume(at place: Place) { startPlace = place }

    func setPassage(_ passage: PDFSearchPassage?, navigate: Bool) {
        self.passage = passage
        if passage == nil { pendingPassageScroll = false }
        if navigate, let passage {
            // USE-2: the match is shown, not the place the reader was to start at.
            startPlace = nil
            go(to: passage.cursor.page)
            pendingPassageScroll = layout != .contactSheet && !memoryPaused
        }
        if let nativeView { applyPassage(to: nativeView) }
        else { passageIsHighlighted = false }
    }

    private func applyPassage(to view: PDFView) {
        defer { pendingPassageScroll = false }
        guard let passage, let document = view.document,
              let selection = PDFPassageHighlight.selection(for: passage, in: document) else {
            view.highlightedSelections = nil; passageIsHighlighted = false
            scrollsToPassageAfterFit = false
            return
        }
        view.highlightedSelections = [selection]
        passageIsHighlighted = true
        guard pendingPassageScroll else { return }
        if awaitingFirstFit != nil { scrollsToPassageAfterFit = true }
        else if layout == .continuous, let page = document.page(at: passage.cursor.page - 1) {
            // `go(to: selection)` puts the match at the view's top edge, which is under the
            // bar, and a match low on its page then makes the next page the reader's.
            view.go(to: shownDestination(for: selection, on: page, number: passage.cursor.page, in: view))
        } else { view.go(to: selection) }
    }

    /// Where the first fit scrolls so that the match on the start page is in view: the
    /// match about a third of the view's height below the view's top. The view never
    /// starts above the page's top, and the page keeps at least two thirds of the view,
    /// so PDFKit, which reports the page under the view's middle, still reports this
    /// one. Plain `go(to: selection)` puts the match at the top edge, and a match low on
    /// its page then turns the reader to the next page. Nil when the page already shows
    /// its match from its top: a page that fits the view, or a match near the top.
    private func passageDestination(on page: PDFPage, number: Int, in view: PDFView) -> PDFDestination? {
        guard layout == .continuous, let passage, passage.cursor.page == number, let document = view.document,
              let selection = PDFPassageHighlight.selection(for: passage, in: document) else { return nil }
        // Measured in the view, so a rotated page needs no arithmetic of its own.
        let pageFrame = view.convert(page.bounds(for: view.displayBox), from: page)
        let match = view.convert(selection.bounds(for: page), from: page)
        let height = view.bounds.height
        guard pageFrame.height > height else { return nil }
        let fromTop = view.measuresFromTop
        let matchTop = fromTop ? match.minY - pageFrame.minY : pageFrame.maxY - match.maxY
        // The match is in view with the page at the view's top: the page starts there.
        guard matchTop + match.height > height - 60 else { return nil }
        let offset = min(matchTop - height / 3, pageFrame.height - height * 2 / 3)
        guard offset.isFinite, offset > 0 else { return nil }
        let top = CGPoint(x: pageFrame.minX, y: fromTop ? pageFrame.minY + offset : pageFrame.maxY - offset)
        return PDFDestination(page: page, at: view.convert(top, to: page))
    }

    /// Where a reader already on screen in Continuous scrolls to show a match: the page
    /// from its top when the match is then in view and clear of the bar; a little of the
    /// page before it when the match is at the page's very top; and otherwise as
    /// `passageDestination` puts it.
    private func shownDestination(for selection: PDFSelection, on page: PDFPage, number: Int, in view: PDFView) -> PDFDestination {
        let pageFrame = view.convert(page.bounds(for: view.displayBox), from: page)
        let match = view.convert(selection.bounds(for: page), from: page)
        let fromTop = view.measuresFromTop
        let matchTop = fromTop ? match.minY - pageFrame.minY : pageFrame.maxY - match.maxY
        /// Room for the bar over the top of the view, and for the edge at its bottom.
        let underBar: CGFloat = 110, atBottom: CGFloat = 60
        func destination(_ offset: CGFloat) -> PDFDestination {
            let top = CGPoint(x: pageFrame.minX, y: fromTop ? pageFrame.minY + offset : pageFrame.maxY - offset)
            return PDFDestination(page: page, at: view.convert(top, to: page))
        }
        if matchTop < underBar { return number > 1 ? destination(matchTop - underBar) : destination(0) }
        if matchTop + match.height <= view.bounds.height - atBottom { return destination(0) }
        return passageDestination(on: page, number: number, in: view) ?? destination(0)
    }

    private func configure(_ view: PDFView) {
        #if os(iOS)
        // Use PDFKit for page rendering/zoom and our fitted-page swipe handler
        // for discrete navigation. Keep page turns independent of the nested
        // UIPageViewController's scrolling and bounce configuration.
        if view.isUsingPageViewController {
            view.usePageViewController(false, withViewOptions: nil)
        }
        #endif
        view.displaysAsBook = separateCover && layout == .twoUp
        view.displayDirection = layout == .continuous ? .vertical : .horizontal
        switch layout {
        case .singlePage, .contactSheet: view.displayMode = .singlePage
        case .continuous: view.displayMode = .singlePageContinuous
        case .twoUp: view.displayMode = .twoUp
        }
        view.autoScales = true
        if let page = view.document?.page(at: currentPage - 1) { view.go(to: page) }
        // A page or a spread can be enlarged, never made smaller than it fits.
        // Continuous can still be zoomed out to see more pages at once.
        (view as? FittedPDFView)?.keepsAtLeastFit = layout == .singlePage || layout == .twoUp
        (view as? FittedPDFView)?.requestFit()
        noteZoom()
    }

    // MARK: Zoom from the menu

    /// The scale one step of Zoom In or Zoom Out would give, or nil when there is none.
    private func zoomedScale(_ change: PDFZoomStep.Change) -> CGFloat? {
        guard !memoryPaused, layout != .contactSheet, let view = nativeView, view.document != nil else { return nil }
        // In the one-page and two-page layouts the smallest scale is the fit.
        let maximum = view.maxScaleFactor > 0 ? view.maxScaleFactor : 10
        return PDFZoomStep.scale(from: Double(view.scaleFactor), change: change,
                                 minimum: Double(view.minScaleFactor), maximum: Double(maximum)).map { CGFloat($0) }
    }

    private func noteZoom() {
        let larger = zoomedScale(.larger) != nil, smaller = zoomedScale(.smaller) != nil
        if canZoomIn != larger { canZoomIn = larger }
        if canZoomOut != smaller { canZoomOut = smaller }
    }

    /// One step larger or smaller, as the menu's Zoom In and Zoom Out ask.
    func zoom(_ change: PDFZoomStep.Change) {
        guard let view = nativeView, let scale = zoomedScale(change) else { return }
        workBudget?.pulsePDFInteraction()
        view.autoScales = false
        view.scaleFactor = scale
        // Back at the fit, the page follows the view's size again.
        (view as? FittedPDFView)?.limitZoomOut()
        noteZoom()
    }

    /// Shows the page, or the spread, at the size that fits the view.
    func zoomToFit() {
        guard !memoryPaused, layout != .contactSheet, let view = nativeView, view.document != nil else { return }
        let fitted = view.scaleFactorForSizeToFit
        guard fitted.isFinite, fitted > 0 else { return }
        view.scaleFactor = fitted
        view.autoScales = true
        (view as? FittedPDFView)?.limitZoomOut()
        noteZoom()
    }

    func go(to number: Int) {
        guard pageCount > 0 else {
            // A locked or still-opening PDF has no pages yet; keep the request
            // so unlocking it starts at this page instead of page 1.
            if url != nil {
                pendingPage = number
                if startPlace?.page != number { startPlace = nil }
            }
            return
        }
        #if os(iOS)
        let refit = fittedTouchBookSpread
        #endif
        let clamped = min(max(number, 1), pageCount)
        // USE-2: another page asked for replaces the place the reader was to start at.
        if startPlace?.page != clamped { startPlace = nil }
        currentPage = clamped
        // A page asked for while the view is changing size is the page to come back to.
        if resizeHold != nil { resizeHold = clamped }
        // A page asked for before the first fit replaces the page to start at.
        if awaitingFirstFit != nil { awaitingFirstFit = clamped }
        if layout != .contactSheet, let page = nativeView?.document?.page(at: clamped - 1) { nativeView?.go(to: page) }
        #if os(iOS)
        if refit { (nativeView as? FittedPDFView)?.requestFit() }
        #endif
    }
    func previous() {
        // PDFKit turns from its own page, which in Continuous is not always the reader's.
        if layout == .continuous { turnContinuous(by: -1); return }
        #if os(iOS)
        let refit = nativeView?.canGoToPreviousPage == true && fittedTouchBookSpread
        #endif
        nativeView?.goToPreviousPage(nil); updateCurrentPage()
        #if os(iOS)
        if refit { (nativeView as? FittedPDFView)?.requestFit() }
        #endif
    }
    func next() {
        if layout == .continuous { turnContinuous(by: 1); return }
        #if os(iOS)
        let refit = nativeView?.canGoToNextPage == true && fittedTouchBookSpread
        #endif
        nativeView?.goToNextPage(nil); updateCurrentPage()
        #if os(iOS)
        if refit { (nativeView as? FittedPDFView)?.requestFit() }
        #endif
    }

    /// Next page and Previous page in Continuous: one page from the reader's page. As
    /// with PDFKit's own turns, nothing happens without a PDF view or past either end.
    private func turnContinuous(by step: Int) {
        let number = currentPage + step
        guard nativeView != nil, number >= 1, number <= pageCount else { return }
        go(to: number)
    }

    #if os(iOS)
    private var fittedTouchBookSpread: Bool {
        guard let view = nativeView, view.displayMode == .twoUp, view.displaysAsBook,
              let document = view.document, let page = view.currentPage else { return false }
        let index = document.index(for: page)
        guard index < document.pageCount else { return false }
        // PDFKit may report either member as current. Include its full spread
        // when deciding whether navigation should preserve Fit or a user's zoom.
        let first = index == 0 ? 0 : 1 + ((index - 1) / 2) * 2
        let last = index == 0 ? 0 : min(first + 1, document.pageCount - 1)
        let frames = (first...last).compactMap { document.page(at: $0) }.map {
            view.convert($0.bounds(for: view.displayBox), from: $0)
        }
        // A lone cover and a pair need different scales. PDFKit can retain the
        // cover's scale after a page turn, even with autoScales enabled.
        return PDFPageTurnGeometry.fits(viewport: view.bounds, pageFrames: frames)
    }
    #endif

    /// In Continuous, PDFKit's page is the one under the middle of the view. When a page
    /// is shorter than half the view, that is the page after the one at the top, and
    /// saving it moved the reading position a page on at every reopening. The reader's
    /// page there is the first page wholly in view, which is where `go(to:)` puts a
    /// page. PDFKit's page is the reader's when no page is wholly in view, such as a page
    /// taller than the view, and in the other layouts.
    private func updateCurrentPage() {
        // Before the first fit PDFKit's page is not where the reader will be.
        guard awaitingFirstFit == nil else { return }
        guard let view = nativeView, let document = view.document else { return }
        // While the view is changing size PDFKit moves its pages, and the page it reports
        // is not one the reader was turned to. `restoreAfterResize` goes back to the reader's.
        if (view as? FittedPDFView)?.isChangingSize == true || resizeHold != nil { return }
        var number = view.currentPage.map { document.index(for: $0) + 1 }
        if layout == .continuous {
            let whole = view.visiblePages.filter {
                PDFPageTurnGeometry.fits(viewport: view.bounds,
                                         pageFrames: [view.convert($0.bounds(for: view.displayBox), from: $0)])
            }.map { document.index(for: $0) + 1 }
            // The last pages cannot reach the top of the view. One of them that was asked
            // for, by number or with Next page, stays the reader's page while it is in view.
            if whole.contains(currentPage), whole.contains(document.pageCount) { return }
            if let first = whole.min() { number = first }
        }
        guard let number, number >= 1, number <= pageCount, currentPage != number else { return }
        currentPage = number
    }
    /// On a change of size PDFKit scrolls its own page to the top of the view. In
    /// Continuous that can be a later page than the reader's, and PDFKit can say so a
    /// moment after the layout is done. The reader's page is held from the first layout at
    /// a new size until the size has stopped changing, and the view is sent back to it.
    private func restoreAfterResize() {
        guard layout == .continuous, awaitingFirstFit == nil else { return }
        let held = resizeHold ?? currentPage
        resizeHold = held
        if currentPage != held { currentPage = held }
        showHeldPage(held)
        resizeSettle?.cancel()
        resizeSettle = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            // A page turn or return from Find can replace the held page
            // while PDFKit is settling, without causing another resize.
            if self.layout == .continuous, let latest = self.resizeHold { self.showHeldPage(latest) }
            // One more turn of the run loop, for what PDFKit says about that scroll.
            await Task.yield()
            guard !Task.isCancelled else { return }
            self.resizeHold = nil
        }
    }

    /// Sends the view to the held page unless that page is already the first whole page in view.
    private func showHeldPage(_ number: Int) {
        guard let view = nativeView, let document = view.document, let page = document.page(at: number - 1) else { return }
        let whole = view.visiblePages.filter {
            PDFPageTurnGeometry.fits(viewport: view.bounds, pageFrames: [view.convert($0.bounds(for: view.displayBox), from: $0)])
        }.map { document.index(for: $0) + 1 }
        let shown = whole.min() ?? view.currentPage.map { document.index(for: $0) + 1 }
        if shown != number { view.go(to: page) }
    }
    /// The view now has a size, so PDFKit can scroll: send it to its page again, and
    /// to the match on that page when one was asked for before the view had a size, or
    /// to the place on that page the reader is to start at.
    private func restoreStartPage() {
        guard let start = awaitingFirstFit else { return }
        awaitingFirstFit = nil
        let toPassage = scrollsToPassageAfterFit
        scrollsToPassageAfterFit = false
        let place = startPlace
        startPlace = nil
        guard let view = nativeView, let page = view.document?.page(at: start - 1) else { return }
        if toPassage, let destination = passageDestination(on: page, number: start, in: view) {
            view.go(to: destination)
        } else if let place, place.url == url, place.layout == layout, place.page == start,
                  let corner = view.document?.page(at: place.cornerPage - 1), let fitted = view as? FittedPDFView {
            // USE-2: at the place's scale, with its point at the view's top-left corner. In a view of
            // another size the zoom limits keep the scale within what this view allows: never below
            // the fit in 1-up and 2-up, where a scale that small shows the page at the fit again.
            fitted.show(place.point, of: corner, at: place.scale.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
        } else { view.go(to: page) }
    }
    private func releaseNativeView() {
        if let pageObserver { NotificationCenter.default.removeObserver(pageObserver) }
        pageObserver = nil
        for observer in interactionObservers { NotificationCenter.default.removeObserver(observer) }
        interactionObservers.removeAll()
        resizeSettle?.cancel()
        resizeSettle = nil
        resizeHold = nil
        if canZoomIn { canZoomIn = false }
        if canZoomOut { canZoomOut = false }
        awaitingFirstFit = nil
        scrollsToPassageAfterFit = false
        (nativeView as? FittedPDFView)?.afterFit = nil
        (nativeView as? FittedPDFView)?.beforeResize = nil
        (nativeView as? FittedPDFView)?.afterResize = nil
        if let nativeView {
            PDFLifetimeDiagnostics.shared.retire(nativeView, kind: .view)
            if let document = nativeView.document { PDFLifetimeDiagnostics.shared.retire(document, kind: .document) }
        }
        nativeView?.highlightedSelections = nil
        nativeView?.document = nil
        nativeView = nil
        preparedDocument = nil
    }
    @discardableResult func close() -> Task<Void, Never> {
        let id = operation; operation = UUID()
        autoResume?.cancel(); autoResume = nil; resumesAutomatically = false
        cancelPreparation()
        releaseNativeView(); url = nil; password = nil; pendingPage = nil; pageCount = 0; requiresPassword = false; errorMessage = nil
        pageWhenUnreadable = nil
        startPlace = nil
        outline = []
        hasFormFields = false
        let renderer = thumbnails
        return Task { await renderer.endSession(id) }
    }
    isolated deinit {
        autoResume?.cancel(); prepareTask?.cancel()
        releaseNativeView()
        let id = operation, renderer = thumbnails
        Task { await renderer.endSession(id) }
    }

}

private extension PDFView {
    /// UIKit measures a view down from its top edge; AppKit up from its bottom
    /// edge unless the view is flipped.
    var measuresFromTop: Bool {
        #if os(macOS)
        isFlipped
        #else
        true
        #endif
    }
}

/// A freshly parsed document and its outline, returned together as one
/// `sending` value so the main actor receives both without a second parse.
private struct ReadPDFDocument {
    let document: PDFDocument
    let outline: [PDFOutlineEntry]
    let form: ReadOnlyForm
}

/// What making a document's form fields read-only found.
private struct ReadOnlyForm {
    /// A text, choice, check box or radio button field that was not read-only already.
    var fillable = false
    /// Pages looked through for fields: none unless the catalog has a form.
    var pagesExamined = 0
}

/// SwiftUI creates PDFView before assigning its viewport. Defer initial/layout
/// fitting until PDFKit has real bounds; an ordinary update never requests a fit.
@MainActor
private final class FittedPDFView: PDFView {
    private var needsFit = false
    private var fitting = false
    /// Called once, at the first layout with a real size. Whatever was asked of
    /// PDFKit before then, such as showing a page, may not have taken effect.
    var afterFit: (() -> Void)?
    /// Called when a layout finds the view at another size than it was last fitted or
    /// laid out at, once the first fit is done. PDFKit moves its pages on such a change.
    var afterResize: (() -> Void)?
    /// Called before PDFKit lays out at a new size, once the first fit is done.
    var beforeResize: (() -> Void)?
    private var laidOutSize: CGSize?
    /// True from when the view's size changes until the layout at the new size is done.
    var isChangingSize: Bool { laidOutSize.map { $0 != bounds.size } ?? false }
    /// The page, or the spread, is never shown smaller than it fits the view.
    var keepsAtLeastFit = false { didSet { if keepsAtLeastFit != oldValue { limitZoomOut() } } }
    /// PDFKit's own smallest scale, restored where zooming out is allowed.
    private var usualMinimumScale: CGFloat?
    /// The fit the smallest scale was last set to.
    private var limitedTo: CGFloat?
    /// The view's size and the page that fit was found for.
    private var limitedFor: LimitedView?
    private struct LimitedView: Equatable {
        let size: CGSize
        let page: PDFPage?
    }

    /// The scale that fits changes with the view's size and, where pages differ in
    /// size, with the page: called after each layout and each page turn.
    func limitZoomOut() {
        guard !fitting, document != nil, bounds.width > 0, bounds.height > 0 else { return }
        applyZoomLimit()
    }

    private func applyZoomLimit() {
        if usualMinimumScale == nil { usualMinimumScale = minScaleFactor }
        guard keepsAtLeastFit else {
            limitedTo = nil; limitedFor = nil
            if let usualMinimumScale, minScaleFactor != usualMinimumScale { minScaleFactor = usualMinimumScale }
            return
        }
        // Zoomed out as far as it goes is the fit again: it follows the view's size and
        // the page's from here, as it does before any zoom.
        let wasFitted = autoScales || limitedTo.map { abs(scaleFactor - $0) <= 0.0001 } ?? false
        // While a page is enlarged, PDFKit can report a larger fit for the same page in
        // the same view (seen on iPad). The fit found before the zoom is kept until the
        // view's size or the page changes.
        let shown = LimitedView(size: bounds.size, page: currentPage)
        let fitted: CGFloat
        if !wasFitted, let limitedTo, limitedFor == shown { fitted = limitedTo } else { fitted = scaleFactorForSizeToFit }
        guard fitted.isFinite, fitted > 0 else { return }
        limitedFor = shown
        if abs(minScaleFactor - fitted) > 0.0001 { minScaleFactor = fitted }
        limitedTo = fitted
        if scaleFactor < fitted - 0.0001 || (wasFitted && abs(scaleFactor - fitted) > 0.0001) { scaleFactor = fitted }
        if wasFitted, !autoScales { autoScales = true }
    }

    /// USE-2: shows `point` of `page` at the view's top-left corner, at `scale` when there is one.
    /// The scale is set by itself: on iOS, turning `autoScales` off first leaves the page at the fit.
    func show(_ point: CGPoint, of page: PDFPage, at scale: CGFloat?) {
        #if os(iOS)
        // On iOS, `go(to:)` with a destination shows a page in 1-up at the fit again. The view goes
        // to the page, takes the scale, and PDFKit's scroll view is then moved by as much as the
        // point is from the view's corner, as far as it can move.
        go(to: page)
        #endif
        if let scale {
            scaleFactor = scale
            if autoScales { autoScales = false }
        }
        #if os(iOS)
        guard let scroll = pageScrollView(in: self) else { return }
        let shown = convert(point, from: page)
        let inset = scroll.adjustedContentInset
        let most = CGPoint(x: max(-inset.left, scroll.contentSize.width + inset.right - scroll.bounds.width),
                           y: max(-inset.top, scroll.contentSize.height + inset.bottom - scroll.bounds.height))
        let offset = CGPoint(x: min(max(scroll.contentOffset.x + shown.x - bounds.minX, -inset.left), most.x),
                             y: min(max(scroll.contentOffset.y + shown.y - bounds.minY, -inset.top), most.y))
        scroll.setContentOffset(offset, animated: false)
        #else
        go(to: PDFDestination(page: page, at: point))
        #endif
    }

    #if os(iOS)
    /// The scroll view PDFKit holds the pages in, which pans and zooms them.
    private func pageScrollView(in view: UIView) -> UIScrollView? {
        for child in view.subviews {
            if let scroll = (child as? UIScrollView) ?? pageScrollView(in: child) { return scroll }
        }
        return nil
    }
    #endif
    #if os(macOS)
    private lazy var pageNavigation = MacPDFPageNavigation(view: self)

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pageNavigation.attach(to: window)
    }
    #endif

    func requestFit() {
        #if os(macOS)
        pageNavigation.reset()
        #endif
        needsFit = true
        fitIfReady()
        #if os(iOS)
        // Layout/cover changes can refit immediately, without another outer
        // layoutSubviews pass. PDFKit resets its inner scroll-view policy here.
        disableTouchBounce(in: self)
        #endif
    }

    #if os(iOS)
    // The reader fills the screen under the bars, and the bars come and go with a tap on
    // the page. PDFKit fits a page inside the safe area, so each tap would resize the
    // page: the reader has no safe area of its own, and the page stays where it is.
    override var safeAreaInsets: UIEdgeInsets { .zero }

    override func layoutSubviews() {
        if isChangingSize { beforeResize?() }
        super.layoutSubviews()
        fitIfReady()
        limitZoomOut()
        noteSize()
        disableTouchBounce(in: self)
    }

    override func layoutDocumentView() {
        super.layoutDocumentView()
        // PDFKit can rebuild inner page views independently of our outer view.
        disableTouchBounce(in: self)
    }

    // PDFKit recreates its paging/zoom scroll views when the layout changes.
    // Remove edge and zoom overshoot without changing its paging, pan, or pinch
    // recognizers. macOS routes fitted-page gestures separately below.
    private func disableTouchBounce(in view: UIView) {
        if let scroll = view as? UIScrollView {
            if scroll.bounces { scroll.bounces = false }
            if scroll.alwaysBounceHorizontal { scroll.alwaysBounceHorizontal = false }
            if scroll.alwaysBounceVertical { scroll.alwaysBounceVertical = false }
            if scroll.bouncesZoom { scroll.bouncesZoom = false }
            if scroll.contentInsetAdjustmentBehavior != .never { scroll.contentInsetAdjustmentBehavior = .never }
        }
        for child in view.subviews { disableTouchBounce(in: child) }
    }
    #else
    override func layout() {
        if isChangingSize { beforeResize?() }
        super.layout()
        fitIfReady()
        limitZoomOut()
        noteSize()
        disableMacBounce(in: self)
    }

    // This controls scroll-view overshoot while zoomed or in continuous mode.
    // Fitted 1-up/2-up gestures need separate routing: PDFKit's fluid page-swipe
    // animation is not governed by NSScrollView's elasticity settings.
    private func disableMacBounce(in view: NSView) {
        if let scroll = view as? NSScrollView {
            if scroll.horizontalScrollElasticity != .none { scroll.horizontalScrollElasticity = .none }
            if scroll.verticalScrollElasticity != .none { scroll.verticalScrollElasticity = .none }
        }
        for child in view.subviews { disableMacBounce(in: child) }
    }
    #endif

    private func noteSize() {
        guard let laidOutSize, laidOutSize != bounds.size, bounds.width > 0, bounds.height > 0 else { return }
        self.laidOutSize = bounds.size
        afterResize?()
    }

    private func fitIfReady() {
        guard needsFit, !fitting, document != nil,
              bounds.width > 0, bounds.height > 0 else { return }
        laidOutSize = bounds.size
        fitting = true
        defer { fitting = false }
        // Runs last and before `fitting` clears, whether or not a scale could be computed.
        defer { if let afterFit { self.afterFit = nil; afterFit() } }
        layoutDocumentView()
        let fitted = scaleFactorForSizeToFit
        guard fitted.isFinite, fitted > 0 else { return }
        needsFit = false
        applyZoomLimit()
        scaleFactor = fitted
        autoScales = true
    }
}

#if os(macOS)
/// Own fitted-page wheel gestures before PDFKit can start a rubber-band page
/// transition. Zoomed panning and continuous reading still belong to PDFKit.
@MainActor
final class MacPDFPageNavigation {
    private weak var view: PDFView?
    private var monitor: Any?
    private var gestureStarted = false
    private var ownsGesture = false
    private var turnedPage = false
    private var distance = CGPoint.zero
    private var lastWheelTurn: TimeInterval = -.infinity
    private var routingGestureStarted = false
    private var gestureTargetsView = false

    init(view: PDFView) { self.view = view }

    func attach(to window: NSWindow?) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        reset()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            // AppKit delivers local monitors synchronously on the main thread.
            let consumed = MainActor.assumeIsolated {
                guard let self, self.targetsPDF(event) else { return false }
                return self.handle(event)
            }
            return consumed ? nil : event
        }
    }

    func reset() {
        gestureStarted = false; ownsGesture = false; turnedPage = false
        distance = .zero; lastWheelTurn = -.infinity
        routingGestureStarted = false; gestureTargetsView = false
    }

    private func targetsPDF(_ event: NSEvent) -> Bool {
        guard let view, let window = view.window, event.window === window,
              !view.isHiddenOrHasHiddenAncestor else { return false }
        let unphased = event.phase.isEmpty && event.momentumPhase.isEmpty
        if unphased || event.phase.contains(.began) || event.phase.contains(.mayBegin) || !routingGestureStarted {
            routingGestureStarted = !unphased
            if let content = window.contentView,
               let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)) {
                gestureTargetsView = hit === view || hit.isDescendant(of: view)
            } else { gestureTargetsView = false }
        }
        // AppKit latches the target when scrolling starts. Moving the cursor
        // over the sidebar must neither leak a captured tail nor steal a scroll
        // that began outside the PDF.
        return gestureTargetsView
    }

    /// Returns true only when the complete event must stay out of PDFKit.
    /// Kept separate from the monitor so native regression tests exercise real
    /// NSEvent phases and PDFKit page geometry without posting system input.
    func handle(_ event: NSEvent) -> Bool {
        guard let view, event.type == .scrollWheel,
              view.displayMode == .singlePage || view.displayMode == .twoUp,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            reset()
            return false
        }
        if !event.momentumPhase.isEmpty {
            // Inertia is the tail of a page turn, never another page turn or a
            // new opportunity for PDFKit to animate the page away from Fit.
            return ownsGesture
        }
        if event.phase.isEmpty {
            gestureStarted = false; ownsGesture = false
            guard pageFits else { return false }
            let delta = dominantDelta(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
            if delta != 0, event.timestamp - lastWheelTurn >= 0.2 {
                turn(delta: delta)
                lastWheelTurn = event.timestamp
            }
            return true
        }
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) || !gestureStarted {
            gestureStarted = true; ownsGesture = pageFits; turnedPage = false
            distance = .zero
        }
        guard ownsGesture else { return false }
        if event.phase.contains(.cancelled) || event.phase.contains(.ended) { return true }
        distance.x += event.scrollingDeltaX
        distance.y += event.scrollingDeltaY
        let delta = dominantDelta(x: distance.x, y: distance.y)
        if !turnedPage, abs(delta) >= 30 {
            turnedPage = true
            turn(delta: delta)
        }
        return true
    }

    private var pageFits: Bool {
        guard let view, let document = view.document, let page = view.currentPage else { return false }
        var pages = [page]
        if view.displayMode == .twoUp {
            let index = document.index(for: page)
            let coverOffset = view.displaysAsBook ? 1 : 0
            if index >= coverOffset {
                let first = coverOffset + ((index - coverOffset) / 2) * 2
                pages = (first...min(first + 1, document.pageCount - 1)).compactMap { document.page(at: $0) }
            }
        }
        return PDFPageTurnGeometry.fits(viewport: view.bounds,
            pageFrames: pages.map { view.convert($0.bounds(for: view.displayBox), from: $0) })
    }

    private func dominantDelta(x: CGFloat, y: CGFloat) -> CGFloat {
        abs(x) > abs(y) ? (view?.displaysRTL == true ? -x : x) : y
    }

    private func turn(delta: CGFloat) {
        guard let view else { return }
        // goToNext/PreviousPage changes the page directly, without handing a
        // tracking gesture to PDFKit's fluid swipe transition machinery.
        if delta < 0, view.canGoToNextPage { view.goToNextPage(nil) }
        else if delta > 0, view.canGoToPreviousPage { view.goToPreviousPage(nil) }
    }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}
#endif
