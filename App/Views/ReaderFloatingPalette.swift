import SwiftUI
import SheafCore

/// A touch reader always has one way back to the tree, independent of PDF controls.
struct ReaderLibraryControl: View {
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    let sidebarVisible: Bool
    let action: () -> Void

    var body: some View {
        Button {
            #if os(iOS)
            if horizontalSizeClass == .compact && !sidebarVisible {
                // A collapsed split owns an implicit navigation stack. Updating
                // preferredCompactColumn alone can leave its detail pushed after
                // a display transition. Pop from the detail's own environment,
                // then reconcile the split preferences without clearing the item.
                #if DEBUG
                ReaderTransitionDiagnostics.record("libraryControl dismiss compact detail")
                #endif
                dismiss()
            }
            #endif
            action()
        } label: {
            Label(sidebarVisible ? "Hide library" : "Back to library",
                  systemImage: sidebarVisible ? "chevron.forward" : "chevron.backward")
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44).contentShape(.rect)
        }
        .accessibilityLabel(sidebarVisible ? "Hide library" : "Back to library")
        .accessibilityIdentifier("reader.library.toggle")
    }
}

/// UI actions stay on the main actor; the PDF controller remains owned by PDFPreview.
@MainActor
struct ReaderDocumentControls {
    let title: String
    let libraryControl: ReaderLibraryControl?
    let tab: Binding<Int>
    let isTrashed: Bool
    let canShare: Bool
    let needsAttention: Bool
    let edit: () -> Void
    let share: () -> Void
    let quickLook: () -> Void
    let trashOrRestore: () -> Void
    /// Opens the system's print sheet for the PDF. Nil where printing is not offered.
    var print: (() -> Void)? = nil
    /// Wording for removing an item from the library and bringing it back.
    var removeTitle = "Move to Trash"
    var removeImage = "trash"
    var restoreTitle = "Restore"
    var removeIsDestructive = true
    /// Wording for the document's own view, the reader's menu items, and the note
    /// under a search passage that cannot be highlighted.
    var originalTitle = "Original"
    var editTitle = "Edit context and organization"
    var shareTitle = "Share original"
    var attentionTitle = "Indexing needs attention"
    var unhighlightedPassageNote = "No verified PDF highlight is available. Use Read extracted text in the search results above."

    @ViewBuilder var viewOptions: some View {
            Text(title)
            Picker("Document view", selection: tab) {
                Text(originalTitle).tag(0)
                Text("Details").tag(1)
            }
            .pickerStyle(.inline)
    }

    @ViewBuilder var actions: some View {
        Button(editTitle, systemImage: "pencil", action: edit)
        Button(shareTitle, systemImage: "square.and.arrow.up", action: share).disabled(!canShare)
        Button("Quick Look", systemImage: "arrow.up.left.and.arrow.down.right", action: quickLook).disabled(!canShare)
        if let print {
            Button("Print…", systemImage: "printer", action: print).disabled(!canShare)
                .accessibilityIdentifier("reader.print")
        }
        if needsAttention {
            Button(attentionTitle, systemImage: "exclamationmark.circle") { tab.wrappedValue = 1 }
        }
        Divider()
        Button(isTrashed ? restoreTitle : removeTitle, systemImage: isTrashed ? "arrow.uturn.backward" : removeImage,
               role: isTrashed || !removeIsDestructive ? nil : .destructive, action: trashOrRestore)
    }
}
