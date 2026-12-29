import SwiftUI
import QuickLook
import SheafCore
import PDFKit
#if os(iOS)
import UIKit
#endif

/// One PDF: the reader, and a details page with everything Sheaf and the user
/// know about it. The file is read where it lives in the user's folder.
struct SheafDocumentView: View {
    let session: SheafSession
    let document: PDFRecord
    let pageHint: Int?
    /// The library search whose result named `pageHint`. Nil when this PDF was not chosen from a search result.
    let searchQuery: String?
    let pageRequest: UUID
    /// Changes when the library asks this view to get out of its way, as for a search asked for from outside.
    let leaveRequest: UUID
    /// The page being read in the chosen PDF, kept by the library for as long as that PDF stays chosen.
    let position: SheafReadingPosition
    /// The way back to the library on touch devices. The Mac uses its own split-view controls.
    let libraryControl: ReaderLibraryControl?
    let open: (UUID, Int?) -> Void
    let openScope: (SheafScope) -> Void
    /// Puts text in the library's search field and shows the library.
    let searchLibrary: (String) -> Void
    /// Offered when the PDF cannot be opened because no folder is chosen.
    let chooseFolder: (() -> Void)?

    private var store: PDFLibraryStore { session.store }
    private var indexer: PDFLibraryIndexer { session.indexer }

    @Environment(ReaderChrome.self) private var readerChrome: ReaderChrome?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// This window's own, handed to Hide and Show so they are undone in this window.
    @Environment(\.undoManager) private var undoManager
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var tab = 0
    @State private var source = Source.opening
    @State private var attempt = 0
    @State private var savedPage: Int?
    @State private var contactSheetPage: Int?
    @State private var requestedPage: Int?
    @State private var externalPageRequest: UUID?
    @State private var passage: PDFSearchPassage?
    @State private var passageJump: UUID?
    @State private var consumedPassageJump: UUID?
    @State private var editing = false
    @State private var finding = false
    @State private var findOrigin: PDFReaderController.FindPosition?
    @State private var movedInFind = false
    @State private var pageTextRequest: CountRequest?
    @State private var findQuery = ""
    @State private var findMessage: String?
    /// The query the shown passage was found with.
    @State private var lastFindQuery: String?
    @State private var findTask: Task<Void, Never>?
    private struct CountKey: Equatable {
        let digest: String
        let revision: String
        let query: String
    }
    private struct CountRequest: Equatable {
        let key: CountKey
        let cursor: PassageCursor
    }
    @State private var findCounts: (key: CountKey, perPage: [Int])?
    @State private var findPlace: (request: CountRequest, index: Int, total: Int)?
    #if DEBUG && os(iOS) && targetEnvironment(simulator)
    @State private var delayedCount: CheckedContinuation<Void, Never>?
    #endif

    private var countRequest: CountRequest? {
        guard let passage, let query = lastFindQuery, let revision = document.textRevision else { return nil }
        return CountRequest(key: CountKey(digest: document.sha256, revision: revision, query: query),
                            cursor: passage.cursor)
    }

    /// The search result this PDF was chosen from, until its words have been looked for on
    /// its page. Held only until then: a later reload never returns to a search result.
    @State private var pendingSearchResult: SearchResult?
    /// True from when this view leaves the screen until `load()` runs for its return. Its
    /// reader is closed then, though `source` still holds the PDF, and `load()` makes a new one.
    @State private var leftScreen = false
    @State private var sharing = false
    @State private var quickLookURL: URL?

    private enum Source {
        case opening
        case ready(PDFFileLease, digest: String)
        case reconnectFolder(String)
        case unavailable(String, downloading: Bool)
    }

    private struct LoadRequest: Hashable {
        let path: String
        let digest: String
        let missing: Bool
        let folderRevision: Int
        let attempt: Int
    }

    private var loadRequest: LoadRequest {
        LoadRequest(path: document.relativePath, digest: document.sha256, missing: document.isMissing,
                    folderRevision: store.folderRevision, attempt: attempt)
    }

    private func isCurrent(_ request: LoadRequest) -> Bool {
        !Task.isCancelled && store.isInLibrary(document) && request == loadRequest
    }

    /// A library search result: what was searched for, and the page it was found on.
    private struct SearchResult: Equatable {
        let query: String
        let page: Int

        init?(query: String?, page: Int?) {
            guard let query, let page else { return nil }
            self.query = query; self.page = page
        }
    }

    init(session: SheafSession, document: PDFRecord, pageHint: Int?, searchQuery: String?, pageRequest: UUID,
         leaveRequest: UUID = UUID(),
         position: SheafReadingPosition, libraryControl: ReaderLibraryControl?,
         open: @escaping (UUID, Int?) -> Void, openScope: @escaping (SheafScope) -> Void,
         searchLibrary: @escaping (String) -> Void = { _ in }, chooseFolder: (() -> Void)? = nil) {
        self.session = session; self.document = document; self.pageHint = pageHint; self.searchQuery = searchQuery
        self.pageRequest = pageRequest; self.leaveRequest = leaveRequest; self.position = position
        self.libraryControl = libraryControl; self.open = open; self.openScope = openScope
        self.searchLibrary = searchLibrary; self.chooseFolder = chooseFolder
        // A PDF opens at its first page unless a search result named another. When this view
        // is made again for the PDF that was already chosen, as on iPhone after a look at the
        // library, it opens at the page that was being read.
        _savedPage = State(initialValue: pageHint ?? position.page(for: document.id, digest: document.sha256))
        _pendingSearchResult = State(initialValue: SearchResult(query: searchQuery, page: pageHint))
    }

    private var lease: PDFFileLease? {
        if case .ready(let lease, _) = source { return lease }
        return nil
    }

    private var immersive: Bool { tab == 0 && lease != nil }
    private var needsAttention: Bool { [.failed, .review].contains(document.processingState) }

    private var controls: ReaderDocumentControls {
        ReaderDocumentControls(
            title: document.title, libraryControl: libraryControl, tab: $tab, isTrashed: document.isHidden,
            canShare: lease != nil, needsAttention: needsAttention,
            edit: { editing = true }, share: { sharing = true }, quickLook: { quickLookURL = lease?.url },
            trashOrRestore: {
                if document.isHidden { store.unhide(document, undoManager: undoManager) }
                else { store.hide(document, undoManager: undoManager) }
            },
            print: printAction,
            removeTitle: PDFLibraryStore.hideTitle(includesMissing: document.isMissing), removeImage: "eye.slash",
            restoreTitle: "Show in Sheaf again", removeIsDestructive: false,
            originalTitle: "PDF",
            editTitle: "Edit title, notes, tags, and collections", shareTitle: "Share PDF",
            attentionTitle: "Needs attention",
            unhighlightedPassageNote: "This match can’t be highlighted on the PDF. Choose Show Page Text in Find.")
    }

    /// Hands the PDF in the folder to the system's print sheet, named by its title. Nothing
    /// is copied or changed. On the Mac the print panel is a sheet on the window.
    private var printAction: (() -> Void)? {
        #if os(iOS)
        guard UIPrintInteractionController.isPrintingAvailable else { return nil }
        return {
            guard let url = lease?.url, UIPrintInteractionController.canPrint(url) else { return }
            let info = UIPrintInfo(dictionary: nil)
            info.jobName = document.title
            info.outputType = .general
            let controller = UIPrintInteractionController.shared
            controller.printInfo = info
            controller.printingItem = url
            controller.present(animated: true)
        }
        #else
        return {
            // The PDF is read again for printing, so the reader's own copy is left as it is.
            guard let url = lease?.url, let pdf = PDFDocument(url: url), !pdf.isLocked,
                  let operation = pdf.printOperation(for: NSPrintInfo.shared, scalingMode: .pageScaleDownToFit, autoRotate: true) else {
                store.errorMessage = "This PDF can’t be printed from Sheaf. A PDF that needs a password prints from the app that opens it."
                return
            }
            operation.jobTitle = document.title
            if let window = NSApp.keyWindow {
                operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
            } else {
                operation.run()
            }
        }
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            if !immersive {
                GatherSegmentedControl("Document view", selection: $tab, options: [0, 1]) { value in
                    Text(value == 0 ? "PDF" : "Details")
                }
                .frame(maxWidth: 320)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            ZStack {
                if tab == 0 {
                    original.transition(.opacity)
                } else {
                    SheafDetailsView(session: session, document: document, edit: { editing = true },
                                     open: open, openScope: { leaveForLibrary(); openScope($0) },
                                     searchLibrary: { leaveForLibrary(); searchLibrary($0) }, goToPage: goToPage)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: tab)
            if document.isHidden {
                HStack {
                    Text(document.isMissing ? "Hidden in Sheaf. The file is no longer in your folder."
                                            : "Hidden in Sheaf. The file is still in your folder.")
                    Spacer()
                    Button("Show again") { store.unhide(document, undoManager: undoManager) }
                }
                .padding().background(.bar)
            }
        }
        #if os(macOS)
        // The Mac's title bar always names the PDF; the reader adds the page under it.
        .navigationTitle(document.title)
        #else
        .navigationTitle(immersive ? "" : document.title)
        #endif
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        // The reader's controls are this bar's. A tap on the page puts the bar away with
        // the status bar, and the page stays where it is: the bar is over it, not above it.
        .toolbarVisibility(immersive && readerChrome?.controlsHidden == true ? .hidden : .visible, for: .navigationBar)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .cancellationAction) {
                if let libraryControl { libraryControl }
            }
            #endif
            ToolbarItemGroup(placement: .primaryAction) {
                if !immersive {
                    Button("Edit", systemImage: "pencil") { editing = true }
                    Menu("More", systemImage: "ellipsis.circle") { controls.actions }
                }
            }
        }
        .task(id: loadRequest) { await load() }
        .onChange(of: document.sha256) {
            // A replacement keeps its record and the user's query, but no old text or jump.
            findTask?.cancel()
            pendingSearchResult = nil
            requestedPage = nil
            externalPageRequest = nil
            contactSheetPage = nil
            savedPage = nil
            findOrigin = nil
            movedInFind = false
            clearMatch()
        }
        .onChange(of: pageRequest) { pageRequested() }
        .onChange(of: leaveRequest) { leaveForLibrary() }
        .onChange(of: savedPage) { [id = document.id, digest = document.sha256] in
            position.record(savedPage, for: id, digest: digest)
        }
        // The PDF on screen is read before other PDFs waiting to be read, so Find and search soon
        // have its text. The id is taken while the record surely exists: a PDF forgotten in
        // Settings is gone before this view is.
        .onAppear { indexer.prefer(document.id) }
        .onDisappear { [id = document.id] in findTask?.cancel(); leftScreen = true; indexer.stopPreferring(id) }
        .sheet(isPresented: $editing) { SheafMetadataEditor(store: store, document: document) }
        .sheet(isPresented: $finding) { findSheet }
        .sheet(isPresented: $sharing) { shareSheet }
        .quickLookPreview($quickLookURL)
        #if os(macOS)
        // The Mac toolbar has no reader options; the PDF menu reaches them.
        .focusedSceneValue(\.sheafReader, SheafReaderActions(
            canRead: lease != nil, showingDetails: tab == 1,
            findInPDF: { tab = 0; openFind() },
            findAgain: { direction in tab = 0; find(direction, fresh: false) },
            canFindAgain: lease != nil && !findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            printPDF: { printAction?() },
            quickLook: { quickLookURL = lease?.url },
            showDetails: { tab = 1 }, showPDF: { tab = 0 }))
        #endif
    }

    // MARK: Reading in place

    /// The outgoing PDFPreview saves its page on disappearance, which
    /// can run after a replacement at the same URL has cleared its position.
    private func pageBinding(_ page: Binding<Int?>, digest: String) -> Binding<Int?> {
        Binding(get: { page.wrappedValue }, set: { value in
            guard store.isInLibrary(document), document.sha256 == digest else { return }
            page.wrappedValue = value
        })
    }

    @ViewBuilder private var original: some View {
        switch source {
        case .opening:
            ProgressView("Opening PDF…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready(let lease, let digest):
            PDFPreview(url: lease.url, pageNumber: requestedPage, savedPage: pageBinding($savedPage, digest: digest),
                       contactSheetPage: pageBinding($contactSheetPage, digest: digest), workBudget: session.workBudget,
                       passage: passage, passageJump: passageJump, consumedPassageJump: $consumedPassageJump,
                       externalPageRequest: externalPageRequest, documentControls: controls,
                       findInDocument: openFind, finding: finding, keepingMatch: movedInFind,
                       findOrigin: $findOrigin,
                       rememberPage: { page, count in
                           guard store.isInLibrary(document), document.sha256 == digest,
                                 !document.isHidden, !document.isMissing else { return }
                           session.reading.record(id: document.id, digest: digest, page: page, count: count)
                       }, resumesFromHistory: false)
                .id(digest)
        case .reconnectFolder(let name):
            ContentUnavailableView {
                Label("Folder access needed", systemImage: "folder.badge.questionmark")
            } description: {
                Text("Choose “\(name)” again so Sheaf can read your PDFs. Your titles, notes, tags, and collections are kept.")
            } actions: {
                ReconnectFolderButton(session: session, identifier: "reader.reconnectFolder")
                Button("Try again") { attempt += 1 }
                Button("Details") { tab = 1 }
            }
        case .unavailable(let message, let downloading):
            ContentUnavailableView {
                Label(downloading ? "Downloading from iCloud" : "This PDF can’t be opened right now",
                      systemImage: downloading ? "icloud.and.arrow.down" : "questionmark.folder")
            } description: {
                Text(message)
            } actions: {
                if downloading { ProgressView() }
                if store.folderName == nil, let chooseFolder {
                    Button("Choose folder", action: chooseFolder)
                }
                Button("Try again") { attempt += 1 }
                Button("Details") { tab = 1 }
            }
        }
    }

    private func load() async {
        guard !Task.isCancelled, store.isInLibrary(document) else { return }
        let request = loadRequest
        leftScreen = false
        source = .opening
        guard !request.missing else {
            source = .unavailable("It is no longer in your folder. Your title, notes, tags, and collections are kept, and return if the file comes back.", downloading: false)
            return
        }
        do {
            let opened = try await store.folder.openForReading(relativePath: request.path) {
                guard isCurrent(request) else { return }
                source = .unavailable("iCloud is downloading this PDF to this device. It opens when the download finishes.", downloading: true)
            }
            guard isCurrent(request) else { return }
            try await finishOpening(opened, for: request)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(request) else { return }
            let folderError = error as? PDFFolder.FolderError
            if let name = store.folderName,
               folderError == .accessLost || (folderError == .fileAccessDenied && store.needsFolderAccess) {
                source = .reconnectFolder(name)
                return
            }
            source = .unavailable(error.localizedDescription, downloading: false)
            if folderError == .readerChanged {
                // A new digest or path starts a fresh load. Leave the retry
                // action available if the scan cannot identify the file yet.
                await store.scanFolder()
            }
        }
    }

    /// Called before Details asks the library to show a collection or a search. On iPhone
    /// this view is pushed over the library, and asking the split view for its sidebar
    /// leaves it pushed; it has to leave by its own dismissal, as the library button does.
    private func leaveForLibrary() {
        #if os(iOS)
        if horizontalSizeClass == .compact { dismiss() }
        #endif
    }

    private func goToPage(_ page: Int) {
        // A page asked for by itself replaces a search result still waiting to be shown.
        pendingSearchResult = nil
        requestedPage = page
        externalPageRequest = UUID()
        // From Details, `tab = 0` creates a new reader, and a new reader starts at the
        // page last read before it looks at the page asked for. Make them the same page.
        savedPage = page
        contactSheetPage = page
        tab = 0
    }

    // MARK: The match of a library search result

    // FUNC-1: a PDF chosen from a library search result shows the search's words on the page
    // the result named, as if they had been typed into Find: highlighted on the page, and in
    // Find's field with their match, so Next and Previous go on from there. The library used
    // to hand over the page alone, and the PDF opened with nothing marked on it.
    //
    // Wherever a reader is about to be made, it is given the match before it exists, because
    // a reader's first layout brings the match it starts with into view. A reader already on
    // screen is not sent to a match: that puts the match at the view's top edge, and in
    // Continuous a match low on its page then turns the reader to the next page.

    /// A page of this PDF was asked for while this view has it, by a search result or without one.
    private func pageRequested() {
        guard let result = SearchResult(query: searchQuery, page: pageHint) else {
            if let pageHint { goToPage(pageHint) }
            return
        }
        // A new search result replaces a match still being looked for.
        findTask?.cancel()
        let isOpenOnScreen = lease != nil && !leftScreen
        if isOpenOnScreen, tab != 0 {
            // Details is showing, and `goToPage` makes a new reader. It waits for the match, as `load()` does.
            // A page asked for during the wait, from Details or from the library, is the newer
            // request: every `goToPage` makes a new `externalPageRequest`, and this result is dropped.
            let pageRequestBefore = externalPageRequest
            findTask = Task {
                let match = await searchMatch(for: result)
                guard !Task.isCancelled, externalPageRequest == pageRequestBefore else { return }
                if let match { show(match, for: result, movingReader: tab != 0) }
                goToPage(result.page)
            }
            return
        }
        goToPage(result.page)
        // `load()` looks for the match before it makes a reader, whenever it next makes one.
        pendingSearchResult = result
        guard isOpenOnScreen else { return }
        // A reader is on screen and `goToPage` has moved it, so the match is only highlighted.
        findTask = Task {
            let match = await searchMatch(for: result)
            // A `load()` that began meanwhile gives the match to the reader it makes.
            guard !Task.isCancelled, pendingSearchResult == result, lease != nil else { return }
            pendingSearchResult = nil
            if let match { show(match, for: result, movingReader: false) }
        }
    }

    /// Look up the requested match before first layout, but publish it only
    /// with the PDF it belongs to. Either wait can outlive a new page request.
    private func finishOpening(_ file: PDFFileLease, for request: LoadRequest) async throws {
        while isCurrent(request) {
            let result = pendingSearchResult
            var match: PDFSearchPassage?
            if let result { match = await searchMatch(for: result) }
            guard isCurrent(request) else { return }
            try await store.folder.validateForReading(file, sha256: request.digest)
            guard isCurrent(request) else { return }
            guard pendingSearchResult == result else { continue }
            pendingSearchResult = nil
            if let result, let match { show(match, for: result, movingReader: true) }
            source = .ready(file, digest: request.digest)
            return
        }
    }

    /// The first match of the search's words on the result's page, in the text Sheaf saved
    /// for it. Nil when Find would find none there, and when that text cannot be read: the
    /// PDF then opens at the page as it did before, and nothing is said.
    private func searchMatch(for result: SearchResult) async -> PDFSearchPassage? {
        let digest = document.sha256
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        // Interface tests only: a lookup that takes as long as the test needs.
        await SheafLibraryStandIns.holdSearchMatch()
        #endif
        do {
            guard let snapshot = try await indexer.textSnapshot(for: document) else { return nil }
            let match = try await PDFPassageFinder().find(snapshot: snapshot, query: result.query, startingPage: result.page,
                                                          after: nil, direction: .forward, wraps: false)
            // The search goes on to later pages when this one has no match. Those are not the result's.
            guard !Task.isCancelled, store.isInLibrary(document), digest == document.sha256,
                  snapshot.revision == document.textRevision else { return nil }
            return match?.cursor.page == result.page ? match : nil
        } catch {
            return nil
        }
    }

    /// Gives the reader a search result's match and Find its words, as `find(_:fresh:)` does
    /// for a match of its own. `movingReader` also sends the reader to the match.
    private func show(_ match: PDFSearchPassage, for result: SearchResult, movingReader: Bool) {
        passage = match
        findQuery = result.query
        lastFindQuery = result.query
        if movingReader { passageJump = UUID() }
    }

    // MARK: Find in this PDF

    private func openFind() {
        findMessage = nil
        pageTextRequest = nil
        findOrigin = .init(page: savedPage ?? 1)
        movedInFind = false
        finding = true
    }

    private var findCoverage: PassageSearch.Coverage {
        switch document.processingState {
        case .ready: .complete
        case .review, .failed: .incomplete
        default: .reading
        }
    }

    @ViewBuilder private var coverageNotice: some View {
        if findCoverage == .incomplete {
            Text(document.processingMessage ?? "Some text could not be read for search.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var findSheet: some View {
        NavigationStack {
            Group {
                if let request = pageTextRequest, request == countRequest, let passage, let lease {
                    SheafPageTextView(passage: passage, title: document.title, folder: store.folder, lease: lease,
                                      digest: request.key.digest, incomplete: findCoverage == .incomplete, load: {
                        guard let snapshot = try await indexer.textSnapshot(for: document),
                              snapshot.revision == request.key.revision else { throw PageTextError.superseded }
                        let page = try await PDFPassageFinder().pageText(for: passage, snapshot: snapshot)
                        guard request == countRequest, self.lease === lease else { throw PageTextError.superseded }
                        return page
                    }, save: { quote, note in
                        // A replacement can arrive while the note sheet is open, before a scan.
                        guard (try? await store.folder.contentMatches(lease, sha256: request.key.digest)) == true,
                              !Task.isCancelled, finding, pageTextRequest == request, countRequest == request,
                              self.lease === lease, !document.isMissing else {
                            return "The PDF or its text has changed. Reopen the PDF and find the passage again."
                        }
                        guard store.savePassage(in: document, digest: request.key.digest, page: request.cursor.page,
                                                quote: quote, note: note) else {
                            let message = store.errorMessage ?? "The passage couldn’t be saved. Try again."
                            store.errorMessage = nil
                            return message
                        }
                        return nil
                    }, back: { pageTextRequest = nil }) {
                        returnToReading
                    }
                    .id(ObjectIdentifier(lease))
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { finding = false }
                                .accessibilityIdentifier("find.pageText.done")
                        }
                    }
                } else {
                    findForm
                }
            }
            .onChange(of: countRequest) { pageTextRequest = nil }
            .onChange(of: lease == nil) { pageTextRequest = nil }
            .task(id: countRequest) {
                if let request = countRequest { await countMatches(request) }
            }
        }
        .presentationDetents(pageTextRequest == nil ? [.medium, .large] : [.large])
        #if os(iOS)
        .presentationSizing(FindSizing(showsPage: pageTextRequest != nil))
        #else
        .frame(minWidth: pageTextRequest == nil ? 420 : 720, minHeight: pageTextRequest == nil ? 320 : 540)
        #endif
    }

    @ViewBuilder private var returnToReading: some View {
        if let origin = findOrigin, movedInFind {
            Button("Return to Page \(origin.page)", systemImage: "arrow.uturn.backward") {
                findTask?.cancel()
                movedInFind = false
                finding = false
                if !origin.restore() { goToPage(origin.page) }
            }
            .accessibilityIdentifier("find.returnToReading")
        }
    }

    @ViewBuilder private var findFeedback: some View {
        if let findMessage { Text(findMessage).foregroundStyle(.secondary) }
    }

    private var findForm: some View {
        Form {
            FindField(query: $findQuery) { find(.forward, fresh: passage == nil) }
            #if DEBUG && os(iOS) && targetEnvironment(simulator)
            if SheafSmokeFixture.replacementID != nil, document.processingState == .ready {
                Text(document.sha256).lineLimit(1).accessibilityIdentifier("smoke.readyDigest")
                if delayedCount != nil {
                    Button("Release count") {
                        delayedCount?.resume()
                        delayedCount = nil
                    }.accessibilityIdentifier("smoke.releaseCount")
                }
            }
            #endif
            #if os(macOS)
            // A Mac sheet shows its Done button and none of its other toolbar items,
            // so the steps are in the sheet itself.
            HStack { findStepButtons }
                .buttonStyle(.bordered)
            #endif
            if let passage {
                Section("Page \(passage.cursor.page)") {
                    // The match's place among all of them, once they have been counted. Above
                    // the excerpt, which can fill what the sheet shows.
                    if let place = findPlace, place.request == countRequest {
                        Text(findCoverage.matchLabel(index: place.index, total: place.total))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    // After wrapping to the only match, the page and count are
                    // unchanged. Show what happened before a long excerpt can hide it.
                    findFeedback
                    coverageNotice
                    if let request = countRequest, lease != nil,
                       findQuery.trimmingCharacters(in: .whitespacesAndNewlines) == lastFindQuery {
                        Button("Show Page Text", systemImage: "text.page") { pageTextRequest = request }
                            .accessibilityIdentifier("find.showPageText")
                    }
                    Text(passage: passage.excerpt, marking: lastFindQuery ?? findQuery).font(.callout).foregroundStyle(.secondary)
                }
            } else {
                findFeedback
                coverageNotice
            }
            returnToReading
        }
        .navigationTitle("Find")
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        .onDisappear {
            delayedCount?.resume()
            delayedCount = nil
        }
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { finding = false } }
            #if !os(macOS)
            ToolbarItemGroup(placement: .primaryAction) { findStepButtons }
            #endif
        }
    }

    @ViewBuilder private var findStepButtons: some View {
        Button("Previous", systemImage: "chevron.up") { find(.backward, fresh: false) }.disabled(passage == nil)
            .accessibilityIdentifier("find.previous")
        Button("Next", systemImage: "chevron.down") { find(.forward, fresh: passage == nil) }
            .disabled(findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("find.next")
    }

    private func clearMatch() {
        passage = nil
        passageJump = nil
        lastFindQuery = nil
        findMessage = nil
        findPlace = nil
        findCounts = nil
    }

    private func find(_ direction: PassageDirection, fresh: Bool) {
        findTask?.cancel()
        // Find replaces a search result's match that was still being looked for.
        pendingSearchResult = nil
        let query = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        let start = savedPage ?? 1
        // A changed query is a new search: the shown match belongs to the old one.
        let digest = document.sha256
        let cursor = fresh || query != lastFindQuery ? nil : passage?.cursor
        findTask = Task {
            do {
                guard let snapshot = try await indexer.textSnapshot(for: document) else {
                    guard !Task.isCancelled, document.sha256 == digest else { return }
                    clearMatch()
                    findMessage = findCoverage == .incomplete ? "No searchable text is available." : "This PDF’s text has not been read yet."
                    return
                }
                let match = try await PDFPassageFinder().find(snapshot: snapshot, query: query, startingPage: start,
                                                              after: cursor, direction: direction, wraps: true)
                guard !Task.isCancelled, document.sha256 == digest else { return }
                // Appends preserve earlier matches. Repeat a negative search if newer
                // pages arrived while it was in flight.
                if snapshot.revision != document.textRevision && (match == nil || document.textRevision == nil) {
                    find(direction, fresh: fresh)
                    return
                }
                if let match {
                    passage = match
                    lastFindQuery = query
                    movedInFind = finding
                    passageJump = UUID()
                    findMessage = match.wrapped
                        ? (direction == .forward ? "Continued from the beginning" : "Continued from the end") : nil
                } else {
                    // The search wrapped, so every saved page was searched; until reading
                    // finishes, those are only the pages read so far. A match still on
                    // screen belongs to an earlier query; do not show it beside this answer.
                    clearMatch()
                    findMessage = PassageSearch.noMatchMessage(pagesSearched: snapshot.count, coverage: findCoverage)
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, document.sha256 == digest else { return }
                findMessage = error.localizedDescription
            }
        }
    }

    /// Recount an open Find sheet as saved text advances, without moving its cursor.
    private func countMatches(_ request: CountRequest) async {
        let key = request.key, cursor = request.cursor
        do {
            guard let snapshot = try await indexer.textSnapshot(for: document),
                  snapshot.revision == key.revision, request == countRequest, !Task.isCancelled else { return }
            let finder = PDFPassageFinder()
            let perPage: [Int]
            if let findCounts, findCounts.key == key {
                perPage = findCounts.perPage
            } else {
                perPage = try await finder.matchCounts(snapshot: snapshot, query: key.query)
                guard !Task.isCancelled, request == countRequest else { return }
                findCounts = (key, perPage)
            }
            let onPage = try await finder.placeOnPage(of: cursor, snapshot: snapshot, query: key.query)
            guard !Task.isCancelled, request == countRequest, onPage > 0, cursor.page <= perPage.count else { return }
            let total = perPage.reduce(0, +)
            let index = perPage.prefix(cursor.page - 1).reduce(0, +) + onPage
            #if DEBUG && os(iOS) && targetEnvironment(simulator)
            if SheafSmokeFixture.replacementID != nil, index == 3, total == 8 {
                await withCheckedContinuation { delayedCount = $0 }
            }
            #endif
            guard !Task.isCancelled, request == countRequest else { return }
            if index <= total { findPlace = (request, index, total) }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, request == countRequest else { return }
            findMessage = error.localizedDescription
        }
    }

    // MARK: Sharing

    private var shareSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let lease {
                    ShareLink(item: lease.url) { Label("Share “\(document.filename)”", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent)
                    Text("Shares the PDF from your folder. Your notes and tags are not included.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .padding(24)
            .navigationTitle("Share")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sharing = false } } }
        }
        .presentationDetents([.height(220)])
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 200)
        #endif
    }
}

// MARK: - The page being read

/// The page being read in the PDF chosen in the library. It is kept in memory only, and
/// for one PDF only: choosing another PDF replaces it, so every PDF opens at its first page.
/// It is not observed: a turned page must not redraw the library.
@MainActor
final class SheafReadingPosition {
    private var documentID: UUID?
    private var digest: String?
    private var page: Int?

    func page(for id: UUID, digest: String) -> Int? {
        documentID == id && self.digest == digest ? page : nil
    }

    /// A view that is closing because another PDF was chosen reports under its own id, and is not kept.
    func record(_ page: Int?, for id: UUID, digest: String) {
        guard documentID == id else { return }
        self.digest = digest
        self.page = page
    }

    func choose(_ id: UUID, digest: String?) {
        // A replacement can arrive while the overview has no reader to observe it.
        if documentID != id || self.digest != digest { page = nil }
        documentID = id
        self.digest = digest
    }
}

// MARK: - Find's field

#if os(iOS)
/// In an iPad window, use the extra width of a page sheet for the comparison
/// without making the search field itself take over the reader.
private struct FindSizing: PresentationSizing {
    let showsPage: Bool
    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        if showsPage { return PagePresentationSizing.page.proposedSize(for: root, context: context) }
        return FormPresentationSizing.form.proposedSize(for: root, context: context)
    }
}
#endif

/// USE-3: the field of Find. Find opens with the cursor in it, so the word can be typed at
/// once, also when Find is opened again with the word it kept. On iPhone and iPad the field
/// used to open with no cursor and no keyboard, and had to be tapped first.
///
/// The focus state is kept here, in a view inside the sheet, as `CollectionNameSheet` keeps
/// its own: `findSheet` is built by the view that presents it, and a focus state kept by
/// that view may not reach a field in the sheet.
private struct FindField: View {
    @Binding var query: String
    /// Return in the field.
    let submit: () -> Void
    @FocusState private var isFocused: Bool
    /// The cursor is taken once for each time Find opens. The field is a row of a list, and
    /// appears again whenever it is scrolled out of view and back: at large text sizes Find
    /// shows more than fits, and the keyboard must not come back over a match being read.
    @State private var hasTakenCursor = false

    var body: some View {
        TextField("Find in this PDF", text: $query)
            .focused($isFocused)
            .onSubmit(submit)
            .onAppear {
                guard !hasTakenCursor else { return }
                hasTakenCursor = true
                isFocused = true
            }
    }
}

// MARK: - Details

/// Everything about one PDF that is not the PDF itself.
private struct SheafDetailsView: View {
    let session: SheafSession
    let document: PDFRecord
    let edit: () -> Void
    let open: (UUID, Int?) -> Void
    let openScope: (SheafScope) -> Void
    /// Puts text in the library's search field and shows the library.
    let searchLibrary: (String) -> Void
    let goToPage: (Int) -> Void

    private var store: PDFLibraryStore { session.store }
    private var indexer: PDFLibraryIndexer { session.indexer }
    /// This window's own, handed to Hide and Show so they are undone in this window.
    @Environment(\.undoManager) private var undoManager
    @State private var related: [RelatedDocument] = []

    private var folder: String {
        let parts = PDFLibraryPath.components(of: document.relativePath).dropLast()
        return parts.isEmpty ? (store.folderName ?? "Your folder") : parts.joined(separator: " › ")
    }

    var body: some View {
        Form {
            Section("Yours") {
                LabeledContent("Title", value: document.title)
                if !document.context.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Notes").font(.caption).foregroundStyle(.secondary)
                        Text(document.context)
                    }
                }
                if !document.tags.isEmpty {
                    // Each tag searches the library for the PDFs that have it.
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Tags").font(.caption).foregroundStyle(.secondary)
                        // The tags wrap onto as many lines as they need.
                        WrappingRow(spacing: 8) {
                            ForEach(document.tags, id: \.self) { tag in
                                Button("#" + tag) {
                                    if let filter = SearchQuery.tagFilter(for: tag) { searchLibrary(filter) }
                                }
                                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                                .disabled(SearchQuery.tagFilter(for: tag) == nil)
                                .accessibilityLabel("Tag \(tag)")
                                .accessibilityHint("Searches the library for this tag")
                            }
                        }
                    }
                    .accessibilityIdentifier("details.tags")
                }
                Button("Edit title, notes, tags, and collections", systemImage: "pencil", action: edit)
            }

            let keywords = document.automaticTags
            if !keywords.isEmpty || !document.dismissedAutomaticTerms.isEmpty {
                Section {
                    ForEach(keywords) { keyword in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(keyword.label).font(.headline)
                            Text(keyword.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            HStack {
                                Button("Add as tag") { store.acceptKeyword(keyword, for: document) }
                                    .disabled(document.tags.contains { $0.caseInsensitiveCompare(keyword.label) == .orderedSame })
                                Button("Not relevant") { store.dismissKeyword(keyword, for: document) }
                                if let page = keyword.pageNumber {
                                    Spacer()
                                    Button("Page \(page)") { goToPage(page) }
                                }
                            }
                            .buttonStyle(.borderless).font(.caption)
                        }
                        .padding(.vertical, 2)
                    }
                    if !document.dismissedAutomaticTerms.isEmpty {
                        Button(document.dismissedAutomaticTerms.count == 1
                               ? "Bring back 1 rejected keyword"
                               : "Bring back \(document.dismissedAutomaticTerms.count.formatted()) rejected keywords") {
                            store.restoreDismissedKeywords(for: document)
                        }
                    }
                } header: {
                    Text("Suggested keywords")
                } footer: {
                    Text("Found in this PDF’s text on this device. They group PDFs automatically and never change your own tags.")
                }
            }

            let topics = indexer.smartCollections.filter { $0.members[document.id] != nil }
            let collections = store.activeCollections.filter { document.collectionIDs.contains($0.id) }
            if !topics.isEmpty || !collections.isEmpty {
                Section("In collections") {
                    ForEach(collections, id: \.id) { collection in
                        Button(collection.name, systemImage: "folder") { openScope(.collection(collection.id)) }
                    }
                    ForEach(topics) { topic in
                        Button(topic.name, systemImage: "sparkles") { openScope(.topic(topic.id)) }
                    }
                }
            }

            // Other shown PDFs in the folder with the same contents as this one.
            let copies = store.copies(of: document)
            if !copies.isEmpty {
                Section {
                    ForEach(copies, id: \.id) { copy in
                        Button {
                            open(copy.id, nil)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(copy.title)
                                Text(copy.relativePath).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                } header: {
                    Text(copies.count == 1 ? "A copy of this PDF" : "Copies of this PDF")
                } footer: {
                    Text("Same contents, under another name or in another folder. Sheaf keeps each file as it is; what you wrote about one is not copied to the other.")
                }
            }

            if !related.isEmpty {
                Section("Related PDFs") {
                    ForEach(related) { item in
                        if let other = store.document(item.id) {
                            Button {
                                open(item.id, nil)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(other.title)
                                    Text("Shares: " + item.sharedKeywords.prefix(4).joined(separator: ", "))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                    }
                }
            }

            Section {
                LabeledContent("File", value: document.filename)
                LabeledContent("Folder", value: folder)
                LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: document.byteCount, countStyle: .file))
                LabeledContent("Added", value: document.addedAt.formatted(date: .abbreviated, time: .shortened))
                if let modified = document.fileModifiedAt {
                    LabeledContent("Modified", value: modified.formatted(date: .abbreviated, time: .shortened))
                }
                if document.isMissing {
                    Label("No longer in the folder. Everything above is kept in case it returns.", systemImage: "questionmark.folder")
                }
                if let message = document.processingMessage {
                    Label(message, systemImage: document.processingState == .ready ? "info.circle" : "exclamationmark.circle")
                        .font(.callout)
                }
                if [.failed, .review].contains(document.processingState) {
                    Button("Read this PDF again", systemImage: "arrow.clockwise") { indexer.retry(document) }
                }
            } header: {
                Text("File")
            }

            Section {
                if document.isHidden {
                    Button("Show in Sheaf again", systemImage: "eye") { store.unhide(document, undoManager: undoManager) }
                } else {
                    Button(PDFLibraryStore.hideTitle(includesMissing: document.isMissing),
                           systemImage: "eye.slash") { store.hide(document, undoManager: undoManager) }
                }
            } footer: {
                if document.isMissing {
                    Text("This file is missing. Hide and Show Again change only Sheaf. Files in your folder stay there.")
                } else {
                    Text("Hiding removes this PDF from Sheaf’s lists, search, and collections. The file stays in your folder.")
                }
            }
        }
        .formStyle(.grouped)
        .task(id: indexer.organizationRevision) {
            related = await indexer.relatedDocuments(for: document)
        }
    }
}

/// Lays its views out in a row and starts a new line when the next one does not fit.
private struct WrappingRow: Layout {
    var spacing: CGFloat = 8

    private func lines(_ subviews: Subviews, width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += lineHeight + spacing; lineHeight = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (frames, CGSize(width: widest, height: y + lineHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        lines(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, lines(subviews, width: bounds.width).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }
}

// MARK: - Editor

/// Edits what the user wrote about a PDF. Fields the user did not touch keep
/// whatever is current when they save. A field the user did touch that has also
/// changed elsewhere since the typing began is never saved over and never dropped:
/// Save shows both values, and the user chooses one for each such field.
///
/// What is typed here is also kept on this device as it is typed, until Save or
/// Discard changes. If Sheaf is ended first, the editor shows it again the next
/// time it is opened for this PDF. Nothing reopens by itself.
struct SheafMetadataEditor: View {
    let store: PDFLibraryStore
    let document: PDFRecord
    @Environment(\.dismiss) private var dismiss
    /// The fields as typed, and the values they started from. Kept in `store.draftsDirectory`
    /// under this PDF's id.
    @State private var draft: EditorDraftSession
    /// Why the last Save saved nothing, when saving failed.
    @State private var saveError: String?
    /// The fields the last Save found changed elsewhere since the typing began. Nothing was
    /// saved. Each stays here until the user chooses the current value or their own edit,
    /// and Save waits for that.
    @State private var conflicts: Set<MetadataEdit.Field> = []
    @State private var confirmingDiscard = false
    /// True once Save has saved the fields, so pressing Save again only finishes closing.
    @State private var saved = false
    /// True from Save or Discard changes until the kept typing is removed and the editor closes.
    @State private var closing = false
    /// True while the sheet that names a new collection is open over the editor.
    @State private var namingCollection = false

    /// True while something typed here is neither saved nor discarded. That is also when it is kept on this device.
    private var hasChanges: Bool { draft.isDirty && !saved }

    /// The fields open once typing kept from last time has been read, so that reading it
    /// never replaces what is being typed. They stay as they are while the editor closes.
    private var isReady: Bool { draft.loaded || closing }

    /// The PDF's fields as they are saved now, in the form the editor types them in.
    private var currentFields: EditorFields {
        EditorFields(title: document.title, context: document.context,
                     tags: document.tags.joined(separator: ", "),
                     collectionIDs: Set(document.collectionIDs))
    }

    private static let conflictsID = "editor.conflicts"

    init(store: PDFLibraryStore, document: PDFRecord) {
        self.store = store; self.document = document
        _draft = State(initialValue: EditorDraftSession(
            directory: store.draftsDirectory, key: "pdf-" + document.id.uuidString,
            baseline: EditorFields(title: document.title, context: document.context,
                                   tags: document.tags.joined(separator: ", "),
                                   collectionIDs: Set(document.collectionIDs)),
            isCurrent: { [weak store, weak document] in
                guard let store, let document else { return false }
                return store.isInLibrary(document)
            }))
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    // Says when typing was recovered, and offers a retry when what was kept cannot be
                    // opened. Reading it takes a moment each time the editor opens; that is not announced.
                    if draft.loaded || draft.error != nil { draftNotice(draft) }
                    conflictSection
                    Group {
                        Section {
                            TextField("Title", text: $draft.fields.title)
                        } header: {
                            Text("Title")
                        } footer: {
                            Text("Leave empty to use the file name, “\(PDFLibraryPath.defaultTitle(for: document.relativePath))”. Changing the title does not rename the file.")
                        }
                        Section("Notes") {
                            // Each field is named for what it holds, and the hint is only its placeholder. The title is
                            // not drawn, because the header above says it. iOS does not report a text field's title as
                            // its accessibility name, so the name is set as the accessibility label too.
                            TextField("Notes", text: $draft.fields.context, prompt: Text("What will help you find this later?"), axis: .vertical)
                                .lineLimit(3...8).labelsHidden().accessibilityLabel("Notes")
                                .accessibilityIdentifier("editor.notes")
                        }
                        Section {
                            TextField("Tags", text: $draft.fields.tags, prompt: Text("Taxes, 2025")).labelsHidden().accessibilityLabel("Tags")
                        } header: {
                            Text("Tags")
                        } footer: {
                            Text("Separate tags with commas.")
                        }
                        // Always shown, so a library with no collections yet can make its first one here.
                        Section("Collections") {
                            ForEach(store.activeCollections, id: \.id) { collection in
                                Toggle(collection.name, isOn: Binding(
                                    get: { draft.fields.collectionIDs.contains(collection.id) },
                                    set: {
                                        if $0 { draft.fields.collectionIDs.insert(collection.id) }
                                        else { draft.fields.collectionIDs.remove(collection.id) }
                                    }))
                            }
                            Button("New collection…", systemImage: "folder.badge.plus") { namingCollection = true }
                                .accessibilityIdentifier("editor.newCollection")
                        }
                    }
                    .disabled(!isReady || (saved && !closing))
                    if let saveError { Section { Label(saveError, systemImage: "exclamationmark.triangle") } }
                }
                .formStyle(.grouped)
                // The choice is at the top of the form, which may be scrolled out of sight
                // when Save is pressed.
                .onChange(of: conflicts.isEmpty) { _, none in
                    if !none { proxy.scrollTo(Self.conflictsID, anchor: .top) }
                }
            }
            .navigationTitle("Edit")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(!isReady || !conflicts.isEmpty)
                }
            }
        }
        .task { await draft.load() }
        // Closing any other way than Save or Discard changes keeps what was typed.
        .onDisappear { Task { await draft.close() } }
        // Writes what was typed to this device a moment after each change.
        .onChange(of: draft.fields) { draft.changed() }
        .protectDraft(hasChanges, attempt: cancel)
        .confirmationDialog("Discard these changes?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Keep editing", role: .cancel) { }
            Button("Discard changes", role: .destructive) { finishAndClose() }
        }
        // The collection is made at once, as it is from the sidebar, and is switched on here.
        // This PDF joins it only when Save saves the fields; after Discard changes the
        // collection stays, with no PDFs in it.
        .sheet(isPresented: $namingCollection) {
            CollectionNameSheet(store: store) { draft.fields.collectionIDs.insert($0.id) }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
    }

    private func cancel() {
        guard !closing else { return }
        if hasChanges { confirmingDiscard = true }
        else { dismiss() }
    }

    private func save() {
        guard !closing, conflicts.isEmpty else { return }
        if !saved {
            // The baseline is what the fields started from when the typing began. Typing kept
            // from an earlier time is compared with those values, so a field that has changed
            // since is reported here instead of being replaced.
            guard let changedElsewhere = store.update(document, baseline: draft.metadataBaseline,
                                                       edited: draft.fields.metadata) else {
                saveError = store.errorMessage ?? "Your changes could not be saved. Try again."
                return
            }
            saveError = nil
            guard changedElsewhere.isEmpty else {
                // Nothing was saved. The user chooses for each of these fields, then saves again.
                conflicts = changedElsewhere
                return
            }
            saved = true
        }
        finishAndClose()
    }

    // MARK: Fields that changed elsewhere

    /// Shown after Save finds fields that were typed in here and have also changed elsewhere
    /// since the typing began. For each it gives the value saved now and the one typed, and
    /// the choice between them. The fields below stay as typed, and can still be changed.
    @ViewBuilder private var conflictSection: some View {
        let fields = MetadataEdit.Field.allCases.filter(conflicts.contains)
        if !fields.isEmpty {
            let names = fields.map(\.displayName).joined(separator: ", ")
            Section {
                Label("These changed elsewhere while you were editing: \(names). Choose Use current or Keep my edit for each, then Save.",
                      systemImage: "exclamationmark.triangle")
                    .id(Self.conflictsID)
                ForEach(fields) { field in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(field.displayName).font(.headline)
                        // The whole value, selectable, so that part of one can be copied into the other.
                        Text("Current: " + conflictText(field, typed: false)).textSelection(.enabled)
                        Text("Your edit: " + conflictText(field, typed: true)).textSelection(.enabled)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 20) { resolutionButtons(field) }
                            VStack(alignment: .leading, spacing: 10) { resolutionButtons(field) }
                        }
                        // Without a style of their own, a tap anywhere in the row presses both buttons.
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    @ViewBuilder private func resolutionButtons(_ field: MetadataEdit.Field) -> some View {
        Button("Use current") { resolve(field, keepingEdit: false) }
        Button("Keep my edit") { resolve(field, keepingEdit: true) }
    }

    /// Makes the user's choice for one field. Either way the field is compared with the value
    /// saved now from here on, so Save does not report the same change again; Use current
    /// also puts that value in the field, in place of what was typed there.
    private func resolve(_ field: MetadataEdit.Field, keepingEdit: Bool) {
        draft.resolve(field, current: currentFields, keepDraft: keepingEdit)
        conflicts.remove(field)
    }

    /// What Save would save for one field: the value saved now, or the one typed here.
    private func conflictText(_ field: MetadataEdit.Field, typed: Bool) -> String {
        let current = currentFields.metadata
        let value = typed ? draft.fields.metadata : current
        switch field {
        case .title:
            return value.title.isEmpty
                ? "The file name, “\(PDFLibraryPath.defaultTitle(for: document.relativePath))”" : value.title
        case .context:
            return value.context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "No notes" : value.context
        case .tags:
            return value.tags.isEmpty ? "No tags" : value.tags.joined(separator: ", ")
        case .collections:
            let ids = store.editorCollectionIDs(value.collectionIDs, current: current.collectionIDs)
            let names = store.collections.filter { ids.contains($0.id) }.map(\.name)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            return names.isEmpty ? "No collections" : names.joined(separator: ", ")
        }
    }

    /// Removes the kept typing and then closes, after Save has saved it or the user chose
    /// Discard changes. If it cannot be removed the editor stays open and says so, so that
    /// the same typing is not offered again the next time.
    private func finishAndClose() {
        guard !closing else { return }
        closing = true
        Task {
            if await draft.finish() { dismiss() } else { closing = false }
        }
    }
}
