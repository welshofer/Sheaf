import SwiftUI
import UniformTypeIdentifiers
import CoreSpotlight
import SheafCore

/// One expandable library tree and one reader on every device. Compact devices
/// show either the tree or the reader without a collection/member drill-down.
struct SheafLibraryView: View {
    let session: SheafSession
    private var store: PDFLibraryStore { session.store }
    private var indexer: PDFLibraryIndexer { session.indexer }

    @Environment(\.horizontalSizeClass) private var sizeClass
    /// This window's own. Hide, Show, Rename File, and Move to Trash are handed it, so each is
    /// undone in the window where it was done.
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("sheafSort") private var sort = SheafSort.newest
    @State private var readingExpanded = false
    @State private var showingPassages = false
    @State private var expandedScopes: Set<SheafScope> = []
    @State private var selectedRow: LibraryTreeRowID?
    @State private var selectedID: UUID?
    /// The rows chosen together on the Mac with Command or Shift. It counts only while it
    /// holds `selectedRow`: choosing a row any other way leaves just that row chosen.
    @State private var chosenRows: Set<LibraryTreeRowID> = []
    /// The branch whose PDFs fill the reader's place while no PDF is open.
    @State private var shownScope = SheafScope.all
    @AppStorage("sheafOverviewLayout") private var overviewLayout = SheafOverviewLayout.covers
    /// Whether the reader in this window has put its controls away.
    @State private var readerChrome = ReaderChrome()
    /// The exact files named by this window’s Move to Trash question.
    @State private var trashingFiles: [PDFLibraryStore.FileActionTarget] = []
    /// The hidden PDFs the user is asked about showing again together.
    @State private var showingAgain: [PDFRecord] = []
    @State private var pageHint: Int?
    /// The search text whose result gave `pageHint`. Nil when the PDF was not chosen from a search result.
    @State private var searchQuery: String?
    @State private var pageRequest = UUID()
    /// Changes when the library has to be shown over an open PDF for a request from outside.
    @State private var leaveReaderRequest = UUID()
    @State private var readingPosition = SheafReadingPosition()
    @State private var columns = NavigationSplitViewVisibility.all
    /// False from when a PDF is opened until the user asks for the library beside it.
    /// While it is false and a PDF is open, the library stays closed.
    @State private var libraryWanted = true
    /// How many times the library has been closed again since the last PDF was opened.
    @State private var libraryClosures = 0
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
    /// The outline of the library as last built, shared by the sidebar and the covers beside it.
    @State private var outlineMemo = SheafOutlineMemo()
    @State private var query = ""
    @State private var librarySearch = LibrarySearch()
    @State private var choosingFolder = false
    @State private var confirmingFolderSwitch = false
    @State private var showingSettings = false
    @State private var addingCollection = false
    /// The file picker for Add PDFs is open.
    @State private var addingPDFs = false
    @State private var renaming: PDFLibraryStore.CollectionTarget?
    @State private var deleting: PDFLibraryStore.CollectionTarget?
    @State private var editingDocument: PDFRecord?
    /// The PDF whose file is being renamed, and the name typed for it so far.
    @State private var renamingFile: PDFLibraryStore.FileActionTarget?
    @State private var newFileName = ""
    @State private var scanning = false
    @State private var revealedScope: SheafScope?
    @State private var revealRequest = UUID()
    /// The store's folder revision when no folder scan was last seen running: as
    /// this view appeared, or as a scan ended. Nil when the view appeared during
    /// a scan that has not ended. The store counts the PDFs waiting in iCloud as
    /// a scan ends, so its count says nothing yet about a folder chosen since.
    @State private var scannedFolderRevision: Int?

    /// The identity of the search task. Changes to the library and to the text read from it
    /// are not part of it: reading changes them once for every PDF, and each change would
    /// cancel a search that is waiting or running. They are reported to `librarySearch` instead.
    private struct SearchRequest: Hashable {
        let query: String
        /// Advances when the library changed while no search was waiting or running.
        let refresh: Int
    }

    /// The library's tags that complete the #word the search text ends in. The library's tags are
    /// read only while such a word is being typed, and once for each saved change, not for each letter.
    private var tagSuggestions: [SearchSuggestions.TagCompletion] { store.tagCompletions(for: query) }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { !trimmedQuery.isEmpty }
    private var needsFolder: Bool { store.folderName == nil && store.documents.isEmpty }
    /// How many PDFs the empty Library and the reader pane say are in iCloud: the
    /// store's count, or none while a newly chosen folder is first scanned, when
    /// that count is still the earlier folder's.
    private var notDownloaded: Int {
        SheafOutline.notDownloadedToSay(store.waitingPaths.count, isScanning: store.isScanningFolder,
                                        folderRevision: store.folderRevision, scannedRevision: scannedFolderRevision)
    }

    var body: some View {
        Group {
            if !session.isReady {
                ProgressView("Opening your library…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if needsFolder {
                SheafWelcome(error: store.folderError, sharedItems: session.sharedItemsMessage) { choosingFolder = true }
            } else {
                NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $preferredCompactColumn) {
                    sidebar.navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 380)
                        #if os(iOS)
                        .toolbar(removing: selectedID != nil ? .sidebarToggle : nil)
                        #endif
                } detail: {
                    detail
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .environment(readerChrome)
        #if os(iOS)
        // Asked for here, at the window's root: asked for from inside a split view's
        // column, the status bar stays. Only while a PDF is open with its controls away.
        .statusBarHidden(readerChrome.controlsHidden && selectedID != nil)
        .persistentSystemOverlays(readerChrome.controlsHidden && selectedID != nil ? .hidden : .automatic)
        #endif
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task {
                if await store.connectFolder(url) {
                    session.indexer.start()
                    await session.addSharedItems()
                }
            }
        }
        .onChange(of: columns) { keepLibraryClosed() }
        .onChange(of: sizeClass) { keepLibraryClosed() }
        .onChange(of: store.isScanningFolder, initial: true) { _, isScanningFolder in
            // The store counts the PDFs waiting in iCloud as a scan ends, in the folder chosen then.
            if !isScanningFolder { scannedFolderRevision = store.folderRevision }
        }
        .confirmationDialog("Choose a different folder?", isPresented: $confirmingFolderSwitch, titleVisibility: .visible) {
            Button("Choose a different folder…") { choosingFolder = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("PDFs that are not found in the new folder stay in Sheaf, marked No longer in the folder, with their titles, notes, tags, and collections kept. A PDF with the same name and place in the new folder is treated as the same PDF. Nothing in either folder changes.")
        }
        .alert("Sheaf", isPresented: Binding(get: { store.errorMessage != nil },
                                             set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .alert("Rename file", isPresented: Binding(get: { renamingFile != nil }, set: { if !$0 { renamingFile = nil } }),
               presenting: renamingFile) { document in
            TextField("File name", text: $newFileName)
            Button("Rename") {
                let name = newFileName
                Task { await store.renameFile(document, to: name, undoManager: undoManager) }
            }
            .disabled(newFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { }
        } message: { document in
            Text("Renames “\(document.filename)” in your folder. Your title, notes, tags, and collections stay with it.")
        }
        .confirmationDialog(trashingFiles.count == 1 ? "Move this PDF to the Trash?"
                            : "Move \(trashingFiles.count.formatted()) PDFs to the Trash?",
                            isPresented: Binding(get: { !trashingFiles.isEmpty }, set: { if !$0 { trashingFiles = [] } }),
                            titleVisibility: .visible, presenting: trashingFiles) { documents in
            Button("Move to Trash", role: .destructive) {
                Task {
                    let moved = await store.moveFilesToTrash(documents, undoManager: undoManager)
                    if let id = selectedID, moved.contains(id) { selectedID = nil; selectedRow = nil }
                    chosenRows = chosenRows.filter { !moved.contains($0.documentID) }
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: { documents in
            if documents.count == 1, let document = documents.first {
                Text("“\(document.filename)” leaves your folder and goes to the Trash, where you can put it back. Sheaf keeps its title, notes, tags, and collections under Hidden; if you put the file back, choose Show in Sheaf again there.")
            } else {
                Text("These \(documents.count.formatted()) files leave your folder and go to the Trash, where you can put them back. Sheaf keeps their titles, notes, tags, and collections under Hidden; if you put a file back, choose Show in Sheaf again there.")
            }
        }
        .confirmationDialog(showingAgain.count == 1 ? "Show this PDF in Sheaf again?"
                            : "Show \(showingAgain.count.formatted()) PDFs in Sheaf again?",
                            isPresented: Binding(get: { !showingAgain.isEmpty }, set: { if !$0 { showingAgain = [] } }),
                            titleVisibility: .visible, presenting: showingAgain) { documents in
            Button("Show Again") {
                // One step to undo, where there is an Undo.
                undoManager?.beginUndoGrouping()
                for document in documents { store.unhide(document, undoManager: undoManager) }
                undoManager?.endUndoGrouping()
                showingAgain = []
            }
            Button("Cancel", role: .cancel) { showingAgain = [] }
        } message: { documents in
            if documents.contains(where: \.isMissing) {
                Text("Show Again changes only Sheaf. It can’t restore missing files to your folder.")
            } else {
                Text("The PDFs return to the Library, search, and their collections. The files stay in your folder.")
            }
        }
        .sheet(item: $editingDocument) { document in
            // Not for a PDF forgotten while the editor is open: its tags can no longer be read.
            if store.isInLibrary(document) { SheafMetadataEditor(store: store, document: document) }
        }
        // On the Mac, Settings is a window of its own, so Start Over or Remove PDFs No Longer in
        // the Folder… can forget a PDF while its editor or a question about it is open here.
        .onChange(of: store.revision) { closeStalePresentations() }
        .onChange(of: store.folderRevision) { closeStalePresentations() }
        .onChange(of: session.openRequest, initial: true) { show(session.openRequest) }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            // A PDF chosen in the system's search.
            guard let text = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String, let id = UUID(uuidString: text) else { return }
            show(.document(id))
        }
        #if os(iOS)
        .sheet(isPresented: $showingSettings) {
            NavigationStack {
                SheafSettingsView(session: session)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingSettings = false } } }
            }
        }
        .fullScreenCover(isPresented: $scanning) {
            DocumentScanner(onSave: { url in
                let earlier = store.errorMessage
                let name = "Scan " + Date.now.formatted(date: .abbreviated, time: .shortened)
                let outcome = await session.addScan(from: url, suggestedName: name)
                if case .added(let added) = outcome {
                    expandedScopes.insert(.all)
                    selectDocument(added.id)
                    session.indexer.start()
                }
                guard !outcome.isSafe else { return nil }
                let message = store.errorMessage
                store.errorMessage = earlier
                return message != earlier ? (message ?? "Try saving again.") : "Check folder access and available space, then try again."
            }, onFailure: { error in
                scanning = false
                store.errorMessage = error.localizedDescription
            }, onCancel: { scanning = false })
            .ignoresSafeArea()
        }
        #endif
    }

    // MARK: Library tree

    private var sidebar: some View {
        ScrollViewReader { proxy in
            Group {
                #if os(macOS)
                List(selection: treeMultiSelection) {
                    if isSearching { searchContents }
                    else { treeContents }
                }
                .focused($listIsFocused)
                .onKeyPress(.return) {
                    // Return renames the one chosen PDF, as it does a file in Finder.
                    guard let document = actionDocuments.first, actionDocuments.count == 1, !document.isMissing else { return .ignored }
                    beginRenaming(document)
                    return .handled
                }
                .onKeyPress(.space) {
                    guard let reader, reader.canRead else { return .ignored }
                    reader.quickLook()
                    return .handled
                }
                .dropDestination(for: URL.self) { urls, _ in addPDFs(urls) }
                .focusedSceneValue(\.sheafLibrary, libraryActions)
                #else
                List(selection: treeSelection) {
                    if isSearching { searchContents }
                    else { treeContents }
                }
                #endif
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 30)
            .task(id: revealRequest) {
                guard let revealedScope else { return }
                await Task.yield()
                proxy.scrollTo(revealedScope.treeID, anchor: .top)
            }
        }
        .navigationTitle("Sheaf")
        .searchable(text: $query, prompt: "Search titles, tags, and text")
        // While a #word is being typed, the tags that begin with it. Choosing one completes the filter.
        .searchSuggestions {
            ForEach(tagSuggestions) { suggestion in
                Label("#" + suggestion.tag, systemImage: "number")
                    .searchCompletion(suggestion.completion)
                    .accessibilityIdentifier("library.search.tag." + suggestion.tag)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            #if os(iOS)
            SheafStatus(session: session, chooseFolder: { choosingFolder = true }, openSettings: { showingSettings = true })
            #else
            SheafStatus(session: session) { choosingFolder = true }
            #endif
        }
        .toolbar { libraryToolbar }
        // On the sidebar, apart from the folder chooser on the window: one view takes one importer.
        .fileImporter(isPresented: $addingPDFs, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { addPDFs(urls) }
        }
        .task(id: SearchRequest(query: trimmedQuery, refresh: librarySearch.refresh)) {
            await librarySearch.runWithCoverage(trimmedQuery) { await indexer.searchWithCoverage($0) }
        }
        .onChange(of: store.revision) { librarySearch.libraryChanged() }
        .onChange(of: indexer.searchRevision) { librarySearch.libraryChanged() }
        .sheet(isPresented: $showingPassages) {
            SheafSavedPassages(store: store) { id, page in
                showingPassages = false
                openReadingPlace(id, page: page)
            }
        }
        .sheet(isPresented: $addingCollection) {
            CollectionNameSheet(store: store) { showScope(.collection($0.id)) }
        }
        .sheet(item: $renaming) { collection in
            CollectionNameSheet(store: store, renaming: collection)
        }
        .confirmationDialog("Delete this collection?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { target in
            Button("Delete collection", role: .destructive) {
                if let current = store.activeCollection(matching: target), store.deleteCollection(current) {
                    expandedScopes.remove(.collection(target.id))
                }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: { target in
            Text("The PDFs in “\(target.name)” stay in your library and in your folder.")
        }
    }

    @ViewBuilder private var treeContents: some View {
        // Every branch's PDFs, and whether a shown PDF has saved passages, from one walk over the
        // library, kept until the library changes.
        let outline = outlineMemo.outline(store: store, indexer: indexer, sort: sort)
        Section {
            branch(.all, title: "Library", image: "square.grid.2x2", in: outline)
            SheafContinueReading(reading: session.reading, store: store, expanded: $readingExpanded,
                                 open: openReadingPlace)
            if outline.hasVisiblePassages {
                Button("Saved Passages", systemImage: "bookmark") { showingPassages = true }
                    .buttonStyle(.plain)
                    .selectionDisabled()
                    .accessibilityIdentifier("library.passages")
            }
            branch(.recent, title: "Recent", image: "clock", in: outline)
            branch(.needsAttention, title: "Needs attention", image: "exclamationmark.circle", in: outline) {
                // The PDFs listed here that could not be read, sent back together.
                let failed = outline.members(of: .needsAttention).filter { $0.processingState == .failed && !$0.isMissing }
                if !failed.isEmpty {
                    Button(failed.count == 1 ? "Read 1 PDF again" : "Read \(failed.count.formatted()) PDFs again",
                           systemImage: "arrow.clockwise") {
                        for document in failed { indexer.retry(document) }
                    }
                }
            }
            // Only while the folder holds copies: PDFs whose contents are the same as another's.
            if !outline.members(of: .duplicates).isEmpty {
                branch(.duplicates, title: "Duplicates", image: "doc.on.doc", in: outline)
            }
        }
        Section("Smart collections") {
            if indexer.smartCollections.isEmpty {
                // Promise collections only while reading or grouping is still to come.
                Group {
                    if indexer.isPaused || !indexer.isSettled || store.documents.isEmpty {
                        Text("Collections appear as Sheaf reads your PDFs.")
                    } else if indexer.hiddenTopics.isEmpty {
                        Text("No shared topics yet. Collections appear when several PDFs share a keyword.")
                    } else {
                        Text("No automatic collections are shown. Hidden ones can be shown again in Settings.")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .selectionDisabled()
            }
            ForEach(indexer.smartCollections) { topic in
                branch(.topic(topic.id), title: topic.name, image: "sparkles", in: outline) {
                    Button("Hide this collection", systemImage: "eye.slash") {
                        expandedScopes.remove(.topic(topic.id))
                        indexer.hideTopic(topic.id)
                    }
                }
            }
        }
        Section("Collections") {
            ForEach(store.activeCollections, id: \.id) { collection in
                branch(.collection(collection.id), title: collection.name, image: "folder", in: outline) {
                    Button("Rename", systemImage: "pencil") { renaming = store.collectionTarget(for: collection) }
                    Button("Archive", systemImage: "archivebox") {
                        expandedScopes.remove(.collection(collection.id))
                        store.setArchived(true, for: collection)
                    }
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = store.collectionTarget(for: collection) }
                }
            }
            Button("New collection", systemImage: "folder.badge.plus") { addingCollection = true }
                .selectionDisabled()
            if !store.archivedCollections.isEmpty {
                // Archive takes a collection out of this list at once, and Settings is
                // the only place it can be restored, so the count leads there.
                let archived = store.archivedCollections.count
                let line = archived == 1 ? "1 archived collection is in Settings"
                                         : "\(archived.formatted()) archived collections are in Settings"
                // A sidebar row draws a label's title in the primary color whatever
                // the row's style is, so the title carries the secondary style itself.
                let label = Label { Text(line).foregroundStyle(.secondary) } icon: { Image(systemName: "archivebox") }
                Group {
                    #if os(macOS)
                    SettingsLink { label }
                    #else
                    Button { showingSettings = true } label: { label }
                    #endif
                }
                .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                .accessibilityHint("Opens Settings, where archived collections can be restored")
                .selectionDisabled()
                .accessibilityIdentifier("library.archivedCollections")
            }
        }
        Section {
            branch(.hidden, title: "Hidden", image: "eye.slash", in: outline) {
                // Every hidden PDF at once, after a confirmation. The files were never touched.
                let hidden = outline.members(of: .hidden)
                if !hidden.isEmpty {
                    Button(hidden.count == 1 ? "Show 1 PDF in Sheaf Again…" : "Show \(hidden.count.formatted()) PDFs in Sheaf Again…",
                           systemImage: "eye") { showingAgain = hidden }
                }
            }
        }
    }

    private func branch(_ scope: SheafScope, title: String, image: String, in outline: SheafOutline) -> some View {
        branch(scope, title: title, image: image, in: outline, menu: Optional<() -> EmptyView>.none)
    }

    /// `menu` is the branch's own context menu. It is attached to the branch's
    /// header row, never to the PDF rows under it, which keep their own menu. On
    /// the Mac a menu attached to the whole disclosure group is shown for every
    /// row in it, and took the place of each PDF's own menu.
    private func branch<MenuItems: View>(_ scope: SheafScope, title: String, image: String, in outline: SheafOutline,
                                         @ViewBuilder menu: @escaping () -> MenuItems) -> some View {
        branch(scope, title: title, image: image, in: outline, menu: Optional(menu))
    }

    /// The branch's PDFs come from `outline`, which holds every branch's, so
    /// drawing a branch does not go through the library again.
    @ViewBuilder private func branch<MenuItems: View>(_ scope: SheafScope, title: String, image: String,
                                                      in outline: SheafOutline, menu: (() -> MenuItems)?) -> some View {
        let members = outline.members(of: scope)
        let count = members.count == 1 ? "1 PDF" : members.count.formatted() + " PDFs"
        #if os(macOS)
        DisclosureGroup(isExpanded: Binding(get: { expandedScopes.contains(scope) }, set: { setExpanded($0, scope: scope) })) {
            if expandedScopes.contains(scope) {
                if members.isEmpty { branchEmptyState(scope).selectionDisabled() }
                ForEach(members, id: \.id) { document in
                    documentRow(LibraryTreeRowID(branchID: scope.treeID, documentID: document.id), scope: scope)
                }
            }
        } label: {
            let header = Button { chooseBranch(scope) } label: {
                HStack {
                    Label(title, systemImage: image).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(members.count.formatted()).font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(count)
            .accessibilityHint(expandedScopes.contains(scope) ? "Collapses this list and shows its PDFs beside it"
                                                              : "Expands this list and shows its PDFs beside it")
            .accessibilityIdentifier("library.branch." + scope.treeID)
            if let menu { header.contextMenu(menuItems: menu) } else { header }
        }
        // The header is a row the list can show as chosen, with the system's own highlight.
        .tag(headerRow(scope))
        .id(scope.treeID)
        #else
        // One button row per branch, with its PDFs as sibling rows below it, so the
        // header is a single accessibility element naming the branch and its state.
        let expanded = expandedScopes.contains(scope)
        let header = Button { chooseBranch(scope) } label: {
            HStack(spacing: 8) {
                Label(title, systemImage: image).lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                Spacer(minLength: 4)
                Text(members.count.formatted()).font(.caption).foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(count + (expanded ? ", expanded" : ", collapsed"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { chooseBranch(scope) }
        .accessibilityIdentifier("library.branch." + scope.treeID)
        .id(scope.treeID)
        Group { if let menu { header.contextMenu(menuItems: menu) } else { header } }
            .tag(headerRow(scope))
        if expanded {
            Group {
                if members.isEmpty { branchEmptyState(scope).selectionDisabled() }
                ForEach(members, id: \.id) { document in
                    documentRow(LibraryTreeRowID(branchID: scope.treeID, documentID: document.id), scope: scope)
                }
            }
            .padding(.leading, 22)
        }
        #endif
    }

    private func setExpanded(_ expanded: Bool, scope: SheafScope) {
        if expanded { expandedScopes.insert(scope) }
        else {
            expandedScopes.remove(scope)
            if let row = selectedRow, row.branchID == scope.treeID, row.documentID != Self.headerID { selectedRow = nil }
        }
        // Disclosing a branch never changes or closes the open PDF; choosing its header does.
    }

    /// Choosing a branch's header opens or closes its list and, where the reader's
    /// place is on screen beside the sidebar, shows the branch's PDFs there. That
    /// closes the open PDF; its page is remembered for when it is opened again.
    /// On iPhone only the list opens or closes, and the open PDF stays open.
    private func chooseBranch(_ scope: SheafScope) {
        setExpanded(!expandedScopes.contains(scope), scope: scope)
        showBranch(scope)
        closeLibraryForWhatWasChosen()
    }

    /// Whatever is chosen in the sidebar, a PDF or a branch, fills the window: the sidebar
    /// closes, and stays closed until the user asks for it with the button that opens it.
    private func closeLibraryForWhatWasChosen() {
        #if os(iOS)
        guard sizeClass != .compact else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            preferredCompactColumn = .detail
            columns = .detailOnly
        }
        libraryWanted = false
        libraryClosures = 0
        #endif
    }

    /// Shows a branch's PDFs in the reader's place and marks its header as the chosen row.
    private func showBranch(_ scope: SheafScope) {
        shownScope = scope
        guard sizeClass != .compact else { return }
        selectedID = nil
        selectedRow = headerRow(scope)
        chosenRows = []
    }

    /// The document id of a row that is a branch's header, not a PDF.
    private static let headerID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private func headerRow(_ scope: SheafScope) -> LibraryTreeRowID {
        LibraryTreeRowID(branchID: scope.treeID, documentID: Self.headerID)
    }

    /// The row the sidebar shows as chosen: the open PDF's row, or the header of the
    /// branch whose PDFs fill the reader's place while no PDF is open.
    private var currentRow: LibraryTreeRowID? {
        if let selectedRow { return selectedRow }
        return selectedID == nil && sizeClass != .compact ? headerRow(shownScope) : nil
    }

    private func scope(withTreeID id: String) -> SheafScope? {
        let fixed: [SheafScope] = [.all, .recent, .needsAttention, .hidden, .duplicates]
        return (fixed + indexer.smartCollections.map { .topic($0.id) } + store.activeCollections.map { .collection($0.id) })
            .first { $0.treeID == id }
    }

    /// A branch's name, or nil once the branch is no longer in the sidebar.
    private func name(of scope: SheafScope) -> String? {
        switch scope {
        case .all: "Library"
        case .recent: "Recent"
        case .needsAttention: "Needs attention"
        case .duplicates: "Duplicates"
        case .hidden: "Hidden"
        case .topic(let id): indexer.smartCollections.first { $0.id == id }?.name
        case .collection(let id): store.activeCollections.first { $0.id == id }?.name
        }
    }

    @ViewBuilder private func branchEmptyState(_ scope: SheafScope) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            switch scope {
            case .all:
                // PDFs still in iCloud are said ahead of the spinner, so the text
                // stays put through the repeat scans that follow Download. The
                // status line under the sidebar keeps the only Download button.
                let waiting = notDownloaded
                if store.isScanningFolder && waiting == 0 { ProgressView("Looking for PDFs…").controlSize(.small) }
                else {
                    let text = SheafOutline.libraryEmptyText(notDownloaded: waiting)
                    Label(text.title, systemImage: waiting == 0 ? "tray" : "icloud")
                    Text(text.line).foregroundStyle(.secondary)
                }
            case .recent: Label("No PDFs added in the last week", systemImage: "tray")
            case .needsAttention: Label("Nothing needs attention", systemImage: "checkmark.circle")
            case .duplicates: Label("No PDF in your folder is a copy of another", systemImage: "checkmark.circle")
            case .hidden:
                Label("Nothing hidden", systemImage: "eye.slash")
                Text("Hidden PDFs stay in your folder.").foregroundStyle(.secondary)
            case .topic: Label("No matching PDFs", systemImage: "tray")
            case .collection:
                Label("No PDFs in this collection", systemImage: "tray")
                Text("Add a PDF with Add to collection in its row's menu.").foregroundStyle(.secondary)
            }
        }
        .font(.caption).padding(.vertical, 6)
    }

    /// Visible PDFs still in the folder whose text is queued or being read.
    private var unreadPDFCount: Int { indexer.unreadCount }

    private func unreadSentence(_ count: Int) -> String {
        count == 1 ? "The text of 1 PDF has not been read yet."
                   : "The text of \(count.formatted()) PDFs has not been read yet."
    }

    /// Why a search may be incomplete: PDFs not read yet, and read PDFs whose text is not in the search cache yet.
    private func searchGapSentence(unread: Int, preparing: Int) -> String {
        let preparingSentence = preparing == 1 ? "Search is still being prepared for 1 PDF."
                                               : "Search is still being prepared for \(preparing.formatted()) PDFs."
        return [unread > 0 ? unreadSentence(unread) : nil, preparing > 0 ? preparingSentence : nil]
            .compactMap { $0 }.joined(separator: " ")
    }

    private var searchResults: LibrarySearch.Results? {
        librarySearch.results(for: trimmedQuery, in: store)
    }

    @ViewBuilder private var searchContents: some View {
        let message = SearchQuery(trimmedQuery).validationMessage
        let hits = message == nil ? searchResults?.hits : nil
        Section(SheafOutline.searchResultsTitle(count: hits?.count)) {
            if let message {
                Label(message, systemImage: "magnifyingglass").font(.callout).selectionDisabled()
            } else if let hits {
                let unread = unreadPDFCount, preparing = indexer.searchCacheMissingCount
                let failed = searchResults?.pageSearchFailed == true
                if failed {
                    Label("Couldn’t search PDF text. Results include only library details.", systemImage: "exclamationmark.triangle")
                        .font(.callout).selectionDisabled()
                    Button("Retry Search") {
                        #if DEBUG && (os(macOS) || targetEnvironment(simulator))
                        indexer.simulatePageSearchFailure = false
                        #endif
                        librarySearch.libraryChanged()
                    }
                    .accessibilityIdentifier("library.search.retry")
                    .selectionDisabled()
                }
                if hits.isEmpty && !failed {
                    if unread > 0 || preparing > 0 {
                        Text("No PDFs match “\(trimmedQuery)” yet. \(searchGapSentence(unread: unread, preparing: preparing))").foregroundStyle(.secondary).selectionDisabled()
                        if indexer.isPaused {
                            Button("Resume reading") { indexer.resume() }.selectionDisabled()
                        }
                    } else {
                        Text("No PDFs match “\(trimmedQuery)”.").foregroundStyle(.secondary).selectionDisabled()
                    }
                }
                ForEach(hits) { hit in
                    documentRow(LibraryTreeRowID(branchID: "search", documentID: hit.id), hit: hit)
                }
                if failed || !hits.isEmpty, unread > 0 || preparing > 0 {
                    Text(searchGapSentence(unread: unread, preparing: preparing)).font(.caption).foregroundStyle(.secondary).selectionDisabled()
                    if preparing > 0, indexer.isPaused {
                        Button("Resume reading") { indexer.resume() }.selectionDisabled()
                    }
                }
            } else {
                ProgressView("Searching…").controlSize(.small).selectionDisabled()
            }
            Button("Browse collections", systemImage: "sidebar.left") { query = "" }.selectionDisabled()
        }
    }

    @ViewBuilder private func documentRow(_ row: LibraryTreeRowID, scope: SheafScope? = nil, hit: SearchHit? = nil) -> some View {
        if let document = store.document(row.documentID) {
            // The collection this row is listed under, when its branch is a collection's.
            let listedIn = listedCollection(scope)
            Group {
                #if os(macOS)
                rowLabel(document, hit: hit)
                    .simultaneousGesture(TapGesture().onEnded {
                        // Command and Shift add to what is chosen; the list's own selection handles those.
                        guard NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty else { return }
                        selectRow(row)
                    })
                    .onDrag { store.dragProvider(for: document) }
                #else
                Button { selectRow(row) } label: { rowLabel(document, hit: hit) }
                    .buttonStyle(.plain)
                #endif
            }
            .tag(row)
            .selectionDisabled(false)
            .contextMenu {
                #if os(macOS)
                let together = effectiveRows.contains(row) ? actionDocuments : [document]
                #else
                let together = [document]
                #endif
                if together.count > 1 { batchMenu(together) } else { documentMenu(document, listedIn: listedIn) }
            }
            // The first button is the one a full swipe chooses: inside a collection that
            // takes the PDF out of the collection, and Hide is the second button.
            .swipeActions(edge: .trailing) {
                if let listedIn { removeFromCollectionButton(document, listedIn) }
                hideButton(document)
            }
            .accessibilityIdentifier("library.document." + document.filename)
        }
    }

    /// What can be done with one PDF, from its row or from its cover.
    @ViewBuilder private func documentMenu(_ document: PDFRecord, listedIn: PDFCollectionRecord?) -> some View {
        Button("Edit title, notes, tags, and collections", systemImage: "pencil") {
            editingDocument = document
        }
        if !store.activeCollections.isEmpty {
            Menu("Add to collection", systemImage: "folder.badge.plus") {
                ForEach(store.activeCollections, id: \.id) { collection in
                    Toggle(collection.name, isOn: Binding(
                        get: { document.collectionIDs.contains(collection.id) },
                        set: { store.setCollectionMembership($0, of: document, in: collection) }))
                }
            }
        }
        if let listedIn { removeFromCollectionButton(document, listedIn) }
        #if os(macOS)
        Divider()
        Button("Show in Finder", systemImage: "folder") { showInFinder(document) }
            .disabled(document.isMissing)
        Button("Open in Default PDF App", systemImage: "arrow.up.forward.app") { openInDefaultApp([document]) }
            .disabled(document.isMissing)
        #endif
        Button("Rename File…", systemImage: "character.cursor.ibeam") { beginRenaming(document) }
        .disabled(document.isMissing)
        Divider()
        hideButton(document)
        #if os(macOS)
        // Only the Mac has a Trash that every folder's files can be put back from.
        Button("Move to Trash…", systemImage: "trash", role: .destructive) { trashingFiles = store.fileActionTargets(for: [document]) }
            .disabled(document.isMissing)
        #endif
    }

    /// The collection whose branch `scope` is, while it is in the sidebar. Rows
    /// under every other branch, and search results, are listed under none.
    private func listedCollection(_ scope: SheafScope?) -> PDFCollectionRecord? {
        guard case .collection(let id) = scope else { return nil }
        return store.activeCollections.first { $0.id == id }
    }

    /// Takes a PDF out of the one collection its row is listed under. Only that
    /// membership changes: the PDF stays in the library, in its other
    /// collections, and in the folder.
    private func removeFromCollectionButton(_ document: PDFRecord, _ collection: PDFCollectionRecord) -> some View {
        Button("Remove from “\(collection.name)”", systemImage: "folder.badge.minus") {
            store.setCollectionMembership(false, of: document, in: collection)
        }
    }

    @ViewBuilder private func rowLabel(_ document: PDFRecord, hit: SearchHit?) -> some View {
        Group {
            if let hit { SheafHitRow(hit: hit, document: document, query: trimmedQuery) }
            else { SheafDocumentRow(document: document, folder: store.folder) }
        }
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    /// Shows what Spotlight or Shortcuts asked for. A PDF that has since been hidden or
    /// removed is not opened.
    private func show(_ request: SheafOpenRequest?) {
        guard let request else { return }
        session.openRequest = nil
        switch request {
        case .document(let id):
            guard let target = store.document(id), !target.isHidden, !target.isMissing else { return }
            query = ""
            expandedScopes.insert(.all)
            selectedRow = LibraryTreeRowID(branchID: SheafScope.all.treeID, documentID: id)
            selectDocument(id)
        case .search(let text):
            // On iPhone an open PDF covers the library, and has to leave by itself.
            leaveReaderRequest = UUID()
            searchLibrary(text)
        }
    }

    private func beginRenaming(_ document: PDFRecord) {
        guard let target = store.fileActionTargets(for: [document]).first else { return }
        newFileName = PDFLibraryPath.defaultTitle(for: target.relativePath)
        renamingFile = target
    }

    /// A question about several files closes if any of them has changed.
    /// The editor and Show Again belong to the record, even after a rename.
    private func closeStalePresentations() {
        // A rename sheet can contain typing. It explains the change and stays open.
        if let deleting, store.activeCollection(matching: deleting) == nil { self.deleting = nil }
        if let editingDocument, !store.isInLibrary(editingDocument) { self.editingDocument = nil }
        if let renamingFile, !store.isCurrent(renamingFile) { self.renamingFile = nil }
        if !trashingFiles.allSatisfy({ store.isCurrent($0) }) { trashingFiles = [] }
        if !showingAgain.allSatisfy({ store.isInLibrary($0) }) { showingAgain = [] }
    }

    #if os(macOS)
    @FocusedValue(\.sheafReader) private var reader: SheafReaderActions?
    /// True while the library list has its window's keyboard focus. It keeps that focus while a
    /// sheet such as Find, or another window, has the keyboard.
    @FocusState private var listIsFocused: Bool
    /// True while this window has the keyboard, with no sheet over it.
    @Environment(\.appearsActive) private var appearsActive

    /// The rows chosen together, or just the one row chosen.
    private var effectiveRows: Set<LibraryTreeRowID> {
        guard let currentRow else { return [] }
        let rows = chosenRows.contains(currentRow) ? chosenRows : [currentRow]
        return rows.filter { $0.branchID != "search" || searchResults?[$0.documentID] != nil }
    }

    /// The PDFs a menu command or a context menu acts on, each once, in library order. The menu bar
    /// asks for them each time the sidebar is drawn, nearly always with a branch's header chosen, so
    /// each is looked up by its ID rather than found by going through the library.
    private var actionDocuments: [PDFRecord] { store.documents(withIDs: Set(effectiveRows.map(\.documentID))) }

    private var treeMultiSelection: Binding<Set<LibraryTreeRowID>> {
        Binding(get: { effectiveRows }, set: { rows in
            chosenRows = rows
            if rows.count == 1, let row = rows.first {
                treeSelection.wrappedValue = row
            } else if rows.isEmpty {
                selectedRow = nil
            } else if selectedRow.map(rows.contains) != true {
                // Several rows chosen and the open PDF's row is not among them:
                // the reader keeps its PDF, and the commands act on the chosen rows.
                selectedRow = rows.first
            }
        })
    }

    /// What the menu bar's commands do with the chosen PDFs. While no row is chosen, as when a PDF
    /// was opened from Continue Reading or Saved Passages, or left open by Collapse All, they act
    /// on the PDF open in the reader.
    private var libraryActions: SheafLibraryActions {
        let openPDF = effectiveRows.isEmpty ? selectedID.flatMap { store.document($0) } : nil
        let documents = openPDF.map { [$0] } ?? actionDocuments
        let present = documents.filter { !$0.isMissing }
        return SheafLibraryActions(
            count: documents.count, presentCount: present.count, allHidden: !documents.isEmpty && documents.allSatisfy(\.isHidden),
            edit: { if let document = documents.first { editingDocument = document } },
            showInFinder: { showInFinder(present) },
            openInDefaultApp: { openInDefaultApp(present) },
            rename: { if let document = present.first { beginRenaming(document) } },
            toggleHidden: { setHidden(!documents.allSatisfy(\.isHidden), documents) },
            moveToTrash: { trashingFiles = store.fileActionTargets(for: present) }, listIsFocused: listIsFocused && appearsActive,
            scan: { Task { await store.scanFolder() } }, canScan: store.folderName != nil && !store.isScanningFolder,
            newCollection: { addingCollection = true }, sort: $sort, overviewLayout: $overviewLayout,
            collapseAll: { expandedScopes.removeAll(); readingExpanded = false; selectedRow = nil },
            addPDFs: { addingPDFs = true }, canAddPDFs: store.folderName != nil)
    }

    private func setHidden(_ hidden: Bool, _ documents: [PDFRecord]) {
        undoManager?.beginUndoGrouping()
        for document in documents {
            if hidden { store.hide(document, undoManager: undoManager) } else { store.unhide(document, undoManager: undoManager) }
        }
        if hidden, documents.count > 1 {
            undoManager?.setActionName(PDFLibraryStore.hideTitle(count: documents.count,
                                                                 includesMissing: documents.contains(where: \.isMissing)))
        }
        undoManager?.endUndoGrouping()
    }

    @ViewBuilder private func batchMenu(_ documents: [PDFRecord]) -> some View {
        let count = documents.count.formatted()
        let present = documents.filter { !$0.isMissing }
        if !store.activeCollections.isEmpty {
            Menu("Add \(count) PDFs to collection", systemImage: "folder.badge.plus") {
                ForEach(store.activeCollections, id: \.id) { collection in
                    Button(collection.name) {
                        for document in documents { store.setCollectionMembership(true, of: document, in: collection) }
                    }
                }
            }
        }
        Divider()
        Button("Show \(present.count.formatted()) in Finder", systemImage: "folder") { showInFinder(present) }
            .disabled(present.isEmpty)
        Divider()
        if documents.allSatisfy(\.isHidden) {
            Button("Show \(count) PDFs in Sheaf again", systemImage: "eye") { setHidden(false, documents) }
        } else {
            Button(PDFLibraryStore.hideTitle(count: documents.count, includesMissing: present.count != documents.count),
                   systemImage: "eye.slash") { setHidden(true, documents) }
        }
        Button("Move \(present.count.formatted()) PDFs to Trash…", systemImage: "trash", role: .destructive) { trashingFiles = store.fileActionTargets(for: present) }
            .disabled(present.isEmpty)
    }

    #else
    @ViewBuilder private func batchMenu(_ documents: [PDFRecord]) -> some View { EmptyView() }
    #endif

    /// Copies PDFs the user dropped or picked into the folder, as shared ones are copied.
    /// Nothing is replaced, and a PDF the library already has is not copied again. The
    /// last one added is opened. Returns false when there is nothing to add or no folder.
    @discardableResult
    private func addPDFs(_ urls: [URL]) -> Bool {
        let pdfs = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "pdf" }
        guard !pdfs.isEmpty, store.folderName != nil else { return false }
        Task {
            // One call for them all, so the folder is scanned once before the copies and once after.
            if let last = await store.addPDFs(from: pdfs) {
                expandedScopes.insert(.all)
                selectedRow = LibraryTreeRowID(branchID: SheafScope.all.treeID, documentID: last.id)
                selectDocument(last.id)
                indexer.start()
            }
        }
        return true
    }

    private var treeSelection: Binding<LibraryTreeRowID?> {
        Binding(get: { currentRow }, set: { row in
            if let row, row.documentID == Self.headerID {
                // A header reached with the arrow keys shows its PDFs, as a click on it does.
                if let scope = scope(withTreeID: row.branchID) { showBranch(scope) }
                return
            }
            guard let row else { selectedRow = nil; return }
            selectRow(row)
        })
    }

    private func selectRow(_ row: LibraryTreeRowID) {
        // A tap or keyboard selection may arrive after the result changed.
        let hit = row.branchID == "search" ? searchResults?[row.documentID] : nil
        guard row.branchID != "search" || hit != nil else { return }
        selectedRow = row
        // Only a search result names a page. A PDF chosen from a topic opens at its first
        // page, like any other: the page its keyword was found on is not shown as a match.
        let page = hit?.pageNumber
        // A search result also says what was searched for, so the reader can show the match on its page.
        selectDocument(row.documentID, page: page, searchQuery: hit == nil ? nil : trimmedQuery)
    }

    @ToolbarContentBuilder private var libraryToolbar: some ToolbarContent {
        #if os(iOS)
        // Settings has its own button on iPhone and iPad; the Mac has it in the app menu.
        ToolbarItem(placement: .topBarLeading) {
            Button("Settings", systemImage: "gearshape") { showingSettings = true }
                .accessibilityIdentifier("library.settings")
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            Menu("Sort", systemImage: "arrow.up.arrow.down") {
                Picker("Sort", selection: $sort) { ForEach(SheafSort.allCases) { Text($0.label).tag($0) } }
                Divider()
                Button("Collapse all", systemImage: "rectangle.compress.vertical") {
                    expandedScopes.removeAll(); readingExpanded = false; selectedRow = nil
                }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu("Library", systemImage: "folder.badge.gearshape") {
                Button(store.folderName == nil ? "Choose folder" : "Choose a different folder…", systemImage: "folder") {
                    // Switching folders marks PDFs that are not in the new one, so ask first.
                    if store.folderName == nil { choosingFolder = true } else { confirmingFolderSwitch = true }
                }
                Button("Scan folder now", systemImage: "arrow.clockwise") { Task { await store.scanFolder() } }
                    .disabled(store.isScanningFolder || store.folderName == nil)
                Button("Add PDFs…", systemImage: "doc.badge.plus") { addingPDFs = true }
                    .disabled(store.folderName == nil)
                    .accessibilityIdentifier("library.addPDFs")
                Button("New collection", systemImage: "folder.badge.plus") { addingCollection = true }
                Divider()
                #if os(macOS)
                SettingsLink { Label("Settings", systemImage: "gearshape") }
                #else
                Button("Settings", systemImage: "gearshape") { showingSettings = true }
                #endif
            }
        }
        #if os(iOS)
        if DocumentScanner.isSupported, store.folderName != nil {
            ToolbarItem(placement: .primaryAction) {
                Button("Scan", systemImage: "doc.viewfinder") { scanning = true }
            }
        }
        #endif
    }

    @ViewBuilder private func hideButton(_ document: PDFRecord) -> some View {
        if document.isHidden {
            Button("Show in Sheaf again", systemImage: "eye") { store.unhide(document, undoManager: undoManager) }
        } else {
            Button(PDFLibraryStore.hideTitle(includesMissing: document.isMissing), systemImage: "eye.slash") {
                store.hide(document, undoManager: undoManager)
            }
        }
    }

    #if os(macOS)
    /// Selects the PDF's file in Finder. Nothing in the folder is changed. A file still in
    /// iCloud is not asked for: only opening a PDF starts a download.
    private func showInFinder(_ document: PDFRecord) { showInFinder([document]) }

    private func showInFinder(_ documents: [PDFRecord]) {
        Task {
            var urls: [URL] = [], leases: [PDFFileLease] = []
            for document in documents {
                do {
                    let lease = try await store.folder.open(relativePath: document.relativePath, requestingDownload: false)
                    urls.append(lease.url); leases.append(lease)
                } catch PDFFolder.FolderError.notDownloaded {
                    store.errorMessage = documents.count == 1
                        ? "This PDF is still in iCloud. Open it in Sheaf to download it, then show it in Finder."
                        : "Some of these PDFs are still in iCloud. Open one in Sheaf to download it, then show it in Finder."
                } catch {
                    store.errorMessage = error.localizedDescription
                }
            }
            if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            _ = leases
        }
    }

    /// Asks the system to open each PDF's file, where it lies, in the app that opens PDFs:
    /// for marking up, signing or filling in, which Sheaf does not do. Sheaf copies and
    /// changes nothing. A file still in iCloud is not asked for.
    private func openInDefaultApp(_ documents: [PDFRecord]) {
        Task {
            for document in documents where !document.isMissing {
                do {
                    let lease = try await store.folder.open(relativePath: document.relativePath, requestingDownload: false)
                    // The other app keeps its own access once the system has opened the file for it.
                    if !NSWorkspace.shared.open(lease.url) {
                        store.errorMessage = "No app on this Mac opened “\(document.filename)”."
                    }
                } catch PDFFolder.FolderError.notDownloaded {
                    store.errorMessage = "This PDF is still in iCloud. Open it in Sheaf to download it, then open it in another app."
                } catch {
                    store.errorMessage = error.localizedDescription
                }
            }
        }
    }
    #endif

    /// Shows the library with `text` in its search field. The library is asked for first: on
    /// iPhone the search field is not on screen until then.
    private func searchLibrary(_ text: String) {
        showLibrary()
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            query = text
        }
    }

    private func showScope(_ scope: SheafScope) {
        query = ""
        expandedScopes.insert(scope)
        revealedScope = scope
        revealRequest = UUID()
        showLibrary()
    }

    // MARK: Reader

    @ViewBuilder private var detail: some View {
        if let id = selectedID, let document = store.document(id) {
            SheafDocumentView(session: session, document: document, pageHint: pageHint, searchQuery: searchQuery,
                              pageRequest: pageRequest, leaveRequest: leaveReaderRequest, position: readingPosition, libraryControl: libraryControl,
                              open: { id, page in
                                  expandedScopes.insert(.all)
                                  selectedRow = LibraryTreeRowID(branchID: SheafScope.all.treeID, documentID: id)
                                  selectDocument(id, page: page)
                              }, openScope: showScope, searchLibrary: searchLibrary,
                              chooseFolder: { choosingFolder = true })
                .id(id)
                #if DEBUG && os(iOS) && targetEnvironment(simulator)
                .overlay(alignment: .leading) {
                    // Each stand-in asks for what the library row it stands for asks for.
                    SheafLibraryStandIns(searchResult: { selectDocument(id, page: $1, searchQuery: $0) },
                                         page: { selectDocument(id, page: $0) },
                                         searchRequest: { session.openRequest = .search("zucchini") },
                                         documentRequest: { hidden in
                        guard ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-fixture"),
                              let garden = store.documents.first(where: { $0.relativePath == "Garden Notes.pdf" })
                        else { return }
                        let request = SheafOpenRequest.document(garden.id)
                        if hidden {
                            precondition(store.hide(garden) && garden.isHidden, "Fixture could not hide Garden Notes")
                            show(request)
                            precondition(store.unhide(garden), "Fixture could not show Garden Notes again")
                        } else {
                            session.openRequest = request
                        }
                    })
                }
                #endif
        } else if notDownloaded > 0, !store.hasVisibleDocuments {
            // No PDF can be chosen yet: the Library is empty and the folder's PDFs are
            // still in iCloud. This says what the empty Library branch says.
            let text = SheafOutline.libraryEmptyText(notDownloaded: notDownloaded)
            ContentUnavailableView(text.title, systemImage: "icloud", description: Text(text.line))
        } else if !store.hasVisibleDocuments || store.folderName == nil {
            ContentUnavailableView("Choose a PDF", systemImage: "doc.text",
                                   description: Text("Expand Library or a collection in the sidebar."))
        } else {
            // No PDF is open: the chosen branch's PDFs, as covers or a list, in place of an empty pane.
            let outline = outlineMemo.outline(store: store, indexer: indexer, sort: sort)
            let scope = name(of: shownScope) == nil ? SheafScope.all : shownScope
            SheafOverview(store: store, title: name(of: scope) ?? "Library", documents: outline.members(of: scope),
                          layout: $overviewLayout, sort: sort, open: { document in
                selectDocument(document.id)
                #if os(iOS)
                // The sidebar is closing. Its list is changed once it has closed, so that
                // nothing in it changes while it goes.
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard selectedID == document.id else { return }
                    expandedScopes.insert(scope)
                    selectedRow = LibraryTreeRowID(branchID: scope.treeID, documentID: document.id)
                }
                #else
                expandedScopes.insert(scope)
                selectedRow = LibraryTreeRowID(branchID: scope.treeID, documentID: document.id)
                #endif
            }, menu: { documentMenu($0, listedIn: listedCollection(scope)) })
        }
    }

    private var libraryControl: ReaderLibraryControl? {
        #if os(iOS)
        ReaderLibraryControl(sidebarVisible: columns != .detailOnly && sizeClass != .compact, action: toggleLibrary)
        #else
        nil
        #endif
    }

    private func openReadingPlace(_ id: UUID, page: Int) {
        guard let document = store.document(id), !document.isHidden, !document.isMissing else { return }
        selectedRow = nil
        selectDocument(id, page: page)
    }

    private func selectDocument(_ id: UUID, page: Int? = nil, searchQuery: String? = nil) {
        readingPosition.choose(id, digest: store.document(id)?.sha256)
        pageHint = page
        self.searchQuery = searchQuery
        pageRequest = UUID()
        selectedID = id
        #if os(iOS)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            preferredCompactColumn = .detail
            columns = .detailOnly
        }
        libraryWanted = false
        libraryClosures = 0
        #endif
    }

    /// Opening a PDF closes the library beside it, and it stays closed until the user asks
    /// for it. The split view can put the library back by itself, as it has on an iPhone
    /// Duo after a PDF was chosen: it is closed again. Counted, so that a split view that
    /// insists cannot be argued with for ever.
    private func keepLibraryClosed() {
        #if os(iOS)
        guard !libraryWanted, selectedID != nil, sizeClass != .compact, columns != .detailOnly, libraryClosures < 4 else { return }
        libraryClosures += 1
        Task {
            guard !libraryWanted, selectedID != nil, columns != .detailOnly else { return }
            preferredCompactColumn = .detail
            columns = .detailOnly
        }
        #endif
    }

    private func showLibrary() {
        libraryWanted = true
        libraryClosures = 0
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            columns = .all
            preferredCompactColumn = .sidebar
        }
    }

    private func toggleLibrary() {
        if sizeClass == .compact || columns == .detailOnly { showLibrary() }
        else {
            libraryWanted = false
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                columns = .detailOnly
                preferredCompactColumn = .detail
            }
        }
    }
}

// MARK: - Collection name

/// Names a new collection, or renames one, in a sheet that owns the name.
/// An alert closes when any of its buttons is tapped and cannot change its message
/// while it is open, so a name that could not be used had to close the alert and
/// open it again. Here the reason shows as the name is typed, Create or Rename is
/// disabled while there is one, and a name that cannot be used never closes the sheet.
struct CollectionNameSheet: View {
    let store: PDFLibraryStore
    /// The collection being renamed, or nil when a new one is being named.
    let collection: PDFLibraryStore.CollectionTarget?
    /// Called with the new collection once it exists.
    let created: (PDFCollectionRecord) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    /// Set once the name has gone to the store, so the closing sheet shows nothing new.
    @State private var isDone = false
    @State private var saveFailed = false
    @FocusState private var nameIsFocused: Bool

    init(store: PDFLibraryStore, renaming collection: PDFLibraryStore.CollectionTarget? = nil,
         created: @escaping (PDFCollectionRecord) -> Void = { _ in }) {
        self.store = store
        self.collection = collection
        self.created = created
        _name = State(initialValue: collection?.name ?? "")
    }

    private var title: String { collection == nil ? "New collection" : "Rename collection" }

    /// Why the name cannot be used, or nil when it can. The store is asked each time.
    private var problem: String? {
        guard !isDone else { return nil }
        if let collection, store.activeCollection(matching: collection) == nil {
            return "This collection changed or is no longer available. Cancel and choose a collection again."
        }
        return store.collectionNameProblem(name, excluding: collection?.id)
    }

    var body: some View {
        let problem = problem
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .focused($nameIsFocused)
                        .onSubmit(submit)
                        .onChange(of: name) { saveFailed = false }
                        .accessibilityIdentifier("collection.name")
                } footer: {
                    // A blank name needs no sentence: the field is empty and the button is disabled.
                    if let problem, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(problem)
                    } else if saveFailed {
                        Text("Sheaf couldn’t save this collection. Try again.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(collection == nil ? "Create" : "Rename", action: submit).disabled(problem != nil)
                }
            }
        }
        .onAppear { nameIsFocused = true }
        #if os(macOS)
        .frame(width: 380, height: 170)
        #endif
    }

    /// Return in the field and the Create or Rename button both come here.
    private func submit() {
        guard !isDone else { return }
        // Asked again now: a name that cannot be used keeps the sheet, the name, and the reason.
        guard problem == nil else {
            nameIsFocused = true
            return
        }
        if let collection {
            guard let current = store.activeCollection(matching: collection) else { return }
            guard store.renameCollection(current, to: name) else { saveFailed = true; return }
        } else {
            guard let new = store.addCollection(name) else { saveFailed = true; return }
            created(new)
        }
        isDone = true
        dismiss()
    }
}

// MARK: - Rows

private struct SheafDocumentRow: View {
    let document: PDFRecord
    let folder: PDFFolder
    /// The cover grows with the text size, as the icon it replaced did.
    @ScaledMetric(relativeTo: .body) private var coverWidth: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var coverHeight: CGFloat = 26
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 7) {
            SheafCover(document: document, folder: folder, cornerRadius: 2, size: .row).frame(width: coverWidth, height: coverHeight)
            Text(document.title).font(.body).lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
            Spacer(minLength: 0)
            if let status = SheafOutline.status(of: document) {
                Image(systemName: status.image).font(.caption).foregroundStyle(.secondary)
                    .help(status.text).accessibilityLabel(status.text)
            }
        }
        .padding(.vertical, 1)
        .help(document.title + "\n" + document.relativePath)
        .accessibilityElement(children: .combine)
    }
}

/// A search result retains its match reason, passage, and page evidence.
private struct SheafHitRow: View {
    let hit: SearchHit
    let document: PDFRecord?
    /// What was searched for; its words are marked in the passage.
    var query = ""
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // A passage starts up to 55 characters before the matched word. At accessibility
        // text sizes two lines end before that word, and before the page number at the
        // largest size, so the lines are allowed to wrap until both are in view: in a
        // narrow sidebar at the largest size the matched word ends on line 7.
        let large = dynamicTypeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: 3) {
            Text(document?.title ?? "PDF").font(.body.weight(.medium)).lineLimit(large ? 3 : 2)
            Text(hit.pageNumber.map { "\(hit.sheafReason) · page \($0)" } ?? hit.sheafReason)
                .font(.caption).foregroundStyle(.secondary).lineLimit(large ? 4 : 2)
            if !hit.excerpt.isEmpty { Text(passage: hit.excerpt, marking: query).font(.caption).foregroundStyle(.secondary).lineLimit(large ? 8 : 2) }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Status

/// Renew permission for the saved folder. Changing to any other folder
/// still goes through the separate switch confirmation.
struct ReconnectFolderButton: View {
    let session: SheafSession
    let identifier: String
    @State private var choosing = false
    @State private var revision = 0
    @State private var failure: String?

    var body: some View {
        Button("Reconnect Folder…", systemImage: "folder") {
            revision = session.store.folderRevision
            choosing = true
        }
        .accessibilityIdentifier(identifier)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task {
                let store = session.store
                guard store.folderRevision == revision else { return }
                if await store.connectFolder(url, reconnecting: true) {
                    session.indexer.start()
                    await session.addSharedItems()
                } else {
                    failure = store.folderError
                }
            }
        }
        .alert("Couldn’t reconnect the folder", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK") { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }
}

/// What Sheaf is doing in the background, in a line or two under the sidebar.
private struct SheafStatus: View {
    let session: SheafSession
    let chooseFolder: () -> Void
    #if os(iOS)
    /// Presents the settings sheet, where the items that could not be read are listed.
    let openSettings: () -> Void
    #endif
    private var store: PDFLibraryStore { session.store }
    private var indexer: PDFLibraryIndexer { session.indexer }
    /// Set once the current folder scan has run for more than a second, so the
    /// short rescan at every activation does not make the sidebar jump.
    @State private var scanRanLong = false
    /// Set once PDFs have been waiting to be read for more than a second. After
    /// each scan, PDFs that were set aside are tried once more and set aside again
    /// within moments; without this the reading line would flash at every activation.
    @State private var readingRanLong = false

    /// Reading that has lasted, or reading the user paused.
    private var showsReading: Bool {
        indexer.pendingCount > 0 && (readingRanLong || indexer.isPaused)
    }

    /// Whether there is a line to show. The status area, its background
    /// included, is drawn only then, so an idle sidebar runs to the bottom edge.
    private var hasStatus: Bool {
        store.folderError != nil
            || store.needsFolderChoice
            || (store.isScanningFolder && scanRanLong)
            || showsReading
            || !store.waitingPaths.isEmpty
            || session.sharedItemsMessage != nil
            || !store.folderIssues.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            if hasStatus { statusLines }
        }
        .task(id: store.isScanningFolder) {
            scanRanLong = false
            guard store.isScanningFolder else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            scanRanLong = true
        }
        .task(id: indexer.pendingCount > 0) {
            readingRanLong = false
            guard indexer.pendingCount > 0 else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            readingRanLong = true
        }
    }

    @ViewBuilder private var statusLines: some View {
        let pending = indexer.pendingCount
        VStack(alignment: .leading, spacing: 6) {
            if let error = store.folderError {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption)
                if store.needsFolderAccess {
                    ReconnectFolderButton(session: session, identifier: "library.reconnectFolder").font(.caption)
                } else {
                    Button("Choose folder", action: chooseFolder).font(.caption)
                }
            } else if store.needsFolderChoice {
                Label("No folder chosen. Your titles, notes, tags, and collections are kept.",
                      systemImage: "folder.badge.questionmark").font(.caption)
                Button("Choose folder", action: chooseFolder).font(.caption)
            } else if store.isScanningFolder && scanRanLong {
                Label("Looking for PDFs…", systemImage: "folder").font(.caption)
            }
            if showsReading {
                HStack {
                    if !indexer.isPaused, let error = indexer.readingError {
                        // Reading stopped for Sheaf's own storage, not for a PDF; the PDFs are still waiting.
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption)
                    } else {
                        Label(indexer.isPaused ? "Paused · \(pending) to read" : "Reading \(pending) \(pending == 1 ? "PDF" : "PDFs")…",
                              systemImage: "text.viewfinder").font(.caption)
                    }
                    Spacer()
                    Button(indexer.isPaused ? "Resume" : "Pause") {
                        if indexer.isPaused { indexer.resume() } else { indexer.pause() }
                    }
                    .font(.caption)
                }
                if !indexer.isPaused, let deferral = session.workBudget.deferral {
                    Text(deferral.message).font(.caption2).foregroundStyle(.secondary)
                }
            }
            if !store.waitingPaths.isEmpty {
                HStack {
                    Label(store.downloadStatus,
                          systemImage: "icloud.and.arrow.down").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if store.canRequestDownloads {
                        Button(store.refusedPaths.isEmpty ? "Download" : "Retry") { session.downloadWaitingPDFs() }
                            .font(.caption)
                    }
                }
            }
            if let message = session.sharedItemsMessage {
                // Dismissing it leaves nothing for this line, so with no other
                // status the whole area goes away.
                HStack(alignment: .firstTextBaseline) {
                    Label(message, systemImage: "square.and.arrow.down").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { session.sharedItemsMessage = nil } label: {
                        Label("Dismiss", systemImage: "xmark").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("Dismiss")
                }
            }
            if !store.folderIssues.isEmpty {
                // Settings lists the items, so the count leads there. Plain style
                // keeps the line's look, so the status area does not change shape.
                let issues = store.folderIssues.count
                #if os(macOS)
                SettingsLink { Label("\(issues) \(issues == 1 ? "item" : "items") could not be read", systemImage: "exclamationmark.circle") }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    .accessibilityHint("Opens Settings, which lists what could not be read")
                #else
                Button("\(issues) \(issues == 1 ? "item" : "items") could not be read", systemImage: "exclamationmark.circle", action: openSettings)
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    .accessibilityHint("Opens Settings, which lists what could not be read")
                #endif
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - Stand-ins for interface tests

#if DEBUG && os(iOS) && targetEnvironment(simulator)
/// For interface tests only: in no Release or device build, and shown only when Sheaf is
/// launched with `--sheaf-smoke-library-stand-ins`.
///
/// The library is beside a PDF's Details only on an iPad or a Mac, so a test on an iPhone
/// cannot tap a library row while Details is showing. These buttons ask for what two such
/// taps ask for: the open PDF's search result ("retrieval", page 1), and a page of it with
/// no search result (page 3). The match of a search result is then not looked for until Release is tapped,
/// so a test can ask for another page while a result still waits.
struct SheafLibraryStandIns: View {
    static let isOn = ProcessInfo.processInfo.arguments.contains("--sheaf-smoke-library-stand-ins")
    private static var releases = 0

    let searchResult: (_ query: String, _ page: Int) -> Void
    let page: (Int) -> Void
    /// Asks for a library search as the Search Sheaf shortcut does.
    let searchRequest: () -> Void
    let documentRequest: (_ hidden: Bool) -> Void

    var body: some View {
        if Self.isOn {
            VStack(alignment: .leading, spacing: 6) {
                Button("Stand-in: search result") { searchResult("retrieval", 1) }
                    .accessibilityIdentifier("smoke.standIn.searchResult")
                Button("Stand-in: page") { page(3) }
                    .accessibilityIdentifier("smoke.standIn.page")
                Button("Stand-in: search request", action: searchRequest)
                    .accessibilityIdentifier("smoke.standIn.searchRequest")
                Button("Stand-in: release") { Self.releases += 1 }
                    .accessibilityIdentifier("smoke.standIn.release")
                Button("Stand-in: hidden request") { documentRequest(true) }
                    .accessibilityIdentifier("smoke.standIn.hiddenRequest")
                Button("Stand-in: visible request") { documentRequest(false) }
                    .accessibilityIdentifier("smoke.standIn.visibleRequest")
            }
            .buttonStyle(.borderedProminent).padding(8)
        }
    }

    /// Returns at the next tap of Release, or when its task is cancelled, as a real lookup ends then.
    static func holdSearchMatch() async {
        guard isOn else { return }
        let seen = releases
        while releases == seen, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
    }
}
#endif

// MARK: - Welcome

/// First run: nothing to show until a folder is chosen.
struct SheafWelcome: View {
    let error: String?
    /// What the session says of shared items, such as how many wait for a folder.
    let sharedItems: String?
    let chooseFolder: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Image(systemName: "doc.on.doc.fill")
                    .font(.system(size: 64)).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(spacing: 8) {
                    Text("Welcome to Sheaf").font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text("Choose a folder of PDFs. Sheaf reads them where they are, makes them searchable, and groups the ones that belong together.")
                        .font(.title3).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                Button("Choose a folder", systemImage: "folder", action: chooseFolder)
                    .buttonStyle(.borderedProminent).controlSize(.large)
                if let sharedItems {
                    // The same line the sidebar shows once the library has PDFs.
                    Label(sharedItems, systemImage: "square.and.arrow.down").font(.callout).foregroundStyle(.secondary)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
                }
                Text("Sheaf changes a file only when you ask it to. Everything it learns stays on this device.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: 520)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("sheaf.welcome")
    }
}

/// What the reader tells its window: whether its controls are put away, so the
/// window can put the status bar and home indicator away with them.
@MainActor @Observable final class ReaderChrome {
    var controlsHidden = false
}
