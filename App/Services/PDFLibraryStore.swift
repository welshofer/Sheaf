import Foundation
import OSLog
#if os(macOS)
import UniformTypeIdentifiers
#endif
import Observation
import SwiftData
import SheafCore

/// The library of a local PDF reader: one folder, its PDFs, and what the user
/// wrote about them. Everything is saved on this device with plain local saves.
/// Scans only update the catalog. Explicit file actions go through `PDFFolder`.
@MainActor @Observable
final class PDFLibraryStore {
    /// The app-owned folder for this library's database, inside Application Support.
    static let directoryName = "Sheaf"

    let container: ModelContainer
    /// Where the editor keeps what is typed until it is saved or discarded, so it is still
    /// there if Sheaf is ended first. It is beside the database, on this device only, and
    /// never in the user's folder. The folder is made when something is first kept in it.
    let draftsDirectory: URL
    /// Every record, newest first, including hidden and missing ones.
    private(set) var documents: [PDFRecord] = []
    /// Every collection by name, including archived ones.
    private(set) var collections: [PDFCollectionRecord] = []
    /// Advances with every saved change to records or collections: when
    /// `documents` and `collections` are reloaded, and when a change to one PDF's
    /// own fields is saved and leaves both lists as they are.
    private(set) var revision = 0
    var errorMessage: String?
    @ObservationIgnored private var documentsByID: [UUID: PDFRecord] = [:]
    /// Where each record is in `documents`, by its ID. Set with `documents`, as it is reloaded.
    @ObservationIgnored private var documentPlaces: [UUID: Int] = [:]
    /// Each PDF's suggested keywords, decoded once. Search, grouping, and the system's
    /// search read them from here instead of decoding every PDF's again.
    @ObservationIgnored let suggestedKeywords = SuggestedKeywordCache()
    /// Work done to keep `documents` current: whole reloads from storage, and
    /// reads of a record's two sort fields during them. Only checks read these,
    /// so they can count the work instead of timing it.
    @ObservationIgnored private(set) var reloadCount = 0
    @ObservationIgnored private(set) var sortKeyReadCount = 0
    /// True after a reload failed, until one succeeds. `documents` may then be
    /// out of date, so the next saved change of any kind reloads.
    @ObservationIgnored private var reloadIsOwed = false

    /// The folder the user chose on this device, and what the last scan of it found.
    let folder: PDFFolder
    private(set) var folderName: String?
    /// Invalidates readers and suspended scans when the chosen folder changes.
    private(set) var folderRevision = 0
    /// Counts the renames and moves to the Trash the user asked for. A scan that was
    /// reading the folder during one saw it partly before and partly after, so it
    /// records nothing and the folder is read again.
    @ObservationIgnored private var folderWrites = 0
    private(set) var isScanningFolder = false
    /// Why the folder could not be scanned at all, such as lost permission.
    private var folderFailure: (any Error)?
    var folderError: String? { folderFailure?.localizedDescription }
    var needsFolderAccess: Bool {
        guard folderName != nil, let failure = folderFailure as? PDFFolder.FolderError else { return false }
        return failure == .accessLost || failure == .wrongFolder || failure == .cannotOpenChosen
    }
    /// Files and subfolders the last scan could not read. Empty from when a
    /// folder is chosen until the first scan of it ends.
    private(set) var folderIssues: [PDFFolder.Issue] = []
    /// New PDFs the last scan found whose contents are not downloaded to this
    /// device, from the plan's `notDownloaded`. A PDF that is here but could not
    /// be read is not listed: the scan reports it in `folderIssues`. Empty from
    /// when a folder is chosen until the first scan of it ends.
    private(set) var waitingPaths: [String] = []
    @ObservationIgnored private var rescanRequested = false
    /// The scan in progress. The store owns it, so it is never cancelled along
    /// with the caller that started it.
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var lastScanWasComplete = false
    /// Only this selection has supplied a reconciled scan. Downloads and file
    /// changes must still be in that same selection when the folder acts.
    private var scannedDownloads: PDFFolder.DownloadList?
    private var scannedFolderID: UUID? { scannedDownloads?.folderID }
    private(set) var downloadingPaths = Set<String>()
    private(set) var refusedPaths = Set<String>()
    private(set) var requestingDownloads = false
    var requestedDownloads: Bool { !downloadingPaths.isEmpty }
    var canRequestDownloads: Bool { !requestingDownloads && downloadingPaths.count < waitingPaths.count }
    var downloadStatus: String {
        var parts: [String] = []
        if requestedDownloads { parts.append("Downloading \(downloadingPaths.count.formatted()) from iCloud…") }
        if !refusedPaths.isEmpty {
            parts.append("iCloud couldn’t start \(refusedPaths.count.formatted()) \(refusedPaths.count == 1 ? "download" : "downloads").")
        }
        if parts.isEmpty { return "\(waitingPaths.count.formatted()) not downloaded from iCloud" }
        return parts.joined(separator: " ")
    }

    private func clearDownloads() {
        scannedDownloads = nil
        downloadingPaths = []
        refusedPaths = []
        requestingDownloads = false
    }
    /// Advances when extraction or analysis results are saved.
    private(set) var processingRevision = 0
    /// Advances with `processingRevision`, except when how far a PDF has been read is saved while
    /// it is still being read: that changes only the PDF's saved text and its progress message.
    /// So every saved change to a PDF's processing state or keywords, or to the saved text of a
    /// PDF that is not being read, advances this or `revision`. The library outline and the
    /// reading counts are kept until one of those two moves, so they are not worked out again
    /// after every few pages.
    private(set) var processingStatusRevision = 0
    /// Saved changes to visible keyword evidence outside an ordinary library edit.
    private(set) var keywordRevision = 0
    /// Called after any saved change to records or collections, and after each folder scan.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Unlike page progress, saved keyword changes affect on-device search.
    @ObservationIgnored var onSuggestedKeywordsChange: ((UUID) -> Void)?
    /// Called when a folder scan finishes, whether or not it changed anything.
    @ObservationIgnored var onScan: (() -> Void)?
    /// Called when a folder is chosen or forgotten, before its first scan.
    @ObservationIgnored var onFolderChoice: (() -> Void)?

    static func defaultDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    init(storageDirectory: URL, fileServices: PDFFolderFileServices = .system,
         maximumPDFBytes: Int64 = DocumentLimits.maximumPDFBytes) throws {
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        folder = PDFFolder(supportDirectory: storageDirectory, services: fileServices, maximumPDFBytes: maximumPDFBytes)
        draftsDirectory = storageDirectory.appendingPathComponent("Drafts", isDirectory: true)
        let schema = Schema([PDFRecord.self, PDFCollectionRecord.self])
        let configuration = ModelConfiguration("SheafLocal", schema: schema,
                                               url: storageDirectory.appendingPathComponent("Library.store"),
                                               cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: [configuration])
        container.mainContext.autosaveEnabled = false
        try refresh()
    }

    // MARK: Reading

    var visibleDocuments: [PDFRecord] { documents.filter { !$0.isHidden } }
    /// Whether any PDF is shown. Stops at the first one, where `visibleDocuments` reads every record.
    var hasVisibleDocuments: Bool { documents.contains { !$0.isHidden } }
    var hiddenDocuments: [PDFRecord] { documents.filter(\.isHidden) }
    var activeCollections: [PDFCollectionRecord] { collections.filter { !$0.isArchived } }
    var archivedCollections: [PDFCollectionRecord] { collections.filter(\.isArchived) }
    /// True when the library has records but no folder is chosen, such as after
    /// "Stop using this folder": nothing can be opened until a folder is chosen.
    var needsFolderChoice: Bool { folderName == nil && folderError == nil && !documents.isEmpty }

    func document(_ id: UUID) -> PDFRecord? { documentsByID[id] }

    /// The PDFs with these IDs, each once, in the order `documents` lists them. An ID with no PDF,
    /// such as a branch header's, is left out. Each PDF is looked up by its ID, so no other record
    /// is read, and a library of thousands takes no longer than one of ten.
    func documents(withIDs ids: Set<UUID>) -> [PDFRecord] {
        ids.compactMap { documentPlaces[$0] }.sorted().map { documents[$0] }
    }

    /// Whether `document` is still one of this library's PDFs: saved in its storage, not removed,
    /// and the record the library holds for its ID. A PDF that Start Over or Remove PDFs No Longer
    /// in the Folder… forgot is not, and its tags and collections can no longer be read. None of
    /// its fields is read here before that is known, so it is safe to ask about a forgotten PDF.
    func isInLibrary(_ document: PDFRecord) -> Bool {
        document.modelContext === container.mainContext && !document.isDeleted && documentsByID[document.id] === document
    }

    /// Shown PDFs still in the folder, by contents hash, as of one `revision`.
    @ObservationIgnored private var copiesIndex: (revision: Int, byHash: [String: [PDFRecord]])?
    /// How many times that index was built. Only checks read this.
    @ObservationIgnored private(set) var copiesIndexBuildCount = 0

    /// The other shown PDFs still in the folder whose contents are the same as this one's.
    /// Every record's hash is read once for each saved change, not once for each question.
    func copies(of document: PDFRecord) -> [PDFRecord] {
        guard !document.isMissing else { return [] }
        if copiesIndex?.revision != revision {
            copiesIndexBuildCount += 1
            var byHash: [String: [PDFRecord]] = [:]
            for record in documents where !record.isHidden && !record.isMissing {
                byHash[record.sha256, default: []].append(record)
            }
            copiesIndex = (revision, byHash)
        }
        return (copiesIndex?.byHash[document.sha256] ?? []).filter { $0.id != document.id }
    }

    /// The shown PDFs' tags, counted, as of one `revision`.
    @ObservationIgnored private var tagIndex: (revision: Int, counts: SearchSuggestions.TagCounts)?
    /// How many times that index was built: each a read of every shown PDF's tags. Only checks read this.
    @ObservationIgnored private(set) var tagIndexBuildCount = 0

    /// The shown PDFs' tags that complete the #word the search text ends in, as the search field
    /// offers them. Every shown PDF's tags are read and counted once for each saved change, and only
    /// once the text ends in a #word: not again for each letter typed, nor for any other text.
    func tagCompletions(for query: String) -> [SearchSuggestions.TagCompletion] {
        SearchSuggestions.tagCompletions(for: query) {
            if let tagIndex, tagIndex.revision == revision { return tagIndex.counts }
            tagIndexBuildCount += 1
            let counts = SearchSuggestions.TagCounts(visibleDocuments.flatMap(\.tags))
            tagIndex = (revision, counts)
            return counts
        }
    }

    /// Another window may have deleted this collection or started over.
    /// Avoid reading any stored field, even the ID, until it is still ours.
    func isInLibrary(_ collection: PDFCollectionRecord) -> Bool {
        collection.modelContext === container.mainContext && !collection.isDeleted
            && collections.contains { $0 === collection }
    }

    /// Members the library shows. Hidden PDFs keep their membership but are left out.
    func documents(in collection: PDFCollectionRecord) -> [PDFRecord] {
        guard isInLibrary(collection) else { return [] }
        let id = collection.id
        return documents.filter { !$0.isHidden && $0.collectionIDs.contains(id) }
    }

    func refresh() throws {
        reloadCount += 1
        let context = container.mainContext
        // A sort compares each record many times. Read the SwiftData fields
        // once per record and compare the captured values instead.
        let fetched = try context.fetch(FetchDescriptor<PDFRecord>())
        let records = Self.listOrder(of: fetched.map { sortKey(of: $0) }).map { fetched[$0] }
        let shelves = try context.fetch(FetchDescriptor<PDFCollectionRecord>())
        let keys = shelves.map { (name: $0.name, id: $0.id) }
        let ordered = Self.collectionOrder(of: keys).map { shelves[$0] }
        documents = records
        collections = ordered
        // Each record's ID is read once, for both lookups.
        let ids = records.map(\.id)
        documentsByID = Dictionary(zip(ids, records), uniquingKeysWith: { first, _ in first })
        documentPlaces = Dictionary(zip(ids, ids.indices), uniquingKeysWith: { first, _ in first })
        suggestedKeywords.forget(allBut: Set(documentsByID.keys))
        revision += 1
        reloadIsOwed = false
    }

    /// The two fields `documents` is ordered by, read from the record.
    private func sortKey(of record: PDFRecord) -> (addedAt: Date, relativePath: String) {
        sortKeyReadCount += 1
        return (record.addedAt, record.relativePath)
    }

    /// The order of `documents`, newest first and then by path: for each place in
    /// the list, the index of the key that belongs there. It is handed the keys
    /// and no record, so no comparison can read a record's field again, and the
    /// reads `sortKeyReadCount` counts are the only ones a reload's sort uses.
    nonisolated static func listOrder(of keys: [(addedAt: Date, relativePath: String)]) -> [Int] {
        keys.indices.sorted {
            keys[$0].addedAt != keys[$1].addedAt
                ? keys[$0].addedAt > keys[$1].addedAt
                : keys[$0].relativePath < keys[$1].relativePath
        }
    }

    nonisolated static func collectionOrder(of keys: [(name: String, id: UUID)]) -> [Int] {
        keys.indices.sorted {
            let order = keys[$0].name.localizedStandardCompare(keys[$1].name)
            return order != .orderedSame ? order == .orderedAscending : keys[$0].id.uuidString < keys[$1].id.uuidString
        }
    }

    // MARK: The chosen folder

    /// Looks up the saved folder choice without scanning, so a launch can show
    /// the saved library and its folder's name at once. A folder chosen or
    /// forgotten meanwhile wins over what this found.
    func loadFolderChoice() async {
        let generation = folderRevision
        do {
            let selection = try await folder.selection()
            guard generation == folderRevision else { return }
            folderName = selection?.displayName
        } catch {
            guard generation == folderRevision else { return }
            folderFailure = error
        }
    }

    /// Remembers the folder the user picked and scans it. Choosing a different
    /// folder keeps every record: PDFs also present in the new folder keep their
    /// personal fields, and the rest are marked missing.
    @discardableResult
    func connectFolder(_ url: URL, reconnecting: Bool = false) async -> Bool {
        do {
            folderName = try await folder.choose(url, reconnecting: reconnecting).displayName
            folderRevision += 1
            expireFileUndo()
            // Download was asked for in the folder chosen before, and the list is
            // that folder's. Neither says anything about this one: its first scan
            // lists its own PDFs, and they are downloaded only when asked.
            clearDownloads()
            waitingPaths = []
            // The error and the items that could not be read are the earlier
            // folder's too, or a refused choice's. This folder's first scan sets
            // both for this folder, and a scan that fails still sets the error.
            folderFailure = nil
            folderIssues = []
            onFolderChoice?()
        } catch {
            folderFailure = error
            return false
        }
        await scanFolder()
        return folderError == nil
    }

    /// Forgets the folder. Records and personal fields stay; the folder is untouched.
    func disconnectFolder() async {
        do {
            try await folder.disconnect()
            folderRevision += 1
            expireFileUndo()
            clearDownloads()
            folderName = nil; folderFailure = nil; folderIssues = []; waitingPaths = []
            onFolderChoice?()
        } catch {
            folderFailure = error
        }
    }

    /// Scans the chosen folder and records what it found. Call at launch and
    /// whenever the app becomes active; a call during a scan runs one more scan
    /// after it. Files that have not changed are not read again. The caller that
    /// starts a scan waits for it to finish, but the scan belongs to the store:
    /// cancelling that caller neither ends the scan nor drops a rescan that
    /// another caller asked for.
    private static let scanLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Sheaf", category: "FolderScan")

    func scanFolder() async {
        guard !isScanningFolder else { rescanRequested = true; return }
        isScanningFolder = true
        let task = Task {
            defer { isScanningFolder = false; scanTask = nil }
            repeat {
                rescanRequested = false
                lastScanWasComplete = false
                do {
                    guard let selection = try await folder.selection() else { folderName = nil; return }
                    folderName = selection.displayName
                    let known = documents.map {
                        PDFFolder.Fingerprint(relativePath: $0.relativePath, sha256: $0.sha256,
                                              byteCount: $0.byteCount, modifiedAt: $0.fileModifiedAt)
                    }
                    let generation = folderRevision
                    let writes = folderWrites
                    let scan = try await folder.scan(known: known)
                    guard generation == folderRevision, writes == folderWrites else { rescanRequested = true; continue }
                    guard let plan = reconcile(observed: scan.observations, scanIsComplete: scan.isComplete) else { return }
                    waitingPaths = plan.notDownloaded
                    lastScanWasComplete = scan.isComplete
                    if let previous = scannedDownloads, !downloadingPaths.isEmpty || !refusedPaths.isEmpty {
                        let same = waitingPaths.filter { scan.downloads.stillLists($0, from: previous) }
                        downloadingPaths.formIntersection(same)
                        refusedPaths.formIntersection(same)
                    }
                    scannedDownloads = scan.downloads
                    folderIssues = scan.issues
                    folderFailure = nil
                    Self.scanLog.info("Folder scan found \(scan.observations.count, privacy: .public) PDFs, complete: \(scan.isComplete, privacy: .public)")
                    onScan?()
                } catch is CancellationError {
                    // Nothing cancels the store's own task; an ended scan is not a folder error.
                    return
                } catch PDFFolder.FolderError.superseded {
                    // The folder was chosen again or forgotten while its files were being
                    // read. That is not a folder error: scan whatever is chosen now.
                    rescanRequested = true
                    continue
                } catch {
                    folderFailure = error
                    // The kind of failure only: a message can name the folder or a file.
                    Self.scanLog.error("Folder scan failed: \(String(describing: type(of: error)), privacy: .public) \(String(describing: error as? PDFFolder.FolderError), privacy: .public)")
                    return
                }
            } while rescanRequested
        }
        scanTask = task
        await task.value
    }

    /// Asks iCloud to download the PDFs the last scan could not read. They join
    /// the library on a later scan, once their contents are on this device.
    func downloadWaitingPDFs() async {
        guard canRequestDownloads, let list = scannedDownloads else { return }
        let folderID = list.folderID
        let paths = waitingPaths.filter { !downloadingPaths.contains($0) }
        requestingDownloads = true
        defer { if folderID == scannedFolderID { requestingDownloads = false } }
        do {
            let result = try await folder.requestDownloads(relativePaths: paths, from: list)
            guard let current = scannedDownloads, current.folderID == folderID else { return }
            let same = waitingPaths.filter { current.stillLists($0, from: list) }
            downloadingPaths.formUnion(result.accepted.intersection(same))
            refusedPaths = result.refused.intersection(same)
        } catch {
            guard folderID == scannedFolderID else { return }
            folderFailure = error
        }
    }

    /// Adds a PDF the user shared or scanned to the top of the chosen folder and
    /// to the library. A PDF whose exact contents the library already has is not
    /// copied again. Returns the record, or nil with `errorMessage` set. A save
    /// whose task is cancelled returns nil without a message: cancelled before
    /// the copy it leaves the folder alone, and cancelled after it the PDF still
    /// gets its record from the scan that follows, which the store owns.
    @discardableResult
    func addPDF(from source: URL, suggestedName: String, context: String = "") async -> PDFRecord? {
        if case .added(let record) = await addPDFReportingOutcome(from: source, suggestedName: suggestedName, context: context) {
            return record
        }
        return nil
    }

    /// An import also needs hidden duplicates and names held by missing
    /// records. The index for the visible Copies list omits both.
    private struct BatchLookup {
        let revision: Int
        var candidates: [String: [UUID]] = [:]
        var heldNames = Set<String>()
    }

    /// A read of the catalog to plan a batch. Only checks read this counter.
    @ObservationIgnored private(set) var batchLookupBuildCount = 0

    private func batchLookup(for digests: Set<String>) -> BatchLookup {
        batchLookupBuildCount += 1
        var result = BatchLookup(revision: revision)
        for record in documents where isInLibrary(record) {
            let digest = record.sha256, path = record.relativePath
            if digests.contains(digest), !record.isMissing {
                result.candidates[digest, default: []].append(record.id)
            }
            if !path.unicodeScalars.contains("/") {
                result.heldNames.insert(PDFFolder.caseFolded(path))
            }
        }
        return result
    }

    /// Adds PDFs the user picked or dropped to the top of the chosen folder and to the
    /// library, each under its own name, as `addPDF` adds one: nothing is replaced, and a
    /// PDF is not copied when the library already has its exact contents or an earlier PDF
    /// in the list had them. The folder is scanned once before the copies and once after
    /// them, not twice for each PDF. Each PDF is read with the access its URL carries.
    /// Returns the record of the last PDF that has one, for the caller to open;
    /// `errorMessage` says why any of them was not added. A cancelled add copies nothing
    /// more and returns nil without a message, and what it copied before still gets its
    /// record from the scan that follows, which the store owns.
    @discardableResult
    func addPDFs(from sources: [URL]) async -> PDFRecord? {
        guard !sources.isEmpty, !Task.isCancelled else { return nil }
        let generation = folderRevision
        let destination: PDFFolderLease
        do { destination = try await folder.folderLease() }
        catch { errorMessage = error.localizedDescription; return nil }
        var given: [PDFFolder.ImportSource] = []
        for source in sources {
            guard !Task.isCancelled, importStillCurrent(generation) else { return nil }
            if let identified = await reading(source, { try await folder.identify(source) }) { given.append(identified) }
        }
        guard !given.isEmpty, !Task.isCancelled else { return nil }
        // Reconcile first, once for them all: a remembered duplicate may have been
        // removed or replaced in Finder since the app last became active.
        await scanFolder()
        // A scan that was already running runs once more; wait for that pass too.
        while let scan = scanTask { await scan.value }
        guard !Task.isCancelled, importStillCurrent(generation) else { return nil }
        // Keep only IDs across suspensions. Any intervening library edit
        // can change the names or candidate order, including during a hash.
        let wanted = Set(given.map(\.digest))
        var lookup = batchLookup(for: wanted)
        func currentLookup() -> BatchLookup {
            if lookup.revision != revision { lookup = batchLookup(for: wanted) }
            return lookup
        }
        var found: [String: UUID] = [:], copies: [String: String] = [:]
        // The contents of each PDF found or copied, in the order given.
        var order: [String] = []
        for identified in given {
            guard importStillCurrent(generation) else { return nil }
            let source = identified.url, digest = identified.digest
            // A PDF given twice is copied once.
            if found[digest] == nil, copies[digest] == nil {
                let ids = currentLookup().candidates[digest] ?? []
                if let existing = await availableCopy(of: digest, in: destination, candidateIDs: ids) {
                    found[digest] = existing.id
                } else {
                    // The last point at which a cancelled add copies nothing more. A check of a PDF
                    // the library has that was called off fails and comes here too.
                    guard !Task.isCancelled, importStillCurrent(generation) else { break }
                    // A name a record holds at the top of the folder is taken even while its file is
                    // away, as for one PDF. A copy made here is in the folder, so its name is taken too.
                    let held = currentLookup().heldNames
                    let name = source.deletingPathExtension().lastPathComponent
                    guard let path = await reading(source, {
                        try await folder.add(from: identified, to: destination, suggestedName: name, heldNames: held)
                    }) else { continue }
                    copies[digest] = path
                }
            }
            order.append(digest)
        }
        if !copies.isEmpty {
            // One scan records every copy. It belongs to the store, so it runs to its end even
            // when this add is cancelled.
            await scanFolder()
            // A scan that was already running did not see the new files; it runs once more.
            while let scan = scanTask { await scan.value }
        }
        guard await canFinishImport(in: destination), !Task.isCancelled else { return nil }
        for digest in order {
            guard let path = copies.removeValue(forKey: digest) else { continue }
            if let id = currentLookup().candidates[digest]?.first(where: { document($0)?.relativePath == path }) {
                found[digest] = id
            } else {
                errorMessage = "“\(path)” was saved in your folder. Sheaf will look for it on the next scan."
            }
        }
        for digest in order.reversed() {
            if let id = found[digest], let record = document(id), isInLibrary(record),
               !record.isMissing, record.sha256 == digest { return record }
        }
        return nil
    }

    private func importStillCurrent(_ generation: Int) -> Bool {
        guard generation == folderRevision else {
            errorMessage = PDFFolder.FolderError.destinationChanged.localizedDescription
            return false
        }
        return true
    }

    private func canFinishImport(in destination: PDFFolderLease) async -> Bool {
        // Even without a new choice, another directory can take this path.
        let current = folderRevision
        if await folder.stillInDirectory(of: destination), current == folderRevision { return true }
        errorMessage = PDFFolder.FolderError.destinationChanged.localizedDescription
        return false
    }

    /// An evicted or unreadable copy says nothing about the next one. Check
    /// local bytes in library order, including hidden records, without asking
    /// the provider to download anything on the user's behalf.
    private func availableCopy(of digest: String, in destination: PDFFolderLease,
                               candidateIDs: [UUID]? = nil) async -> PDFRecord? {
        let generation = folderRevision
        let ids = candidateIDs ?? documents.compactMap { $0.sha256 == digest && !$0.isMissing ? $0.id : nil }
        for id in ids {
            guard !Task.isCancelled, generation == folderRevision else { return nil }
            guard let record = document(id), isInLibrary(record), !record.isMissing, record.sha256 == digest else { continue }
            let path = record.relativePath
            guard let file = try? await folder.open(relativePath: path, requestingDownload: false),
                  file.folder === destination, (try? await folder.digest(of: file.url)) == digest,
                  await folder.isUnchanged(file),
                  !Task.isCancelled, generation == folderRevision, isInLibrary(record),
                  !record.isMissing, record.relativePath == path, record.sha256 == digest else { continue }
            return record
        }
        return nil
    }

    /// Reads a PDF the user picked or dropped, with the access its URL carries and only while
    /// `read` runs. Answers nil when that fails, with `errorMessage` saying what it says when
    /// one PDF is added.
    private func reading<Value: Sendable>(_ source: URL, _ read: () async throws -> Value) async -> Value? {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        do {
            return try await read()
        } catch is CancellationError {
            // Called off. That is not a failure to show the user.
        } catch PDFFolder.FolderError.tooLarge(let limit) {
            errorMessage = "“\(source.lastPathComponent)”\n" + PDFFolder.FolderError.tooLarge(limit).localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
        return nil
    }

    /// What became of a PDF the user shared or scanned.
    enum AddOutcome {
        /// The PDF is in the folder and has its record, with any shared note saved.
        case added(PDFRecord)
        /// The PDF is in the folder at this path, but its library entry is not
        /// finished: its record is still to come from a later scan, or its shared
        /// note could not be saved. It must not be copied again.
        case copied(path: String, sha256: String, destination: PDFFolderLease)
        /// Nothing was copied into the folder.
        case notCopied
    }

    /// `addPDF`, reporting also whether the folder got a copy when no record can
    /// be returned. A caller that retries needs that: a PDF that was copied must
    /// never be copied a second time. A save cancelled after its copy answers
    /// `copied`, and one cancelled before it answers `notCopied`.
    func addPDFReportingOutcome(from source: URL, suggestedName: String, context: String = "",
                                onCopied: (String, String, PDFFolderLease) async throws -> Void = { _, _, _ in }) async -> AddOutcome {
        // Set once the PDF is in the folder, so nothing after that answers "not copied".
        var copied: AddOutcome?
        do {
            try Task.checkCancellation()
            let generation = folderRevision
            let destination = try await folder.folderLease()
            let identified = try await folder.identify(source)
            let digest = identified.digest
            // Reconcile first: a remembered duplicate may have been removed or
            // replaced in Finder since the app last became active.
            await scanFolder()
            // A scan that was already running runs once more; wait for that pass too.
            while let scan = scanTask { await scan.value }
            try Task.checkCancellation()
            guard importStillCurrent(generation) else { return .notCopied }
            let record: PDFRecord
            if let existing = await availableCopy(of: digest, in: destination) {
                record = existing
            } else {
                // The last point at which a cancelled save copies nothing.
                try Task.checkCancellation()
                // A name a record holds at the top of the folder is taken even while its file is
                // away, such as in the Trash: the next scan would give a new PDF under it that
                // record and everything written about it. Capitals do not count, as on most volumes.
                let held = Set(documents.lazy.map(\.relativePath).filter { !$0.unicodeScalars.contains("/") }
                    .map { PDFFolder.caseFolded($0) })
                guard importStillCurrent(generation) else { return .notCopied }
                let path = try await folder.add(from: identified, to: destination,
                                                suggestedName: suggestedName, heldNames: held)
                copied = .copied(path: path, sha256: digest, destination: destination)
                // Told before the scan, which walks the whole folder: a caller that
                // writes this down keeps it even if the app ends during that scan.
                do { try await onCopied(path, digest, destination) } catch { return .copied(path: path, sha256: digest, destination: destination) }
                await scanFolder()
                // A scan that was already running did not see the new file; it runs once more.
                while let scan = scanTask { await scan.value }
                guard await canFinishImport(in: destination) else {
                    return .copied(path: path, sha256: digest, destination: destination)
                }
                try Task.checkCancellation()
                guard let added = documents.first(where: { $0.relativePath == path && $0.sha256 == digest }) else {
                    errorMessage = "“\(path)” was saved in your folder. Sheaf will look for it on the next scan."
                    return .copied(path: path, sha256: digest, destination: destination)
                }
                record = added
            }
            // A retry after publishing the file must still commit its shared note
            // before acknowledging the durable intake batch.
            guard saveSharedNote(context, on: record) else { return .copied(path: record.relativePath, sha256: digest, destination: destination) }
            return .added(record)
        } catch is CancellationError {
            // The save was called off. That is not a failure to show the user.
            return copied ?? .notCopied
        } catch PDFFolder.FolderError.tooLarge(let limit) {
            errorMessage = "“\(source.lastPathComponent)”\n" + PDFFolder.FolderError.tooLarge(limit).localizedDescription
            return copied ?? .notCopied
        } catch {
            errorMessage = error.localizedDescription
            return copied ?? .notCopied
        }
    }

    /// Fast path for new, distinct PDFs. A collision, edit, missing proof or
    /// failed copy leaves the rest to the normal per-attachment path. Publish
    /// each receipt before attempting another file, even if cancellation arrives.
    func publishSharedPDFs(_ names: [String], from batch: URL, queue: IntakeQueue) async throws
        -> [String: IntakeQueue.AddedFile] {
        let generation = folderRevision
        guard let destination = try? await folder.folderLease() else { return [:] }
        var sources: [PDFFolder.ImportSource] = []
        var digests = Set<String>()
        for name in names {
            try Task.checkCancellation()
            guard let source = try? await folder.identify(batch.appendingPathComponent(name)),
                  digests.insert(source.digest).inserted else { return [:] }
            sources.append(source)
        }
        await scanFolder()
        while let scan = scanTask { await scan.value }
        guard generation == folderRevision, lastScanWasComplete, folderError == nil else { return [:] }
        var lookup = batchLookup(for: digests)
        guard lookup.candidates.isEmpty, let share = await folder.beginShare(in: destination) else { return [:] }
        var receipts: [String: IntakeQueue.AddedFile] = [:]
        do {
            for (name, source) in zip(names, sources) {
                guard generation == folderRevision, revision == lookup.revision, !Task.isCancelled else { break }
                guard let path = try? await folder.add(from: source, to: destination,
                                                       suggestedName: Self.sharedStem(name), heldNames: lookup.heldNames,
                                                       share: share) else { break }
                lookup.heldNames.insert(PDFFolder.caseFolded(path))
                let identity = await sharedFileIdentity(at: path, in: destination)
                let receipt = IntakeQueue.AddedFile(name: name, path: path, sha256: source.digest,
                                                    originalFile: identity, destination: destination.directoryID)
                // As with the single-file callback, retry a transient progress
                // write once before leaving the batch in the inbox.
                do { try await queue.noteAdded(receipt, for: batch) }
                catch { try await queue.noteAdded(receipt, for: batch) }
                receipts[name] = receipt
            }
        } catch {
            await folder.endShare(share)
            throw error
        }
        await folder.endShare(share)
        if !receipts.isEmpty {
            await scanFolder()
            while let scan = scanTask { await scan.value }
        }
        try Task.checkCancellation()
        return receipts
    }

    static func sharedStem(_ filename: String) -> String {
        let name = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        // A leading mark or joiner can form one Character with the batch
        // separator. Remove only the literal hyphen after the number.
        let scalars = name.unicodeScalars
        guard let dash = scalars.firstIndex(of: "-"), dash != scalars.startIndex,
              String(scalars[..<dash]).allSatisfy(\.isNumber) else { return name }
        return String(scalars[scalars.index(after: dash)...])
    }

    /// What a retry finds of a PDF that an earlier add copied into the folder.
    enum EarlierCopy {
        /// It has its record, wherever in the folder it is now, with any shared note saved.
        case added(PDFRecord)
        /// It is still in the folder without a finished library entry, or the
        /// folder cannot say just now. Try again later.
        case waiting
        case otherFolder
        /// The folder was read and the copy is not in it: the user removed or
        /// replaced it. Sheaf does not put a deleted file back.
        case gone
    }

    /// The copy may be unreadable during its first scan. Its file identity can
    /// still distinguish a later move from a different copy with the same bytes.
    func sharedFileIdentity(at path: String, in lease: PDFFolderLease) async -> IntakeQueue.AddedFile.FileIdentity? {
        guard PDFLibraryPath.isValid(path), await folder.stillInDirectory(of: lease) else { return nil }
        return await Self.fileIdentity(at: path, in: lease)
    }

    @concurrent
    private nonisolated static func fileIdentity(at path: String, in folder: PDFFolderLease) async
        -> IntakeQueue.AddedFile.FileIdentity? {
        let url = PDFLibraryPath.components(of: path).reduce(folder.rootURL) { $0.appendingPathComponent($1) }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return .init(device: info.st_dev, inode: info.st_ino)
    }

    /// Finish only the pending note. A digest identifies content, not the record
    /// the user annotated. Prefer the recorded path, even when a newer copy exists.
    func earlierCopy(_ copy: IntakeQueue.AddedFile, context: String, justScanned: Bool = false) async -> EarlierCopy {
        let path = copy.path, digest = copy.sha256, revision = folderRevision
        guard PDFLibraryPath.isValid(path) else { return .waiting }
        // Check before interpreting either an exact match or an absence. An
        // empty destination cannot tell us that the user removed the original.
        let pending = context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : copy.destination
        if let pending, let current = try? await folder.folderLease(), current.directoryID != pending {
            return .otherFolder
        }
        if !justScanned { await scanFolder() }
        while let scan = scanTask { await scan.value }
        guard folderName != nil, folderError == nil, !waitingPaths.contains(path),
              let lease = try? await folder.folderLease(), revision == folderRevision else { return .waiting }

        if let pending, lease.directoryID != pending { return .otherFolder }
        let target: PDFRecord
        if let exact = documents.first(where: { !$0.isMissing && $0.relativePath == path && $0.sha256 == digest }) {
            target = exact
        } else {
            guard !justScanned, lastScanWasComplete, let removed = await Self.copyIsRemoved(from: path, in: lease),
                  revision == folderRevision else { return .waiting }
            if !removed {
                // A different file can occupy the old path even when the original
                // was moved successfully. First rule out an unreadable original.
                guard let file = try? await folder.open(relativePath: path, requestingDownload: false),
                      let matches = try? await folder.contentMatches(file, sha256: digest),
                      revision == folderRevision else { return .waiting }
                if matches { return .waiting }
            }
            let matches = documents.filter { !$0.isMissing && $0.sha256 == digest }
            guard let moved = matches.first else { return .gone }
            // Older receipts can still match the exact path, but digest alone
            // cannot tell a move from a deletion followed by an unrelated copy.
            guard matches.count == 1, let original = copy.originalFile,
                  await Self.fileIdentity(at: moved.relativePath, in: lease) == original else { return .waiting }
            target = moved
        }
        let candidate = target.relativePath
        guard let file = try? await folder.open(relativePath: candidate, requestingDownload: false),
              file.folder === lease, (try? await folder.contentMatches(file, sha256: digest)) == true,
              revision == folderRevision, target.relativePath == candidate, !target.isMissing,
              target.sha256 == digest, document(target.id) === target else { return .waiting }
        return saveSharedNote(context, on: target) ? .added(target) : .waiting
    }

    /// Looks at the place an earlier copy was put, off the main actor. Reads,
    /// never writes. True when no file is there, false when one is, and nil
    /// when the folder cannot say.
    @concurrent
    private nonisolated static func copyIsRemoved(from path: String, in folder: PDFFolderLease) async -> Bool? {
        let url = PDFLibraryPath.components(of: path).reduce(folder.rootURL) { $0.appendingPathComponent($1) }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            // "No such file" is an answer only while the folder itself is there.
            return errno == ENOENT && lstat(folder.rootURL.path, &info) == 0 ? true : nil
        }
        return (info.st_mode & S_IFMT) != S_IFREG
    }

    /// Adds a shared note to a PDF's notes. A PDF that already has notes keeps
    /// them; the shared note joins them as new paragraphs unless its paragraphs
    /// are already there, in order (a retry). Returns false if the save failed.
    private func saveSharedNote(_ context: String, on record: PDFRecord) -> Bool {
        let sharedNote = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sharedNote.isEmpty else { return true }
        let merged: String
        if record.context.isEmpty {
            merged = context
        } else {
            func paragraphs(_ text: String) -> [String] {
                text.components(separatedBy: "\n\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            let have = paragraphs(record.context), want = paragraphs(sharedNote)
            // Match the entire note without restarting a long repeated prefix at every paragraph.
            guard have.firstRange(of: want) == nil else { return true }
            merged = record.context + "\n\n" + sharedNote
        }
        return update(record, title: record.title, context: merged, tags: record.tags,
                      collectionIDs: Set(record.collectionIDs))
    }

    // MARK: Folder scans

    /// Records what a folder scan found. A file keeps its record when its contents
    /// change at the same path, and when identical contents turn up at a new path
    /// after the old path is gone. A record whose file is gone is marked missing,
    /// never removed. Returns nil if the changes could not be saved.
    @discardableResult
    func reconcile(observed: [PDFFileObservation], scanIsComplete: Bool, at date: Date = .now) -> PDFLibraryPlan? {
        let records = documents
        let known = records.map(\.known)
        let plan = PDFLibraryPlan.make(known: known, observed: observed, scanIsComplete: scanIsComplete)
        // Use the same paths and first-record precedence as the planner. After
        // present files are checked, reserve new destinations in this lookup too.
        var byPath = Dictionary(zip(known.lazy.map(\.relativePath), records), uniquingKeysWith: { first, _ in first })
        var changes: [(PDFRecord, () -> Void)] = []

        for file in plan.present {
            guard let record = byPath[file.relativePath] else { continue }
            // Without readable bytes the size and date describe a placeholder, not the file.
            let measured = file.sha256 != nil
            let sizeChanged = measured && record.byteCount != file.byteCount
            let dateChanged = measured && file.modifiedAt != nil && record.fileModifiedAt != file.modifiedAt
            guard record.isMissing || sizeChanged || dateChanged else { continue }
            changes.append((record, {
                record.missingSince = nil
                if sizeChanged { record.byteCount = file.byteCount }
                if dateChanged { record.fileModifiedAt = file.modifiedAt }
            }))
        }
        for change in plan.revised {
            guard let record = documentsByID[change.id], let digest = change.file.sha256 else { continue }
            changes.append((record, {
                record.sha256 = digest
                record.byteCount = change.file.byteCount
                record.fileModifiedAt = change.file.modifiedAt
                record.missingSince = nil
                // Text and analysis of the earlier contents no longer describe this file.
                record.processingState = .queued
                record.processingMessage = nil
                record.textRevision = nil
                record.insights = nil
                record.analysisFailedRevision = nil
            }))
        }
        for change in plan.moved {
            let path = change.file.relativePath
            guard let record = documentsByID[change.id], byPath[path] == nil else { continue }
            byPath[path] = record
            changes.append((record, {
                record.relativePath = path
                record.byteCount = change.file.byteCount
                record.fileModifiedAt = change.file.modifiedAt ?? record.fileModifiedAt
                record.missingSince = nil
                if !record.titleIsCustom { record.title = PDFLibraryPath.defaultTitle(for: path) }
            }))
        }
        for id in plan.missing {
            guard let record = documentsByID[id], !record.isMissing else { continue }
            changes.append((record, { record.missingSince = date }))
        }
        let additions: [PDFRecord] = plan.added.compactMap { file in
            guard let digest = file.sha256, byPath[file.relativePath] == nil else { return nil }
            let record = PDFRecord(file: file, sha256: digest, addedAt: date)
            byPath[file.relativePath] = record
            return record
        }

        guard !changes.isEmpty || !additions.isEmpty else { return plan }
        let saved = commit(changes.map(\.0)) {
            for (_, apply) in changes { apply() }
            for record in additions { container.mainContext.insert(record) }
        }
        return saved ? plan : nil
    }

    // MARK: Personal fields

    /// An empty title returns the PDF to its file name.
    @discardableResult
    func update(_ document: PDFRecord, title: String, context: String, tags: [String],
                collectionIDs: Set<UUID>) -> Bool {
        guard canChange(document) else { return false }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = PDFLibraryPath.defaultTitle(for: document.relativePath)
        // A rename may have made the filename match a title the user wrote.
        // Saving another field keeps that choice. An empty title explicitly clears it.
        let keepWrittenTitle = document.titleIsCustom && title == document.title
        let existing = Set(collections.map(\.id))
        return commit([document], reloads: false) {
            document.title = title.isEmpty ? fallback : title
            document.titleIsCustom = !title.isEmpty && (keepWrittenTitle || title != fallback)
            document.context = context
            document.tags = TagNormalizer.normalize(tags)
            document.collectionIDs = collectionIDs.intersection(existing).sorted()
        }
    }

    /// Adds a PDF to one collection or takes it out of it. Nothing else about the
    /// PDF changes: its title, notes, tags, and its other memberships, including
    /// those of archived collections, stay as they are.
    @discardableResult
    func setCollectionMembership(_ isMember: Bool, of document: PDFRecord, in collection: PDFCollectionRecord) -> Bool {
        guard canChange(document), canChange(collection) else { return false }
        let id = collection.id
        guard document.collectionIDs.contains(id) != isMember else { return true }
        return commit([document], reloads: false) {
            if isMember { document.collectionIDs = (document.collectionIDs + [id]).sorted() }
            else { document.collectionIDs.removeAll { $0 == id } }
        }
    }

    /// Titles, notes, tags and collections as one file to keep or carry to
    /// another device. Every PDF is listed, hidden and missing ones included, by
    /// its content hash and its path in the folder. Titles are listed only when
    /// the user wrote them. No PDF contents and no absolute paths are included.
    func exportMetadata(at date: Date = .now) -> PDFLibraryExport {
        let shelves = collections.map { (id: $0.id, entry: PDFLibraryExport.CollectionEntry(name: $0.name, archived: $0.isArchived)) }
        let names = Dictionary(shelves.map { ($0.id, $0.entry.name) }, uniquingKeysWith: { first, _ in first })
        // Compare names once per export, only if a PDF has multiple memberships.
        // Equal ranks preserve the input order of names that sort together.
        lazy var ranked: [UUID: (name: String, rank: Int)] = {
            var result: [UUID: (name: String, rank: Int)] = [:]
            var previous: String?
            var rank = 0
            for (id, name) in names.sorted(by: { $0.value.localizedStandardCompare($1.value) == .orderedAscending }) {
                if let previous, previous.localizedStandardCompare(name) != .orderedSame { rank += 1 }
                result[id] = (name, rank)
                previous = name
            }
            return result
        }()
        func membershipNames(_ ids: [UUID]) -> [String] {
            guard ids.count > 1 else { return ids.compactMap { names[$0] } }
            return ids.compactMap { ranked[$0] }.sorted { $0.rank < $1.rank }.map(\.name)
        }

        // Sort the snapshots so comparisons never reread SwiftData fields.
        var pdfs = documents.map { record in
            PDFLibraryExport.PDFEntry(
                sha256: record.sha256, relativePath: record.relativePath,
                title: record.titleIsCustom ? record.title : nil, notes: record.context, tags: record.tags,
                collections: membershipNames(record.collectionIDs))
        }
        pdfs.sort { $0.relativePath != $1.relativePath ? $0.relativePath < $1.relativePath : $0.sha256 < $1.sha256 }
        return PDFLibraryExport(exportedAt: date, collections: shelves.map(\.entry), pdfs: pdfs)
    }

    /// Adds what an exported file holds to this library, never replacing what
    /// this device already has. A PDF is matched by content hash and path
    /// together, then by a hash only one record here has, then by path. A
    /// matched PDF gets the file's title and notes only where its own are empty,
    /// and gains the file's tags and collections beside its own. Collections not
    /// here yet are created; existing ones keep their archived state. No PDF
    /// record is created or removed, and nothing is hidden, shown, or marked
    /// missing. Everything is saved at once. Returns how many PDFs matched, were
    /// filled, kept a differing title or notes of their own, and had no match, and
    /// how many collections were created, or nil with `errorMessage` set if the
    /// save failed, in which case nothing changed.
    @discardableResult
    func importMetadata(_ export: PDFLibraryExport, at date: Date = .now) -> PDFLibraryExport.ImportResult? {
        func key(_ name: String) -> String { name.folding(options: [.caseInsensitive], locale: nil) }
        var collectionsByName: [String: UUID] = [:]
        for collection in collections {
            let folded = key(collection.name)
            if collectionsByName[folded] == nil { collectionsByName[folded] = collection.id }
        }
        var created: [PDFCollectionRecord] = []
        func collectionID(named raw: String, archived: Bool) -> UUID? {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let folded = key(name)
            if let id = collectionsByName[folded] { return id }
            let collection = PDFCollectionRecord(name: name, createdAt: date)
            if archived { collection.archivedAt = date }
            created.append(collection)
            let id = collection.id
            collectionsByName[folded] = id
            return id
        }
        for entry in export.collections { _ = collectionID(named: entry.name, archived: entry.archived) }

        // Many PDFs list the same names. Only reuse an exact spelling, and
        // keep at most as many spellings as there are resolved collections.
        var membershipsByName: [String: (raw: String, id: UUID)] = [:]
        func membershipID(_ raw: String) -> UUID? {
            if let cached = membershipsByName[raw], cached.raw.utf8.elementsEqual(raw.utf8) { return cached.id }
            guard let id = collectionID(named: raw, archived: false) else { return nil }
            if membershipsByName.count < collectionsByName.count { membershipsByName[raw] = (raw, id) }
            return id
        }

        // Each record is matched at most once, in order of how sure the match is.
        var claimed = Set<UUID>()
        var matches: [(record: PDFRecord, entry: PDFLibraryExport.PDFEntry)] = []
        var pending = export.pdfs
        func match(_ find: (PDFLibraryExport.PDFEntry) -> PDFRecord?) {
            pending = pending.filter { entry in
                guard let record = find(entry), claimed.insert(record.id).inserted else { return true }
                matches.append((record, entry))
                return false
            }
        }
        if !pending.isEmpty {
            let byPath = Dictionary(documents.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
            match { entry in byPath[entry.relativePath].flatMap { $0.sha256 == entry.sha256 ? $0 : nil } }
            if !pending.isEmpty {
                // Uniqueness still includes PDFs claimed by an exact match.
                let byHash = Dictionary(grouping: documents, by: \.sha256)
                match { entry in byHash[entry.sha256].flatMap { $0.count == 1 ? $0[0] : nil } }
                match { entry in byPath[entry.relativePath] }
            }
        }

        var changes: [(PDFRecord, () -> Void)] = []
        var kept = 0
        for (record, entry) in matches {
            // Use the same values for merging and detecting changes, reading each field once.
            let oldTitle = record.title, wasCustom = record.titleIsCustom
            let oldNotes = record.context, oldTags = record.tags, oldIDs = record.collectionIDs
            let written = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Exports include only written titles, even when the receiving file has that name.
            let title = !wasCustom && !written.isEmpty ? written : oldTitle
            let titleIsCustom = wasCustom || !written.isEmpty
            let ownNotes = oldNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            let fileNotes = entry.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = !ownNotes.isEmpty || fileNotes.isEmpty ? oldNotes : entry.notes
            if (wasCustom && !written.isEmpty && written != oldTitle) ||
               (!ownNotes.isEmpty && !fileNotes.isEmpty && fileNotes != ownNotes) {
                kept += 1
            }
            let tags = TagNormalizer.normalize(oldTags + entry.tags)
            let oldMemberships = Set(oldIDs)
            let memberships = oldMemberships.union(entry.collections.compactMap { membershipID($0) })
            let collectionIDs = memberships == oldMemberships ? oldIDs : memberships.sorted()
            guard title != oldTitle || titleIsCustom != wasCustom || notes != oldNotes ||
                  tags != oldTags || collectionIDs != oldIDs else { continue }
            changes.append((record, {
                record.title = title
                record.titleIsCustom = titleIsCustom
                record.context = notes
                record.tags = tags
                record.collectionIDs = collectionIDs
            }))
        }

        let result = PDFLibraryExport.ImportResult(matched: matches.count, filled: changes.count, kept: kept,
                                                   unmatched: pending.count, collectionsCreated: created.count)
        guard !changes.isEmpty || !created.isEmpty else { return result }
        let modelContext = container.mainContext
        let saved = commit(changes.map(\.0), {
            for collection in created { modelContext.insert(collection) }
            for (_, apply) in changes { apply() }
        }, undo: {
            // A failed save keeps none of the collections this import made.
            for collection in created where collection.modelContext != nil && !collection.isDeleted {
                modelContext.delete(collection)
            }
        })
        return saved ? result : nil
    }

    /// Only active memberships can be edited. A restored draft can still
    /// contain a choice that has since been archived or deleted. Use the
    /// same choices for the conflict preview and for Save.
    func editorCollectionIDs(_ selected: Set<UUID>, current: Set<UUID>) -> Set<UUID> {
        editorMemberships(baseline: [], edited: selected, current: current).edited
    }

    // Resolve all sides of the edit from the same read of each live collection.
    private func editorMemberships(baseline: Set<UUID>, edited: Set<UUID>, current: Set<UUID>)
        -> (baseline: Set<UUID>, edited: Set<UUID>, current: Set<UUID>) {
        var opened = Set<UUID>(), typed = Set<UUID>(), saved = Set<UUID>()
        for collection in collections {
            let id = collection.id
            let isMember = current.contains(id)
            if isMember { saved.insert(id) }
            let archived = collection.isArchived
            if archived ? isMember : baseline.contains(id) { opened.insert(id) }
            if archived ? isMember : edited.contains(id) { typed.insert(id) }
        }
        return (opened, typed, saved)
    }

    /// Saves an editor's changes over whatever is current. Fields the editor did
    /// not touch keep their current values. Returns the fields that changed
    /// elsewhere in the meantime, which need the user's choice, or nil if the
    /// save failed or the PDF is no longer in the library.
    ///
    /// Two things that happen between the typing and Save are nobody's edit and
    /// are never reported. A title that is not the user's own is the file's name,
    /// which a scan sets again when the file is renamed: a typed title replaces
    /// it, and an untouched one goes on following the file. A collection deleted
    /// since is left out of the comparison, because no PDF can be in it.
    @discardableResult
    func update(_ document: PDFRecord, baseline: MetadataEdit, edited: MetadataEdit) -> Set<MetadataEdit.Field>? {
        guard canChange(document) else { return nil }
        let ids = editorMemberships(baseline: baseline.collectionIDs, edited: edited.collectionIDs,
                                    current: Set(document.collectionIDs))
        var baseline = baseline, edited = edited
        baseline.collectionIDs = ids.baseline
        edited.collectionIDs = ids.edited
        let titleWasEdited = edited.title != baseline.title
        let current = MetadataEdit(title: !document.titleIsCustom && titleWasEdited ? baseline.title : document.title,
                                   context: document.context, tags: document.tags,
                                   collectionIDs: ids.current)
        let result = MetadataEdit.reconcile(baseline: baseline, edited: edited, current: current)
        guard result.conflicts.isEmpty else { return result.conflicts }
        let value = result.value
        return update(document, title: value.title, context: value.context, tags: value.tags,
                      collectionIDs: value.collectionIDs) ? [] : nil
    }

    nonisolated static func hideTitle(count: Int = 1, includesMissing: Bool) -> String {
        let action = count > 1 ? "Hide \(count.formatted()) PDFs in Sheaf" : "Hide in Sheaf"
        if includesMissing { return action + " (files in your folder stay there)" }
        return action + (count > 1 ? " (files stay in your folder)" : " (file stays in your folder)")
    }

    /// Hides a PDF in the library. The file stays in the user's folder. `undoManager` is the
    /// undo manager of the window where the user hid it, which offers the Undo.
    @discardableResult
    func hide(_ document: PDFRecord, at date: Date = .now, undoManager manager: UndoManager? = nil) -> Bool {
        guard canChange(document) else { return false }
        guard !document.isHidden else { return true }
        guard commit([document], reloads: false, { document.hiddenAt = date }) else { return false }
        let id = document.id, manager = manager ?? undoManager
        registerUndo(Self.hideTitle(includesMissing: document.isMissing), in: manager) { [weak manager] store in
            if let record = store.document(id) { store.unhide(record, undoManager: manager) }
        }
        return true
    }

    @discardableResult
    func unhide(_ document: PDFRecord, undoManager manager: UndoManager? = nil) -> Bool {
        guard canChange(document) else { return false }
        guard document.isHidden else { return true }
        guard commit([document], reloads: false, { document.hiddenAt = nil }) else { return false }
        let id = document.id, manager = manager ?? undoManager
        registerUndo("Show in Sheaf", in: manager) { [weak manager] store in
            if let record = store.document(id) { store.hide(record, undoManager: manager) }
        }
        return true
    }

    // MARK: Undo

    /// Hide, Rename File, and Move to Trash can each be undone; nothing else registers here.
    /// Each window passes its own undo manager, so an action is undone in the window where it
    /// happened and in no other. This one is for a caller that passes none; no window sets it.
    @ObservationIgnored weak var undoManager: UndoManager?

    // Hide and Show belong to the window where they happened, and outlast a change of folder.
    // Start Over and Remove PDFs… end them in every window.
    private let hideUndoManagers = NSHashTable<UndoManager>.weakObjects()

    private func expireHideUndo() {
        for manager in hideUndoManagers.allObjects { manager.removeAllActions(withTarget: self) }
        hideUndoManagers.removeAllObjects()
    }

    private func registerUndo(_ name: String, in manager: UndoManager?,
                              _ undo: @escaping @MainActor (PDFLibraryStore) -> Void) {
        guard let manager else { return }
        hideUndoManagers.add(manager)
        manager.registerUndo(withTarget: self) { store in MainActor.assumeIsolated { undo(store) } }
        // Undo and Redo keep the name of the action they reverse.
        if !manager.isUndoing && !manager.isRedoing { manager.setActionName(name) }
    }

    // File actions belong to a selection, unlike Hide. Each window can retain its own history.
    private let fileUndoTarget = NSObject()
    private let fileUndoManagers = NSHashTable<UndoManager>.weakObjects()

    private func expireFileUndo() {
        for manager in fileUndoManagers.allObjects { manager.removeAllActions(withTarget: fileUndoTarget) }
        fileUndoManagers.removeAllObjects()
    }

    private func registerFileUndo(_ name: String, in manager: UndoManager?,
                                  _ action: @escaping @MainActor (PDFLibraryStore) async -> Void) {
        guard let manager else { return }
        let revision = folderRevision
        fileUndoManagers.add(manager)
        manager.registerUndo(withTarget: fileUndoTarget) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.folderRevision == revision else { return }
                await action(self)
            }
        }
        manager.setActionName(name)
    }

    // MARK: Files the user renames or moves to the Trash

    /// A question can stay open while another window renames a PDF or
    /// chooses a folder with a different file at exactly the same path.
    /// Keep what was shown, without retaining a live SwiftData object.
    struct FileActionTarget: Sendable, Equatable {
        let id: UUID
        let relativePath: String
        fileprivate let folderID: UUID
        fileprivate let digest: String
        fileprivate let modifiedAt: Date?
        var filename: String { PDFLibraryPath.filename(of: relativePath) }
    }

    func fileActionTargets(for records: [PDFRecord]) -> [FileActionTarget] {
        guard let folderID = scannedFolderID, records.allSatisfy({ isInLibrary($0) && !$0.isMissing }) else {
            errorMessage = PDFFolder.FolderError.staleFileAction.localizedDescription
            return []
        }
        return records.map {
            FileActionTarget(id: $0.id, relativePath: $0.relativePath, folderID: folderID,
                             digest: $0.sha256, modifiedAt: $0.fileModifiedAt)
        }
    }

    #if os(macOS)
    private actor DragCopies {
        var files: [PDFFolder.DragCopy] = []
        func keep(_ copy: PDFFolder.DragCopy) { files.append(copy) }
    }

    /// The provider can be loaded long after the drag began, even after a folder switch.
    func dragProvider(for document: PDFRecord) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = document.filename
        guard !document.isMissing, let target = fileActionTargets(for: [document]).first else { return provider }
        let folder = folder, copies = DragCopies()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [],
                                            visibility: .all) { completion in
            Task {
                do {
                    let copy = try await folder.dragCopy(path: target.relativePath, folderID: target.folderID,
                                                         digest: target.digest, modifiedAt: target.modifiedAt)
                    // Keep each request alive until the system releases the provider.
                    await copies.keep(copy)
                    completion(copy.url, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }
    #endif

    func isCurrent(_ target: FileActionTarget) -> Bool {
        guard target.folderID == scannedFolderID, let record = document(target.id), isInLibrary(record) else { return false }
        return !record.isMissing && record.relativePath == target.relativePath &&
            record.sha256 == target.digest && record.fileModifiedAt == target.modifiedAt
    }

    @discardableResult
    func renameFile(_ target: FileActionTarget, to name: String, undoManager: UndoManager?) async -> Bool {
        guard isCurrent(target), let record = document(target.id) else {
            errorMessage = PDFFolder.FolderError.staleFileAction.localizedDescription
            return false
        }
        return await renameFile(of: record, to: name, undoManager: undoManager)
    }

    /// Check the whole confirmation before the first file, then check each
    /// remaining file after the preceding move gave another window a turn.
    func moveFilesToTrash(_ targets: [FileActionTarget], undoManager: UndoManager?) async -> Set<UUID> {
        guard targets.allSatisfy({ isCurrent($0) }) else {
            errorMessage = PDFFolder.FolderError.staleFileAction.localizedDescription
            return []
        }
        var moved = Set<UUID>()
        for target in targets {
            guard isCurrent(target), let record = document(target.id) else {
                errorMessage = PDFFolder.FolderError.staleFileAction.localizedDescription
                break
            }
            guard await moveFileToTrash(record, undoManager: undoManager) else { break }
            moved.insert(target.id)
        }
        return moved
    }

    /// Renames a PDF's file in the user's folder, because the user asked for that name.
    /// Everything the user wrote stays with the PDF. Its title follows the new name unless
    /// the user wrote a title of their own. Returns false with `errorMessage` set when the
    /// file was not renamed; nothing in the folder was changed then. `undoManager` is the
    /// undo manager of the window where the user asked, which offers the Undo.
    @discardableResult
    func renameFile(of document: PDFRecord, to name: String, undoManager manager: UndoManager? = nil) async -> Bool {
        guard canChange(document) else { return false }
        return await renameFile(of: document, to: name, undo: nil, manager: manager ?? undoManager)
    }

    private func renameFile(of document: PDFRecord, to name: String, undo: PDFFolder.FileUndo?,
                            manager: UndoManager?) async -> Bool {
        do {
            let revision = folderRevision
            let original = document.relativePath
            if let undo, undo.relativePath != original { throw PDFFolder.FolderError.staleUndo }
            let path = try PDFFolder.renamedPath(of: document.relativePath, to: name)
            guard path != document.relativePath else { return true }
            guard !document.isMissing else { throw PDFFolder.FolderError.notAPDF }
            // A PDF that is gone from the folder still has its entry, and its path with it.
            // Capitals do not count, as on most volumes, where "Q3.PDF" and "Q3.pdf" are one file.
            let folded = PDFFolder.caseFolded(path)
            guard !documents.contains(where: { $0.id != document.id && PDFFolder.caseFolded($0.relativePath) == folded }) else {
                throw PDFFolder.FolderError.nameTaken
            }
            guard let folderID = scannedFolderID else { throw PDFFolder.FolderError.staleFileAction }
            let expected = PDFFolder.Fingerprint(relativePath: original, sha256: document.sha256,
                                                 byteCount: document.byteCount, modifiedAt: document.fileModifiedAt)
            let inverse = try await folder.rename(expected, to: name, folderID: folderID, undo: undo)
            folderWrites += 1
            guard revision == folderRevision, isInLibrary(document), document.relativePath == original else { return false }
            // If this save fails, the next scan finds the same contents under the new name
            // and gives them to this entry, as it does for a rename in Finder.
            let old = PDFLibraryPath.filename(of: document.relativePath), id = document.id
            guard commit([document], {
                document.relativePath = path
                if !document.titleIsCustom { document.title = PDFLibraryPath.defaultTitle(for: path) }
            }) else { return false }
            if let inverse {
                registerFileUndo("Rename File", in: manager) { [weak manager] store in
                    guard let record = store.document(id) else { return }
                    _ = await store.renameFile(of: record, to: old, undo: inverse, manager: manager)
                }
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Moves a PDF's file from the user's folder to the Trash, because the user asked for
    /// that. The entry is kept, hidden and marked as no longer in the folder, so the title,
    /// notes, tags, and collections return if the file is put back. Returns false with
    /// `errorMessage` set when the file was not moved. `undoManager` is the undo manager of
    /// the window where the user asked, which offers the Undo.
    @discardableResult
    func moveFileToTrash(_ document: PDFRecord, at date: Date = .now, undoManager manager: UndoManager? = nil) async -> Bool {
        guard canChange(document) else { return false }
        do {
            guard !document.isMissing else { throw PDFFolder.FolderError.notAPDF }
            let path = document.relativePath, id = document.id, wasHidden = document.isHidden
            let revision = folderRevision, manager = manager ?? undoManager
            guard let folderID = scannedFolderID else { throw PDFFolder.FolderError.staleFileAction }
            let expected = PDFFolder.Fingerprint(relativePath: path, sha256: document.sha256,
                                                 byteCount: document.byteCount, modifiedAt: document.fileModifiedAt)
            let trashed = try await folder.trash(expected, folderID: folderID)
            folderWrites += 1
            guard revision == folderRevision, isInLibrary(document), document.relativePath == path else { return false }
            guard commit([document], reloads: false, {
                document.missingSince = date
                document.hiddenAt = document.hiddenAt ?? date
            }) else { return false }
            if let trashed {
                registerFileUndo("Move to Trash", in: manager) { store in
                    await store.putBack(id, using: trashed, unhiding: !wasHidden)
                }
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Undo of Move to Trash: the file returns to where it was, and its entry with it.
    /// Fails with `errorMessage` set when the Trash no longer has it or its place is taken.
    private func putBack(_ id: UUID, using undo: PDFFolder.FileUndo, unhiding: Bool) async {
        guard let document = document(id), document.isMissing, document.relativePath == undo.relativePath else { return }
        let revision = folderRevision
        do {
            try await folder.putBack(undo)
            folderWrites += 1
            guard revision == folderRevision, isInLibrary(document), document.relativePath == undo.relativePath else { return }
            // Another move to Trash must start at the confirmation dialog.
            _ = commit([document], reloads: false) {
                document.missingSince = nil
                if unhiding { document.hiddenAt = nil }
            }
        } catch {
            errorMessage = "The PDF could not be put back. Look for it in the Trash. " + error.localizedDescription
        }
    }

    // MARK: Starting over

    /// Forgets every PDF and every collection, because the user asked to start over, then
    /// reads the chosen folder as if for the first time: each PDF in it is listed again
    /// under its present name, and one that is gone is not listed at all. No file is
    /// touched. This is the only place a record is removed, and never because of a scan.
    /// Stop the indexer first, so nothing is reading a record that is about to go.
    /// Returns false with `errorMessage` set when nothing was removed.
    @discardableResult
    func startOver() async -> Bool {
        let records = documents, groups = collections
        guard commit([], {
            for record in records { container.mainContext.delete(record) }
            for group in groups { container.mainContext.delete(group) }
        }) else { return false }
        expireHideUndo()
        expireFileUndo()
        // A scan that began before this would be matched against nothing anyway, but
        // counting it out makes the scan that follows the one this call waits for.
        folderWrites += 1
        clearDownloads()
        waitingPaths = []; folderIssues = []
        await discardDrafts(for: nil)
        await scanFolder()
        await scanTask?.value
        return true
    }

    /// PDFs a complete scan did not find, or that the user moved to the Trash.
    var missingDocuments: [PDFRecord] { documents.filter(\.isMissing) }

    /// What Settings asks before `removeMissing(only:)`, naming how many PDFs it counted.
    nonisolated static func removeMissingTitle(count: Int) -> String {
        count == 1 ? "Remove 1 PDF that is no longer in the folder?"
            : "Remove \(count.formatted()) PDFs that are no longer in the folder?"
    }

    /// Forgets every PDF that is missing when this is called, as `removeMissing(only:)` forgets
    /// the PDFs it is given. Never called because of a scan. Stop the indexer first. Settings
    /// does not use this: it counts the missing PDFs when the user asks, and passes only those.
    /// Returns how many were forgotten, or nil when the save failed.
    @discardableResult
    func removeMissing() async -> Int? {
        await removeMissing(only: Set(missingDocuments.map(\.id)))?.count
    }

    /// Forgets the PDFs in `ids` whose files are still not in the folder, because the user
    /// confirmed removing them. Settings counts them when Remove… is tapped, so a PDF that
    /// leaves the folder while it asks, such as one moved to the Trash meanwhile, is kept,
    /// and so is a counted one whose file has come back. Everything written about the PDFs
    /// forgotten goes with them; every other PDF and every collection is untouched, and so
    /// is the folder. Never called because of a scan. Stop the indexer first. Returns the
    /// IDs of the PDFs forgotten, or nil when the save failed.
    @discardableResult
    func removeMissing(only ids: Set<UUID>) async -> Set<UUID>? {
        let gone = documents.filter { ids.contains($0.id) && $0.isMissing }
        guard !gone.isEmpty else { return [] }
        // Read while the records exist.
        let forgotten = Set(gone.map(\.id))
        guard commit([], { for record in gone { container.mainContext.delete(record) } }) else { return nil }
        expireHideUndo()
        expireFileUndo()
        await discardDrafts(for: forgotten)
        return forgotten
    }

    /// The records have already been forgotten. A separate cleanup failure
    /// must not prevent the caller from clearing their reading positions.
    private func discardDrafts(for ids: Set<UUID>?) async {
        if !(await EditorDraftStore.shared.discardPDFDrafts(in: draftsDirectory, for: ids)) {
            errorMessage = "Sheaf forgot the records, but couldn’t clear all of their unsaved drafts on this device."
        }
    }

    // MARK: Saved passages

    /// Find supplies the digest it read. A scan may have replaced the file
    /// between showing that page and the user choosing to save a passage.
    @discardableResult
    func savePassage(in document: PDFRecord, digest: String, page: Int, quote: String, note: String) -> Bool {
        changePassages(in: document) { passages in
            guard !document.isHidden, !document.isMissing, document.sha256 == digest else {
                errorMessage = "This PDF has changed or is unavailable. Reopen it and find the passage again."
                return false
            }
            guard page > 0, !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                errorMessage = "Choose text on a page before saving a passage."
                return false
            }
            if let saved = passages.first(where: { $0.digest == digest && $0.page == page && $0.quote == quote }) {
                guard note.isEmpty || note == saved.note else {
                    errorMessage = "This passage is already saved. Edit its saved note to change it."
                    return false
                }
                return true
            }
            passages.insert(SavedPassage(id: UUID(), quote: quote, digest: digest, page: page, note: note,
                                         savedAt: .now, title: document.title), at: 0)
            return true
        }
    }

    @discardableResult
    func updatePassageNote(in document: PDFRecord, id: UUID, note: String) -> Bool {
        changePassages(in: document) { passages in
            guard let index = passages.firstIndex(where: { $0.id == id }) else {
                errorMessage = "This passage is no longer saved."
                return false
            }
            passages[index].note = note
            return true
        }
    }

    @discardableResult
    func removePassage(in document: PDFRecord, id: UUID) -> Bool {
        changePassages(in: document) { passages in
            guard let index = passages.firstIndex(where: { $0.id == id }) else {
                errorMessage = "This passage is no longer saved."
                return false
            }
            passages.remove(at: index)
            return true
        }
    }

    private func changePassages(in document: PDFRecord, _ edit: (inout [SavedPassage]) -> Bool) -> Bool {
        guard canChange(document) else { return false }
        guard let saved = document.decodedPassages else {
            errorMessage = "Sheaf couldn’t read this PDF’s saved passages. Nothing was changed."
            return false
        }
        var passages = saved
        guard edit(&passages) else { return false }
        guard passages != saved else { return true }
        do {
            let data = passages.isEmpty ? nil : try JSONEncoder().encode(passages)
            return commit([document], reloads: false) { document.savedPassagesData = data }
        } catch {
            errorMessage = "Sheaf couldn’t save your changes to this passage."
            return false
        }
    }

    // MARK: Suggested keywords

    /// Copies a suggested keyword into the user's own tags.
    @discardableResult
    func acceptKeyword(_ keyword: KeywordEvidence, for document: PDFRecord) -> Bool {
        guard canChange(document) else { return false }
        return commit([document], reloads: false) { document.tags = TagNormalizer.normalize(document.tags + [keyword.label]) }
    }

    /// Stops suggesting a keyword for this PDF. It no longer groups the PDF either.
    @discardableResult
    func dismissKeyword(_ keyword: KeywordEvidence, for document: PDFRecord) -> Bool {
        guard canChange(document) else { return false }
        let term = AutomaticTags.normalize(keyword.term)
        guard !document.dismissedAutomaticTerms.contains(term) else { return true }
        return commit([document], reloads: false) { document.dismissedAutomaticTerms.append(term) }
    }

    @discardableResult
    func restoreDismissedKeywords(for document: PDFRecord) -> Bool {
        guard canChange(document) else { return false }
        guard !document.dismissedAutomaticTerms.isEmpty else { return true }
        return commit([document], reloads: false) { document.dismissedAutomaticTerms = [] }
    }

    // MARK: Processing results

    /// Saves extraction and analysis progress. These are not personal fields, so
    /// the library list is not reloaded; `processingRevision` and
    /// `processingStatusRevision` advance instead.
    @discardableResult
    func saveProcessing(_ change: () -> Void) -> Bool {
        saveProcessing(change, changesStatus: true)
    }

    /// A processing save does not restart the indexer or rebuild the list.
    /// Notify Spotlight separately, and only once the new writing is durable.
    @discardableResult
    func saveProcessing(changingKeywordsOf document: PDFRecord, _ change: () -> Void) -> Bool {
        guard isInLibrary(document) else { return false }
        let previous = document.insightsData, version = document.insightsVersion
        guard saveProcessing(change) else { return false }
        if previous != document.insightsData || version != document.insightsVersion {
            if !document.isHidden { keywordRevision += 1 }
            onSuggestedKeywordsChange?(document.id)
        }
        return true
    }

    /// Saves how far a PDF has been read while it is still being read: the revision of the
    /// text saved so far, and the progress message. Only `processingRevision` advances: the
    /// library shows neither for a PDF being read. If the PDF is not being read, the reading
    /// counts can depend on its saved text, so `processingStatusRevision` advances too.
    @discardableResult
    func saveProcessing(progressOf document: PDFRecord, textRevision: String, message: String) -> Bool {
        let changesStatus = document.processingState != .indexing
        return saveProcessing({
            document.textRevision = textRevision
            document.processingMessage = message
        }, changesStatus: changesStatus)
    }

    private func saveProcessing(_ change: () -> Void, changesStatus: Bool) -> Bool {
        change()
        do {
            try container.mainContext.save()
            processingRevision += 1
            if changesStatus { processingStatusRevision += 1 }
            return true
        } catch {
            container.mainContext.rollback()
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Every text revision a record still names, read from what is saved on disk.
    func savedTextRevisions() throws -> Set<String> {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var fetch = FetchDescriptor<PDFRecord>()
        fetch.includePendingChanges = false
        return Set(try context.fetch(fetch).compactMap(\.textRevision))
    }

    // MARK: Collections

    /// Prompts can outlive a rename, archiving, or deletion in another window.
    /// Hold only what the user saw and resolve the record again when acting.
    struct CollectionTarget: Sendable, Identifiable {
        let id: UUID
        let name: String
    }

    func collectionTarget(for collection: PDFCollectionRecord) -> CollectionTarget? {
        guard isInLibrary(collection), !collection.isArchived else { return nil }
        return CollectionTarget(id: collection.id, name: collection.name)
    }

    func activeCollection(matching target: CollectionTarget) -> PDFCollectionRecord? {
        collections.first {
            $0.modelContext === container.mainContext && !$0.isDeleted && $0.id == target.id &&
                !$0.isArchived && $0.name == target.name
        }
    }

    @discardableResult
    func addCollection(_ name: String) -> PDFCollectionRecord? {
        guard let name = availableCollectionName(name, excluding: nil) else { return nil }
        let collection = PDFCollectionRecord(name: name)
        return commit([]) { container.mainContext.insert(collection) } ? collection : nil
    }

    @discardableResult
    func renameCollection(_ collection: PDFCollectionRecord, to name: String) -> Bool {
        guard canChange(collection) else { return false }
        guard let name = availableCollectionName(name, excluding: collection.id) else { return false }
        let previous = collection.name
        return commit([], { collection.name = name }, undo: { collection.name = previous })
    }

    /// Archiving hides a collection without changing which PDFs belong to it.
    @discardableResult
    func setArchived(_ archived: Bool, for collection: PDFCollectionRecord, at date: Date = .now) -> Bool {
        guard canChange(collection) else { return false }
        guard collection.isArchived != archived else { return true }
        let previous = collection.archivedAt
        return commit([], { collection.archivedAt = archived ? date : nil },
                      undo: { collection.archivedAt = previous })
    }

    /// Removes the collection and its membership. The PDFs themselves are untouched.
    @discardableResult
    func deleteCollection(_ collection: PDFCollectionRecord) -> Bool {
        guard canChange(collection) else { return false }
        let id = collection.id
        let members = documents.filter { $0.collectionIDs.contains(id) }
        return commit(members) {
            for document in members { document.collectionIDs.removeAll { $0 == id } }
            container.mainContext.delete(collection)
        }
    }

    /// Why `name` cannot name a collection, or nil when it can. `excluding` is the
    /// collection being renamed, so its own name is not a clash. Changes nothing,
    /// so a view can ask before creating or renaming and keep what was typed.
    func collectionNameProblem(_ name: String, excluding id: UUID? = nil) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Give the collection a name." }
        guard let clash = collections.first(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            return nil
        }
        if clash.isArchived {
            return "An archived collection is already named \u{201C}\(clash.name)\u{201D}. Restore it in Settings, under Collections, or choose another name."
        }
        return "A collection named \u{201C}\(clash.name)\u{201D} already exists. Choose another name."
    }

    private func availableCollectionName(_ name: String, excluding id: UUID?) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { errorMessage = "Give the collection a name."; return nil }
        guard !collections.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            errorMessage = "A collection with that name already exists."
            return nil
        }
        return name
    }

    // MARK: Saving

    /// Every field of a record that this store changes.
    private struct Preimage {
        let relativePath: String, sha256: String, byteCount: Int64, fileModifiedAt: Date?
        let title: String, titleIsCustom: Bool, context: String, tags: [String], collectionIDs: [UUID]
        let savedPassagesData: Data?
        let hiddenAt: Date?, missingSince: Date?, processingStateRawValue: String, processingMessage: String?
        let textRevision: String?, insightsData: Data?, insightsVersion: Int?, analysisFailedRevision: String?
        let dismissedAutomaticTerms: [String]

        init(_ record: PDFRecord) {
            relativePath = record.relativePath; sha256 = record.sha256; byteCount = record.byteCount
            fileModifiedAt = record.fileModifiedAt; title = record.title; titleIsCustom = record.titleIsCustom
            context = record.context; tags = record.tags; collectionIDs = record.collectionIDs
            savedPassagesData = record.savedPassagesData
            hiddenAt = record.hiddenAt; missingSince = record.missingSince
            processingStateRawValue = record.processingStateRawValue; processingMessage = record.processingMessage
            textRevision = record.textRevision; insightsData = record.insightsData
            insightsVersion = record.insightsVersion; analysisFailedRevision = record.analysisFailedRevision
            dismissedAutomaticTerms = record.dismissedAutomaticTerms
        }

        func restore(_ record: PDFRecord) {
            record.relativePath = relativePath; record.sha256 = sha256; record.byteCount = byteCount
            record.fileModifiedAt = fileModifiedAt; record.title = title; record.titleIsCustom = titleIsCustom
            record.context = context; record.tags = tags; record.collectionIDs = collectionIDs
            record.savedPassagesData = savedPassagesData
            record.hiddenAt = hiddenAt; record.missingSince = missingSince
            record.processingStateRawValue = processingStateRawValue; record.processingMessage = processingMessage
            record.textRevision = textRevision; record.insightsData = insightsData
            record.insightsVersion = insightsVersion; record.analysisFailedRevision = analysisFailedRevision
            record.dismissedAutomaticTerms = dismissedAutomaticTerms
        }
    }

    /// Every change to a PDF asks this first, before reading anything else from it. A PDF that
    /// is no longer in the library is not changed, and `errorMessage` says why.
    private func canChange(_ document: PDFRecord) -> Bool {
        guard isInLibrary(document) else {
            errorMessage = "This PDF is no longer in your library."
            return false
        }
        return true
    }

    private func canChange(_ collection: PDFCollectionRecord) -> Bool {
        guard isInLibrary(collection) else {
            errorMessage = "This collection is no longer in your library."
            return false
        }
        return true
    }

    /// Applies one change and saves it. If the save fails, nothing is kept: the
    /// records named here return to their earlier values, because a rolled-back
    /// context can still show the values an observer already read. If one of them
    /// is no longer in the library, such as a PDF forgotten while a file was being
    /// renamed, nothing is changed or saved.
    ///
    /// `reloads` is false only for a change to the own fields of PDFs already
    /// listed: one that adds or removes no record and no collection, and changes
    /// neither `addedAt` nor `relativePath`, the two fields `documents` is ordered
    /// by. Both lists are then already current and in order, so the saved change
    /// only advances `revision`. Fetching and sorting every PDF again would change
    /// nothing and takes longer the more PDFs there are.
    private func commit(_ records: [PDFRecord], reloads: Bool = true, _ change: () -> Void,
                        undo: (() -> Void)? = nil) -> Bool {
        guard records.allSatisfy({ canChange($0) }) else { return false }
        let before = records.map { ($0, Preimage($0)) }
        change()
        do {
            try container.mainContext.save()
        } catch {
            container.mainContext.rollback()
            for (record, preimage) in before { preimage.restore(record) }
            undo?()
            errorMessage = error.localizedDescription
            return false
        }
        if reloads || reloadIsOwed {
            do {
                try refresh()
            } catch {
                // The save succeeded; a failed reload must not report it as lost.
                reloadIsOwed = true
                revision += 1
                errorMessage = "Your changes were saved, but the list could not refresh: " + error.localizedDescription
            }
        } else {
            revision += 1
        }
        onChange?()
        return true
    }
}
