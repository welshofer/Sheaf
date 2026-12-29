import SwiftUI

/// Read a snapshot even if the PDF is gone. Only a matching original can
/// take the reader to a page. Hidden PDFs don't contribute text or titles.
struct SheafSavedPassages: View {
    let store: PDFLibraryStore
    let open: (UUID, Int) -> Void

    private struct Item: Identifiable {
        let documentID: UUID
        let passage: SavedPassage
        var id: UUID { passage.id }
    }

    var body: some View {
        // Decode once for the list. Typing in Search or editing a note doesn't
        // reread the passage data for every document.
        let snapshot = snapshot()
        Browser(store: store, items: snapshot.items, unreadable: snapshot.unreadable, open: open)
    }

    private func snapshot() -> (items: [Item], unreadable: Bool) {
        var items: [Item] = []
        var unreadable = false
        for document in store.documents where !document.isHidden && document.hasSavedPassages {
            guard let saved = document.decodedPassages else { unreadable = true; continue }
            items += saved.map { Item(documentID: document.id, passage: $0) }
        }
        return (items.sorted { $0.passage.savedAt > $1.passage.savedAt }, unreadable)
    }

    private struct Browser: View {
        let store: PDFLibraryStore
        let items: [Item]
        let unreadable: Bool
        let open: (UUID, Int) -> Void

        @Environment(\.dismiss) private var dismiss
        @State private var search = ""
        @State private var copied: UUID?
        @State private var removing: Item?
        @State private var editing: Item?
        @State private var opening: Item?
        @State private var error: String?

        private var matches: [Item] {
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return items }
            return items.filter { item in
                let passage = item.passage
                return passage.quote.localizedStandardContains(query) || passage.note.localizedStandardContains(query)
                    || passage.title.localizedStandardContains(query)
                    || store.document(item.documentID)?.title.localizedStandardContains(query) == true
            }
        }

        var body: some View {
            let results = matches
            NavigationStack {
                List {
                    if unreadable {
                        Label("Some passages couldn’t be read. Their saved data is unchanged.",
                              systemImage: "exclamationmark.triangle")
                    }
                    ForEach(results) { item in
                        if let document = store.document(item.documentID), !document.isHidden {
                            row(item, document: document)
                        }
                    }
                }
                .overlay {
                    if results.isEmpty && !unreadable {
                        if items.isEmpty {
                            ContentUnavailableView("No Saved Passages", systemImage: "bookmark",
                                description: Text("In Find, choose Show Page Text to save a passage."))
                        } else {
                            ContentUnavailableView.search(text: search)
                        }
                    }
                }
                .navigationTitle("Saved Passages")
                .searchable(text: $search, prompt: "Search passages, notes, and titles")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 500, minHeight: 460)
            #endif
            .sheet(item: $editing) { item in
                PassageNoteEditor(store: store, documentID: item.documentID, passage: item.passage)
            }
            .alert("Remove this passage?", isPresented: Binding(get: { removing != nil },
                    set: { if !$0 { removing = nil } }), presenting: removing) { item in
                Button("Remove Passage", role: .destructive) {
                    guard let document = store.document(item.documentID), !document.isHidden,
                          document.savedPassages.contains(item.passage) else {
                        error = "The passage has changed. Check it before removing it."
                        return
                    }
                    if !store.removePassage(in: document, id: item.id) {
                        error = store.errorMessage
                        store.errorMessage = nil
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes the saved text and its note from this device. The PDF stays unchanged.")
            }
            .alert("Saved Passages", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") {}
            } message: { Text(error ?? "") }
            .task(id: copied) {
                guard copied != nil else { return }
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { copied = nil }
            }
            .task(id: opening?.id) {
                guard let opening else { return }
                await openOriginal(opening)
            }
        }

        private func row(_ item: Item, document: PDFRecord) -> some View {
            let passage = item.passage
            let changed = document.sha256 != passage.digest
            let title = changed ? passage.title : document.title
            return VStack(alignment: .leading, spacing: 10) {
                Label("\(title) · Page \(passage.page)", systemImage: "bookmark.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Text(verbatim: passage.quote).fixedSize(horizontal: false, vertical: true)
                if !passage.note.isEmpty {
                    Label { Text(verbatim: passage.note) } icon: { Image(systemName: "note.text") }
                        .font(.callout).foregroundStyle(.secondary)
                }
                if changed || document.isMissing {
                    Text(changed ? "Saved from an earlier version of this PDF." : "This PDF is no longer in the folder.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Group {
                    if changed || document.isMissing {
                        HStack { Spacer(); passageActions(item, title: title) }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                pageAction(item).fixedSize()
                                Spacer()
                                passageActions(item, title: title)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                pageAction(item).fixedSize(horizontal: false, vertical: true)
                                HStack { Spacer(); passageActions(item, title: title) }
                            }
                        }
                    }
                }
                .buttonStyle(.borderless)
            }
            .padding(.vertical, 10)
        }

        @ViewBuilder private func pageAction(_ item: Item) -> some View {
            if opening?.id == item.id {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { opening = nil }
                }
            } else {
                Button("Open Page \(item.passage.page)") { opening = item }
                    .accessibilityIdentifier("passages.open")
            }
        }

        private func passageActions(_ item: Item, title: String) -> some View {
            let passage = item.passage
            return HStack {
                Button(copied == item.id ? "Copied" : "Copy with Source",
                       systemImage: copied == item.id ? "checkmark" : "text.quote") {
                    if PassageClipboard.copy(MatchedPageText.withSource(passage.quote, title: title, page: passage.page)) {
                        copied = item.id
                        AccessibilityNotification.Announcement("Copied with source").post()
                    } else { error = "Couldn’t copy this passage. Try again." }
                }
                .labelStyle(.iconOnly).help("Copy with Source")
                .accessibilityIdentifier("passages.copy")
                Menu {
                    Button(passage.note.isEmpty ? "Add Note" : "Edit Note", systemImage: "pencil") { editing = item }
                        .accessibilityIdentifier("passages.edit")
                    Button("Remove Passage…", systemImage: "trash", role: .destructive) { removing = item }
                } label: {
                    Label("Passage Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .accessibilityIdentifier("passages.actions")
            }
        }

        private func openOriginal(_ item: Item) async {
            defer { if !Task.isCancelled { opening = nil } }
            guard let document = store.document(item.documentID), !document.isHidden else { return }
            let path = document.relativePath
            let folder = store.folderRevision
            do {
                let lease = try await store.folder.openForReading(relativePath: path) {}
                let matches = try await store.folder.contentMatches(lease, sha256: item.passage.digest)
                try Task.checkCancellation()
                guard matches, store.folderRevision == folder, store.document(item.documentID) === document,
                      document.relativePath == path, !document.isHidden, !document.isMissing,
                      document.sha256 == item.passage.digest, document.savedPassages.contains(item.passage) else {
                    error = "The PDF or passage has changed. Check the saved text before reopening it."
                    return
                }
                open(item.documentID, item.passage.page)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct PassageNoteEditor: View {
    let store: PDFLibraryStore
    let documentID: UUID
    let passage: SavedPassage
    @Environment(\.dismiss) private var dismiss
    @State private var note: String
    @State private var error: String?

    init(store: PDFLibraryStore, documentID: UUID, passage: SavedPassage) {
        self.store = store
        self.documentID = documentID
        self.passage = passage
        _note = State(initialValue: passage.note)
    }

    var body: some View {
        NavigationStack {
            Form {
                Text(verbatim: passage.quote).lineLimit(5)
                TextField("Note", text: $note, axis: .vertical)
                    .lineLimit(4...10).accessibilityIdentifier("passages.note")
                if let error { Text(error).foregroundStyle(.secondary) }
            }
            .formStyle(.grouped)
            .navigationTitle("Passage Note")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let document = store.document(documentID), !document.isHidden,
                              document.savedPassages.contains(passage) else {
                            error = "This passage changed or was removed. Your edits haven’t been saved."
                            return
                        }
                        if store.updatePassageNote(in: document, id: passage.id, note: note) {
                            dismiss()
                        } else {
                            error = store.errorMessage
                            store.errorMessage = nil
                        }
                    }
                    .disabled(note == passage.note)
                    .accessibilityIdentifier("passages.saveNote")
                }
            }
        }
        .interactiveDismissDisabled(note != passage.note)
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 320)
        #endif
    }
}
