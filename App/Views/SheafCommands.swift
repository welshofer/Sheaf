import SwiftUI
import SheafCore

#if os(macOS)
/// What the Mac menu bar can do with the PDF open in the focused window.
/// `SheafDocumentView` publishes one value per scene with
/// `.focusedSceneValue(\.sheafReader, …)`; every menu item is disabled while
/// no document is focused.
struct SheafReaderActions {
    /// The PDF itself is open and can be searched, shown, and previewed.
    var canRead: Bool
    var showingDetails: Bool
    /// Opens the same find sheet the touch reader uses.
    var findInPDF: () -> Void
    /// Steps to the next or the previous match of the words last looked for, with no sheet.
    var findAgain: (PassageDirection) -> Void = { _ in }
    /// True once something has been looked for in this PDF.
    var canFindAgain = false
    /// Opens the print panel for the open PDF.
    var printPDF: () -> Void = { }
    var quickLook: () -> Void
    var showDetails: () -> Void
    var showPDF: () -> Void
}

/// The open reader's table of contents. `PDFReaderContent` publishes it only
/// while the PDF itself is showing, so Contents is disabled on the Details page.
struct SheafReaderContents {
    var outline: [PDFOutlineEntry]
    var goToPage: (Int) -> Void
    /// Turns forward (1) or back (-1) as the arrow keys do: a spread at a time in the two-page layout.
    var turnPage: (Int) -> Void = { _ in }
    /// The page being read and how many there are; zero pages while the PDF is opening.
    var currentPage = 1
    var pageCount = 0
    /// The saved layout and cover choice, the same ones the reader's own controls change.
    var layout: Binding<PDFReadingLayout>?
    var separateCover: Binding<Bool>?
    /// Asks for a page number and goes there.
    var askForPage: () -> Void = { }
    /// One step larger or smaller, and back to the fit. The flags say whether a step would change anything.
    var zoom: (PDFZoomStep.Change) -> Void = { _ in }
    var zoomToFit: () -> Void = { }
    var canZoomIn = false
    var canZoomOut = false
}

/// What the menu bar can do with the PDFs chosen in the library list, or with the PDF open in
/// the reader while no row is chosen.
struct SheafLibraryActions {
    var count: Int
    /// How many of them still have their file in the folder.
    var presentCount: Int
    var allHidden: Bool
    var edit: () -> Void
    var showInFinder: () -> Void
    /// Opens the chosen PDFs' files in the app that opens PDFs on this Mac.
    var openInDefaultApp: () -> Void = { }
    var rename: () -> Void
    var toggleHidden: () -> Void
    var moveToTrash: () -> Void
    /// True while the library list has the keyboard. Move to Trash… takes Command-Delete only
    /// then, so in the search field, Find, or any other field the key deletes text.
    var listIsFocused = false
    var scan: () -> Void
    var canScan: Bool
    /// Opens the sheet that names a new collection.
    var newCollection: () -> Void = { }
    /// The saved sort and covers-or-list choice, the same ones the toolbar's controls change.
    var sort: Binding<SheafSort>?
    var overviewLayout: Binding<SheafOverviewLayout>?
    /// Closes every branch of the library tree.
    var collapseAll: () -> Void = { }
    /// Opens the file picker that copies chosen PDFs into the folder. Offered while a folder is chosen.
    var addPDFs: () -> Void = { }
    var canAddPDFs = false
}

private struct SheafLibraryActionsKey: FocusedValueKey {
    typealias Value = SheafLibraryActions
}

private struct SheafReaderActionsKey: FocusedValueKey {
    typealias Value = SheafReaderActions
}

private struct SheafReaderContentsKey: FocusedValueKey {
    typealias Value = SheafReaderContents
}

extension FocusedValues {
    var sheafReader: SheafReaderActions? {
        get { self[SheafReaderActionsKey.self] }
        set { self[SheafReaderActionsKey.self] = newValue }
    }

    var sheafLibrary: SheafLibraryActions? {
        get { self[SheafLibraryActionsKey.self] }
        set { self[SheafLibraryActionsKey.self] = newValue }
    }

    var sheafReaderContents: SheafReaderContents? {
        get { self[SheafReaderContentsKey.self] }
        set { self[SheafReaderContentsKey.self] = newValue }
    }
}

/// The PDF menu. The Mac reader's toolbar holds only the layout picker and
/// Share, so this menu is how the Mac reaches Find, Contents, Quick Look, and
/// Details, and it holds the layouts and page turns with their shortcuts. Find in PDF uses Shift-Command-F: Command-F stays with the
/// sidebar's search field and the standard Edit > Find items.
struct SheafCommands: Commands {
    @FocusedValue(\.sheafReader) private var reader: SheafReaderActions?
    @FocusedValue(\.sheafReaderContents) private var contents: SheafReaderContents?

    @FocusedValue(\.sheafLibrary) private var library: SheafLibraryActions?

    /// True when the open PDF has that page.
    private func canGo(to page: Int) -> Bool {
        guard let contents else { return false }
        return page >= 1 && page <= contents.pageCount
    }

    var body: some Commands {
        // File: what Finder offers for a file, for the PDFs chosen in the library, or the open PDF while none is.
        CommandGroup(after: .newItem) {
            Button("Add PDFs…") { library?.addPDFs() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(library?.canAddPDFs != true)
            Button("New Collection…") { library?.newCollection() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(library == nil)
            Button("Scan Folder Now") { library?.scan() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(library?.canScan != true)
            Divider()
            Button("Edit Title, Notes, and Tags…") { library?.edit() }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(library?.count != 1)
            Button("Show in Finder") { library?.showInFinder() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled((library?.presentCount ?? 0) == 0)
            Button("Open in Default PDF App") { library?.openInDefaultApp() }
                .disabled((library?.presentCount ?? 0) == 0)
            Button("Rename File…") { library?.rename() }
                .disabled(library?.count != 1 || library?.presentCount != 1)
            Button(library?.allHidden == true ? "Show in Sheaf Again" :
                    PDFLibraryStore.hideTitle(count: library?.count ?? 0,
                                              includesMissing: library?.count != library?.presentCount)) {
                library?.toggleHidden()
            }
                .disabled((library?.count ?? 0) == 0)
            Button("Move to Trash…") { library?.moveToTrash() }
                // Command-Delete, as in Finder, only from the library list: in a text field the key deletes text.
                .keyboardShortcut(library?.listIsFocused == true ? KeyboardShortcut(.delete, modifiers: .command) : nil)
                .disabled((library?.presentCount ?? 0) == 0)
        }
        // View: how the library is listed. The same choices as the toolbar's Sort menu and covers-or-list switch.
        CommandGroup(before: .sidebar) {
            ForEach(SheafOverviewLayout.allCases) { layout in
                Toggle("As " + layout.label, isOn: Binding(
                    get: { library?.overviewLayout?.wrappedValue == layout },
                    set: { if $0 { library?.overviewLayout?.wrappedValue = layout } }))
                    .disabled(library?.overviewLayout == nil)
            }
            Picker("Sort By", selection: Binding(
                get: { library?.sort?.wrappedValue ?? .newest },
                set: { library?.sort?.wrappedValue = $0 })) {
                ForEach(SheafSort.allCases) { Text($0.label).tag($0) }
            }
            .disabled(library?.sort == nil)
            Button("Collapse All") { library?.collapseAll() }
                .disabled(library == nil)
            Divider()
        }
        // File > Print, where a Mac app has it.
        CommandGroup(replacing: .printItem) {
            Button("Print…") { reader?.printPDF() }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(reader?.canRead != true)
        }
        CommandMenu("PDF") {
            Button("Find in PDF…") { reader?.findInPDF() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(reader?.canRead != true)
            Button("Find Next") { reader?.findAgain(.forward) }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(reader?.canFindAgain != true)
            Button("Find Previous") { reader?.findAgain(.backward) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(reader?.canFindAgain != true)
            Menu("Contents") {
                if let contents {
                    ForEach(contents.outline) { entry in
                        Button(entry.indentedTitle) { contents.goToPage(entry.pageNumber) }
                    }
                }
            }
            .disabled(reader == nil || contents?.outline.isEmpty != false)
            Divider()
            // The layouts in the toolbar control's order, Command-1 to Command-4.
            ForEach(Array(PDFReadingLayout.allCases.enumerated()), id: \.element) { index, mode in
                Toggle(mode.title, isOn: Binding(
                    get: { contents?.layout?.wrappedValue == mode },
                    set: { if $0 { contents?.layout?.wrappedValue = mode } }))
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                    .disabled(contents?.layout == nil)
            }
            Toggle("Separate Cover Page", isOn: Binding(
                get: { contents?.separateCover?.wrappedValue == true },
                set: { contents?.separateCover?.wrappedValue = $0 }))
                .disabled(contents?.separateCover == nil)
            Divider()
            Button("Zoom In") { contents?.zoom(.larger) }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(contents?.canZoomIn != true)
            Button("Zoom Out") { contents?.zoom(.smaller) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(contents?.canZoomOut != true)
            Button("Zoom to Fit") { contents?.zoomToFit() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(contents?.canZoomOut != true)
            Divider()
            Button("Next Page") { contents?.turnPage(1) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(!canGo(to: (contents?.currentPage ?? 0) + 1))
            Button("Previous Page") { contents?.turnPage(-1) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(!canGo(to: (contents?.currentPage ?? 0) - 1))
            Button("First Page") { contents?.goToPage(1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(!canGo(to: 1) || contents?.currentPage == 1)
            Button("Last Page") { if let contents { contents.goToPage(contents.pageCount) } }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(!canGo(to: contents?.pageCount ?? 0) || contents?.currentPage == contents?.pageCount)
            Button("Go to Page…") { contents?.askForPage() }
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled((contents?.pageCount ?? 0) < 2)
            Divider()
            Button("Quick Look") { reader?.quickLook() }
                .disabled(reader?.canRead != true)
            Divider()
            if reader?.showingDetails == true {
                Button("Show PDF") { reader?.showPDF() }
                    .disabled(reader == nil)
            } else {
                Button("Show Details") { reader?.showDetails() }
                    .disabled(reader == nil)
            }
        }
    }
}
#endif
