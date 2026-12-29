import SwiftUI
import UniformTypeIdentifiers

/// Settings for this device: the folder, background reading, and appearance.
struct SheafSettingsView: View {
    let session: SheafSession
    private var store: PDFLibraryStore { session.store }
    private var indexer: PDFLibraryIndexer { session.indexer }

    @AppStorage("gatherAppearance") private var appearance = GatherAppearance.system
    @State private var choosingFolder = false
    @State private var issueLimit = 20
    @State private var heldShares: [IntakeQueue.HeldShare] = []
    @State private var reviewUnavailable = false
    @AccessibilityFocusState private var focusedIssue: Int?
    @State private var confirmingFolderSwitch = false
    @State private var confirmingDisconnect = false
    @State private var confirmingStartOver = false
    @State private var startingOver = false
    /// The PDFs no longer in the folder when Remove… was tapped. Confirming forgets only these.
    @State private var removingMissing: Set<UUID> = []
    @State private var exportFile: PDFLibraryExportFile?
    @State private var exportingMetadata = false
    @State private var importingMetadata = false
    @State private var metadataMessage: String?

    /// What the library's search understands besides plain words, each with an example.
    static let searchTips: [(example: String, finds: String)] = [
        ("#taxes", "PDFs with that tag. Put a tag of several words in quotation marks: #\"to read\"."),
        ("\"annual report\"", "PDFs with those words together, in that order."),
        ("after:2026-01-31", "PDFs added to Sheaf on or after that day."),
        ("before:2026-03-01", "PDFs added to Sheaf before that day."),
    ]

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "–"
        let build = info?["CFBundleVersion"] as? String ?? "–"
        return "\(short) (\(build))"
    }

    @ViewBuilder private var scanIssues: some View {
        ForEach(store.folderIssues.prefix(issueLimit).enumerated(), id: \.offset) { offset, issue in
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.relativePath.isEmpty ? (store.folderName ?? "Folder") : issue.relativePath)
                Text(issue.message).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.issue.\(offset)")
            .accessibilityFocused($focusedIssue, equals: offset)
        }
        let remaining = store.folderIssues.count - issueLimit
        if remaining > 0 {
            Button("Show more issues (\(remaining.formatted()) remaining)") {
                let firstNew = issueLimit
                issueLimit += 20
                focusedIssue = firstNew
            }
            .accessibilityIdentifier("settings.moreIssues")
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Folder", value: store.folderName ?? "None chosen")
                let totals = PDFLibraryTotals(store.documents.lazy.map { ($0.isHidden, $0.isMissing, $0.byteCount) })
                LabeledContent("PDFs", value: "\(totals.shown)")
                if totals.hidden > 0 { LabeledContent("Hidden in Sheaf", value: "\(totals.hidden)") }
                if totals.bytes > 0 {
                    LabeledContent("Size in your folder", value: ByteCountFormatter.string(fromByteCount: totals.bytes, countStyle: .file))
                }
                if let error = store.folderError {
                    Label(error, systemImage: "exclamationmark.triangle")
                }
                if store.needsFolderAccess {
                    ReconnectFolderButton(session: session, identifier: "settings.reconnectFolder")
                }
                Button(store.folderName == nil ? "Choose a folder" : "Choose a different folder", systemImage: "folder") {
                    // Switching folders marks PDFs that are not in the new one, so ask first.
                    if store.folderName == nil { choosingFolder = true } else { confirmingFolderSwitch = true }
                }
                if store.folderName != nil {
                    Button("Scan now", systemImage: "arrow.clockwise") {
                        Task { await store.scanFolder() }
                    }
                    .disabled(store.isScanningFolder)
                    Button("Stop using this folder", systemImage: "xmark.circle") { confirmingDisconnect = true }
                }
                if !store.missingDocuments.isEmpty {
                    let count = store.missingDocuments.count
                    Button(count == 1 ? "Remove 1 PDF No Longer in the Folder…"
                           : "Remove \(count.formatted()) PDFs No Longer in the Folder…", systemImage: "minus.circle") {
                        // Counted now, so one that leaves the folder while Sheaf asks is not among them.
                        removingMissing = Set(store.missingDocuments.map(\.id))
                    }
                    .disabled(startingOver)
                    .accessibilityIdentifier("sheaf-remove-missing")
                }
                if !store.documents.isEmpty || !store.collections.isEmpty {
                    Button(startingOver ? "Starting over…" : "Start Over…", systemImage: "arrow.counterclockwise",
                           role: .destructive) { confirmingStartOver = true }
                        .disabled(startingOver)
                        .accessibilityIdentifier("sheaf-start-over")
                }
            } header: {
                Text("Your PDFs")
            } footer: {
                // Only the Mac offers Move to Trash…, so only the Mac's footer mentions the Trash.
                #if os(macOS)
                Text("Sheaf reads PDFs where they are. It renames a file, or moves one to the Trash, only when you choose that for the file yourself. Your titles, notes, tags, and collections are kept on this device only.")
                #else
                Text("Sheaf reads PDFs where they are. It renames a file only when you choose that for the file yourself. Your titles, notes, tags, and collections are kept on this device only.")
                #endif
            }

            if reviewUnavailable || !heldShares.isEmpty {
                Section("Shares set aside") {
                    if reviewUnavailable {
                        Text("Sheaf couldn’t check for shares set aside on this device.")
                    } else {
                        ForEach(heldShares) { share in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(share.message)
                                if let count = share.recordedCopies, count > 0 {
                                    Text(count == 1 ? "1 PDF was already added." : "\(count) PDFs were already added.")
                                } else if share.recordedCopies == nil {
                                    Text("Sheaf couldn’t confirm what was already added.")
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("settings.heldShare")
                        }
                        Text("Sheaf kept these shares on this device and won’t retry them. Check the original folder and your notes before sharing any missing items again.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }

            if !store.folderIssues.isEmpty || !store.waitingPaths.isEmpty {
                Section("From the last scan") {
                    if !store.waitingPaths.isEmpty {
                        Label("\(store.waitingPaths.count.formatted()) \(store.waitingPaths.count == 1 ? "PDF is" : "PDFs are") in iCloud and not on this device, so Sheaf cannot read \(store.waitingPaths.count == 1 ? "it" : "them") yet.",
                              systemImage: "icloud.and.arrow.down")
                        if store.requestedDownloads || !store.refusedPaths.isEmpty {
                            Text(store.downloadStatus).foregroundStyle(.secondary)
                        }
                        if store.canRequestDownloads {
                            Button(!store.refusedPaths.isEmpty ? "Retry downloads"
                                   : store.waitingPaths.count == 1 ? "Download it to this device"
                                   : "Download them to this device") {
                                session.downloadWaitingPDFs()
                            }
                        }
                    }
                    scanIssues
                }
            }

            Section {
                Toggle("Pause reading PDFs", isOn: Binding(
                    get: { indexer.isPaused },
                    set: { if $0 { indexer.pause() } else { indexer.resume() } }))
                LabeledContent("Waiting to be read", value: "\(indexer.pendingCount)")
                if indexer.waitingCount > 0 {
                    LabeledContent("Waiting for a download or the next scan", value: "\(indexer.waitingCount)")
                }
                if !indexer.failedDocuments.isEmpty {
                    Button(indexer.failedDocuments.count == 1
                           ? "Read 1 PDF again"
                           : "Read \(indexer.failedDocuments.count.formatted()) PDFs again", systemImage: "arrow.clockwise") {
                        indexer.retryFailed()
                    }
                }
                if let error = indexer.readingError {
                    Label(error, systemImage: "exclamationmark.triangle")
                }
                if let error = indexer.searchIndexError, error != indexer.readingError {
                    Label(error, systemImage: "exclamationmark.triangle")
                }
            } header: {
                Text("Reading and search")
            } footer: {
                Text("Sheaf reads each PDF’s text on this device, including scanned pages. It pauses for heat, Low Power Mode, and while you read.")
            }

            Section("Collections") {
                if !indexer.hiddenTopics.isEmpty {
                    Button("Show \(indexer.hiddenTopics.count) hidden automatic \(indexer.hiddenTopics.count == 1 ? "collection" : "collections") again") {
                        indexer.restoreHiddenTopics()
                    }
                }
                if store.archivedCollections.isEmpty && indexer.hiddenTopics.isEmpty {
                    Text("Nothing archived or hidden.").foregroundStyle(.secondary)
                }
                ForEach(store.archivedCollections, id: \.id) { collection in
                    HStack {
                        Label(collection.name, systemImage: "archivebox")
                        Spacer()
                        Button("Restore") { store.setArchived(false, for: collection) }
                    }
                }
            }

            Section {
                Button("Export titles, notes, tags, and collections…", systemImage: "square.and.arrow.up") {
                    do {
                        exportFile = PDFLibraryExportFile(data: try store.exportMetadata().encoded())
                        exportingMetadata = true
                    } catch {
                        metadataMessage = error.localizedDescription
                    }
                }
                .fileExporter(isPresented: $exportingMetadata, document: exportFile, contentType: .json,
                              defaultFilename: PDFLibraryExport.defaultFilename()) { result in
                    exportFile = nil
                    if case .failure(let error) = result { metadataMessage = error.localizedDescription }
                }
                Button("Import…", systemImage: "square.and.arrow.down") { importingMetadata = true }
                    .fileImporter(isPresented: $importingMetadata, allowedContentTypes: [.json]) { result in
                        switch result {
                        case .success(let url): Task { await importMetadata(from: url) }
                        case .failure(let error): metadataMessage = error.localizedDescription
                        }
                    }
                if let metadataMessage {
                    Text(metadataMessage).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Titles, notes, tags, and collections")
            } footer: {
                Text("Save what you wrote about your PDFs as one file, to keep or to import on another device. This export leaves out PDFs, saved passages, passage notes, and reading positions. Importing fills in only what this device has left empty and adds tags and collections; it never replaces what you wrote here, and changes nothing in the folder.")
            }

            Section {
                ForEach(Self.searchTips, id: \.example) { tip in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tip.example).font(.body.monospaced()).textSelection(.enabled)
                        Text(tip.finds).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Search tips")
            } footer: {
                Text("These can be combined with ordinary words in the library's search field. Typing # there offers your tags.")
            }
            .accessibilityIdentifier("settings.searchTips")

            Section("Appearance") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(GatherAppearance.allCases) { Text($0.title).tag($0) }
                }
            }

            Section("About") {
                LabeledContent("Sheaf", value: version)
            }
        }
        .formStyle(.grouped)
        .task(id: session.shareReviewRevision) {
            do {
                let shares = try await session.heldShares()
                guard !Task.isCancelled else { return }
                heldShares = shares
                reviewUnavailable = false
            } catch {
                if !Task.isCancelled { reviewUnavailable = true }
            }
        }
        .onChange(of: store.folderRevision) { issueLimit = 20; focusedIssue = nil }
        .onChange(of: store.folderIssues) { issueLimit = 20; focusedIssue = nil }
        .navigationTitle("Settings")
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task {
                if await store.connectFolder(url) {
                    indexer.start()
                    await session.addSharedItems()
                }
            }
        }
        .confirmationDialog("Choose a different folder?", isPresented: $confirmingFolderSwitch, titleVisibility: .visible) {
            Button("Choose a different folder…") { choosingFolder = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("PDFs that are not found in the new folder stay in Sheaf, marked No longer in the folder, with their titles, notes, tags, and collections kept. A PDF with the same name and place in the new folder is treated as the same PDF. Nothing in either folder changes.")
        }
        .confirmationDialog("Stop using this folder?", isPresented: $confirmingDisconnect, titleVisibility: .visible) {
            Button("Stop using this folder") {
                Task { await store.disconnectFolder() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Nothing in the folder changes. Sheaf keeps your titles, notes, tags, and collections, and uses them again if you choose a folder that holds the same PDFs. To clear them instead, use Start Over.")
        }
        .confirmationDialog(PDFLibraryStore.removeMissingTitle(count: removingMissing.count),
                            isPresented: Binding(get: { !removingMissing.isEmpty }, set: { if !$0 { removingMissing = [] } }),
                            titleVisibility: .visible, presenting: removingMissing) { ids in
            Button("Remove from Sheaf", role: .destructive) {
                Task {
                    startingOver = true
                    defer { startingOver = false }
                    await indexer.stop()
                    if let forgotten = await store.removeMissing(only: ids) { session.reading.forget(ids: forgotten) }
                    indexer.start()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { ids in
            Text(ids.count == 1
                 ? "Sheaf forgets the PDF whose file it can no longer find, with its title, notes, tags, saved passages, and reading position. Your other PDFs and your collections stay as they are. This cannot be undone. No file changes."
                 : "Sheaf forgets the PDFs whose files it can no longer find, with their titles, notes, tags, saved passages, and reading positions. Your other PDFs and your collections stay as they are. This cannot be undone. No file changes.")
        }
        .confirmationDialog("Start over?", isPresented: $confirmingStartOver, titleVisibility: .visible) {
            Button("Forget Everything and Scan Again", role: .destructive) {
                Task {
                    startingOver = true
                    defer { startingOver = false }
                    await indexer.stop()
                    if await store.startOver() { session.reading.clear() }
                    indexer.start()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(store.folderName == nil
                 ? "Sheaf forgets every PDF it lists, including titles, notes, tags, collections, saved passages, and reading positions. This cannot be undone. No file changes."
                 : "Sheaf forgets every PDF it lists, including titles, notes, tags, collections, saved passages, and reading positions, then reads the folder again as if for the first time. Exports omit saved passages and their notes. This cannot be undone. No file in the folder changes.")
        }
    }

    /// Reads an exported file the user picked and adds it to the library through the store.
    private func importMetadata(from url: URL) async {
        do {
            let export = try await PDFLibraryExport.read(from: url)
            guard let result = store.importMetadata(export) else {
                metadataMessage = store.errorMessage ?? "The file could not be imported. Nothing was changed."
                return
            }
            let fillLater: PDFLibraryExport.ImportResult.FillLater? =
                store.folderName == nil ? .noFolder
                : store.isScanningFolder ? .scanning
                : store.waitingPaths.isEmpty ? nil : .downloading
            metadataMessage = result.message(total: export.pdfs.count, fillLater: fillLater)
        } catch {
            metadataMessage = error.localizedDescription
        }
    }
}

/// The exported file, as the system file exporter writes it.
private struct PDFLibraryExportFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
