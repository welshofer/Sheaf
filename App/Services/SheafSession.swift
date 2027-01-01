import Foundation
import Observation
import PDFKit
import UniformTypeIdentifiers
import SheafCore
#if os(iOS)
import UIKit
#endif

extension Notification.Name {
    /// Posted when the system is short of memory, so an open reader lets go of what it can redraw.
    static let gatherMemoryPressure = Notification.Name("GatherMemoryPressure")
}

/// Everything one running copy of Sheaf owns: the library, its folder, and the
/// background work that makes PDFs searchable. One session per launch, on this device only.
@MainActor @Observable
final class SheafSession {
    let store: PDFLibraryStore
    let indexer: PDFLibraryIndexer
    let workBudget: BackgroundWorkBudget
    let preferences: UserDefaults
    let reading: SheafReadingList
    /// True once the saved library and folder choice are loaded at the first
    /// activation. The first folder scan may still be running then; the store's
    /// `isScanningFolder` says so.
    private(set) var isReady = false
    @ObservationIgnored private var hasBecomeActive = false
    /// Something the user should know about items shared into Sheaf.
    var sharedItemsMessage: String?
    private(set) var shareReviewRevision = 0

    func heldShares() async throws -> [IntakeQueue.HeldShare] {
        guard let intakeDirectory else { return [] }
        return try await IntakeQueue(root: intakeDirectory).heldShares()
    }
    /// True when the last drain to finish, or the last count made with no folder
    /// chosen, left a line saying shared items are still waiting, so a drain
    /// that finds nothing waiting takes the line down.
    @ObservationIgnored private var saidSharedItemsWait = false
    @ObservationIgnored private var addingShared = false
    @ObservationIgnored private var downloadWatch: Task<Void, Never>?
    /// Watches the chosen folder while the app is in front.
    @ObservationIgnored private var folderWatcher: FolderWatcher?
    @ObservationIgnored private var folderWatchStart: Task<Void, Never>?
    @ObservationIgnored private var folderChangeScan: Task<Void, Never>?
    @ObservationIgnored private var isInFront = false
    @ObservationIgnored private var memoryPressure: (any DispatchSourceMemoryPressure)?
    private let intakeDirectory: URL?
    /// The session the app is showing, for Shortcuts, which run outside any view.
    static weak var current: SheafSession?
    /// A PDF or search another part of the system asked for. The library view shows it and clears this.
    var openRequest: SheafOpenRequest?
    /// A request made while no session was current, as when a shortcut starts Sheaf: it
    /// can run before the first window has made the session. The next session takes it.
    static var waitingRequest: SheafOpenRequest?

    /// Gives a request to the session the app is showing, or keeps it for the next one.
    static func deliver(_ request: SheafOpenRequest) {
        if let current { current.openRequest = request } else { waitingRequest = request }
    }

    /// Takes the request that was made before this session existed, if there is one.
    func takeWaitingRequest() {
        guard let request = Self.waitingRequest else { return }
        Self.waitingRequest = nil
        openRequest = request
    }
    @ObservationIgnored private var spotlight: SheafSpotlight?
    @ObservationIgnored private var coverPreparation: Task<Void, Never>?
    @ObservationIgnored private var coversPending = false

    /// Draws the covers that are not saved yet, a little after the library last changed.
    private func prepareCovers() {
        coversPending = true
        coverPreparation?.cancel()
        guard workBudget.allowsHeavyWork else { return }
        coverPreparation = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self else { return }
            let wanted = store.documents.compactMap { document in
                document.isHidden || document.isMissing ? nil : (sha256: document.sha256, relativePath: document.relativePath)
            }
            await SheafCoverStore.shared.prepare(wanted, in: store.folder)
            guard !Task.isCancelled else { return }
            // Every record keeps its cover, hidden and missing ones too. What is left over
            // belonged to a file that has changed or a PDF that was forgotten.
            await SheafCoverStore.shared.removeOrphans(keeping: Set(store.documents.map(\.sha256)))
            guard !Task.isCancelled else { return }
            coversPending = false
            coverPreparation = nil
        }
    }

    convenience init(preferences: UserDefaults = .standard) throws {
        try self.init(storageDirectory: PDFLibraryStore.defaultDirectory(), preferences: preferences,
                      intakeDirectory: AppGroup.inboxURL)
        // Only the real library is listed in the system's search and offered to Shortcuts.
        Self.current = self
        takeWaitingRequest()
        let spotlight = SheafSpotlight(store: store)
        self.spotlight = spotlight
        let indexerChange = store.onChange
        store.onChange = { [weak self] in indexerChange?(); self?.spotlight?.libraryChanged(); self?.prepareCovers() }
        // Suspend background drawing alongside extraction. Visible covers
        // still load on demand, and a completed pass stays complete.
        let budgetChange = workBudget.onChange
        workBudget.onChange = { [weak self] in
            budgetChange?()
            if let self, coversPending { prepareCovers() }
        }
        spotlight.libraryChanged()
        prepareCovers()
    }

    #if DEBUG && (os(macOS) || targetEnvironment(simulator))
    /// The actual Sheaf app can exercise its UI against synthetic, isolated data.
    /// This initializer opens only the fixture and has no shared inbox.
    convenience init(smokeStorageDirectory: URL, smokePreferences: UserDefaults) throws {
        try self.init(storageDirectory: smokeStorageDirectory, preferences: smokePreferences, intakeDirectory: nil)
    }
    #endif

    init(storageDirectory directory: URL, preferences: UserDefaults, intakeDirectory: URL?,
         fileServices: PDFFolderFileServices = .system) throws {
        let workBudget = BackgroundWorkBudget()
        let store = try PDFLibraryStore(storageDirectory: directory, fileServices: fileServices)
        self.workBudget = workBudget
        self.store = store
        self.intakeDirectory = intakeDirectory
        self.preferences = preferences
        reading = SheafReadingList(preferences: preferences)
        indexer = PDFLibraryIndexer(store: store, storageDirectory: directory, workBudget: workBudget, preferences: preferences)

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        Self.installMemoryPressureHandler(on: source) { [weak self] in self?.releaseMemory() }
        memoryPressure = source
        source.resume()
        store.onFolderChoice = { [weak self] in self?.watchFolder() }
    }

    isolated deinit {
        memoryPressure?.cancel()
        coverPreparation?.cancel()
        downloadWatch?.cancel()
        folderWatchStart?.cancel()
        folderChangeScan?.cancel()
        folderWatcher?.stop()
    }

    // MARK: Watching the folder

    /// Starts watching whatever folder is chosen now, in place of any watched before.
    /// Does nothing while the app is out of sight: a scan waits for the next activation.
    private func watchFolder() {
        folderWatchStart?.cancel()
        folderWatcher?.stop()
        folderWatcher = nil
        guard isInFront else { return }
        folderWatchStart = Task { [weak self] in
            guard let self, let lease = try? await store.folder.folderLease(), !Task.isCancelled, isInFront else { return }
            folderWatcher = FolderWatcher(lease: lease) { [weak self] in
                Task { @MainActor in self?.folderChanged() }
            }
        }
    }

    private func stopWatchingFolder() {
        folderWatchStart?.cancel()
        folderChangeScan?.cancel()
        folderWatcher?.stop()
        folderWatcher = nil
    }

    /// One change in Finder arrives as several reports, and a copy as many. A scan
    /// starts once they have been quiet for a moment, and a later report during the
    /// scan asks the store for one more.
    private func folderChanged() {
        folderChangeScan?.cancel()
        folderChangeScan = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            await self?.store.scanFolder()
        }
    }

    /// Dispatch's handler type is not Sendable. Mark the block explicitly so
    /// registration on MainActor does not isolate the global-queue callback.
    static func installMemoryPressureHandler(
        on source: any DispatchSourceProtocol, receive: @escaping @MainActor @Sendable () -> Void
    ) {
        source.setEventHandler { @Sendable in Task { @MainActor in receive() } }
    }

    /// Call whenever the app comes to the front. iPhone and iPad cannot watch a
    /// folder in the background, so this is when new and changed PDFs are found.
    func becameActive() async {
        // A message about shared items describes the last share only, so it
        // does not outlive the activation that reported it.
        sharedItemsMessage = nil
        isInFront = true
        workBudget.setApplicationBackgrounded(false)
        if !hasBecomeActive {
            hasBecomeActive = true
            // The records are already loaded. Show them with the saved folder's
            // name while the folder is read again, instead of a placeholder.
            await store.loadFolderChoice()
            // No suspension between these two, so the library never looks empty
            // before its scan has begun.
            isReady = true
            // Grouping needs no folder: show the saved automatic collections now
            // instead of after the scan.
            indexer.showSavedCollections()
        }
        guard isInFront else { return }
        spotlight?.retryIfNeeded()
        await store.scanFolder()
        guard isInFront else { return }
        if folderWatcher == nil { watchFolder() }
        indexer.start()
        await addSharedItems()
        if isInFront, store.requestedDownloads { watchDownloads(request: false) }
    }

    func enteredBackground() {
        workBudget.setApplicationBackgrounded(true)
        // A batch may still be running. If the system ends the app while it is
        // out of sight, that is not the PDF's doing.
        indexer.forgetReadingMarker()
        downloadWatch?.cancel()
        #if os(iOS)
        // iPhone and iPad cannot watch a folder out of sight. The Mac goes on
        // watching: its windows may be visible while another app is in front.
        isInFront = false
        stopWatchingFolder()
        #endif
    }

    // MARK: Waiting for iCloud

    /// Asks iCloud for the PDFs that are not on this device and keeps looking
    /// for them while the app is in front. Each one joins the library as it arrives.
    func downloadWaitingPDFs() {
        watchDownloads(request: true)
    }

    private func watchDownloads(request: Bool) {
        let revision = store.folderRevision
        downloadWatch?.cancel()
        downloadWatch = Task { [weak self] in
            guard !Task.isCancelled, self?.store.folderRevision == revision else { return }
            if request { await self?.store.downloadWaitingPDFs() }
            while !Task.isCancelled, self?.store.requestedDownloads == true {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, store.folderRevision == revision, store.requestedDownloads else { return }
                await store.scanFolder()
            }
        }
    }

    /// Where a finished scan went.
    enum ScanOutcome {
        /// In the folder, with its record.
        case added(PDFRecord)
        /// In the folder, with its record still to come from a later scan.
        case inFolder
        /// Kept in Sheaf's share inbox, to be added to the folder when it is available.
        case kept
        /// Cancelled, or neither the folder nor the inbox could take it.
        case notKept

        /// True once the scan is in the folder or in the inbox, so the scanner
        /// may remove its own temporary copy.
        var isSafe: Bool {
            if case .notKept = self { return false }
            return true
        }
    }

    /// Adds a finished scan to the folder. When the folder cannot take it (no
    /// folder, permission lost, drive away), the scan is copied into the share
    /// inbox as a one-file batch instead, and `addSharedItems` adds it once the
    /// folder is usable again. A scan the user cancelled is not kept. If the
    /// inbox cannot be written either, the store's error is shown as before.
    func addScan(from file: URL, suggestedName: String) async -> ScanOutcome {
        let earlierError = store.errorMessage
        switch await store.addPDFReportingOutcome(from: file, suggestedName: suggestedName) {
        case .added(let record): return .added(record)
        case .copied: return .inFolder
        case .notCopied: break
        }
        // The folder's failure is held back while the inbox is tried, so no alert is
        // asked for under the scanner's cover. It is shown only if the scan is not kept.
        let failure = store.errorMessage
        store.errorMessage = earlierError
        // The store answers "not copied" for a cancelled save without saying so.
        guard !Task.isCancelled, let inbox = intakeDirectory else { store.errorMessage = failure; return .notKept }
        do {
            try await IntakeQueue(root: inbox).enqueue(file: file, name: suggestedName)
        } catch {
            store.errorMessage = failure
            return .notKept
        }
        sharedItemsMessage = "The scan is kept in Sheaf and will be added to your folder when it is available."
        return .kept
    }

    // MARK: Shared items

    /// Moves what the share extension saved into the chosen folder. PDFs are
    /// copied as they are and images become one-page PDFs. Sheaf keeps only PDFs,
    /// so anything else is left out and counted. Nothing is taken from the
    /// share inbox until a folder has been chosen: until then the files that
    /// wait there are only counted, and `sharedItemsMessage` says that choosing
    /// a folder adds them. A batch that cannot be finished stays in the inbox
    /// and is tried again on a later call; each of its files is still copied
    /// into the folder only once. The files still waiting are counted in
    /// `sharedItemsMessage`; a file that is left waiting never raises the
    /// store's alert.
    func addSharedItems() async {
        guard !addingShared, let inbox = intakeDirectory else { return }
        addingShared = true
        defer { addingShared = false; shareReviewRevision += 1 }
        let queue = IntakeQueue(root: inbox)
        if store.folderName == nil {
            // Nothing can be added yet. What waits is said, and stays where it is.
            let count = await Self.sharedItemsWaiting(in: queue)
            guard !Task.isCancelled else { return }
            // The call that follows a folder being chosen leaves at once if it
            // finds this one still counting. The shared items are then added below.
            if store.folderName == nil {
                if count > 0 {
                    sharedItemsMessage = count == 1 ? "1 shared item is waiting. Sheaf adds it to your folder once you choose one."
                        : "\(count) shared items are waiting. Sheaf adds them to your folder once you choose one."
                } else if saidSharedItemsWait {
                    // A line saying something is waiting is no longer true.
                    sharedItemsMessage = nil
                }
                saidSharedItemsWait = count > 0
                return
            }
        }
        // `waiting` counts files that are not in the folder yet. `inFolder` counts
        // files that are, with only their library entries still to come.
        var added = 0, skipped = 0, oversized = 0, waiting = 0, inFolder = 0
        var largeImages = 0, unreadableImages = 0
        var unverifiedProgress = false, notesInOtherFolder = false
        var batchFailure: String?
        // Why a file could not be copied, as the store put it. A drain runs at every
        // activation, so the store's failure is held back here instead of asking
        // for an alert each time; the waiting line below says it instead.
        var reason: String?
        // Called only for a file that is left waiting. A message that is there
        // after a file was added was set by something else, and is left alone.
        @discardableResult
        func holdBackAlert(since earlier: String?) -> String? {
            guard let failure = store.errorMessage, failure != earlier else { return nil }
            store.errorMessage = earlier
            return failure
        }
        do {
            for folder in try await queue.folders() {
                try Task.checkCancellation()
                let batch: IntakeValidation.Batch
                do {
                    guard let validated = try await queue.batchForImport(folder) else { continue }
                    batch = validated
                } catch let failure as IntakeQueue.BatchReadError {
                    try Task.checkCancellation()
                    // A temporarily locked batch stays intact while other shares finish.
                    if batchFailure == nil { batchFailure = failure.reason }
                    continue
                }
                let filenames = try batch.envelope.validatedFilenames()
                let earlier: [String: IntakeQueue.AddedFile]
                do {
                    let files = try await queue.addedFiles(for: folder, filenames: filenames)
                    earlier = Dictionary(uniqueKeysWithValues: files.map { ($0.name, $0) })
                } catch {
                    try Task.checkCancellation()
                    // Keep this batch and its progress intact. Other shares can still finish.
                    unverifiedProgress = true
                    continue
                }
                var complete = true
                skipped += min(max(batch.envelope.skippedAttachments ?? 0, 0), IntakeEnvelope.maximumAttachments)
                oversized += min(max(batch.envelope.oversizedAttachments ?? 0, 0), IntakeEnvelope.maximumAttachments)
                let revision = store.folderRevision
                let fresh = earlier.isEmpty && filenames.count > 1 && filenames.allSatisfy { $0.lowercased().hasSuffix(".pdf") }
                let published = fresh ? try await store.publishSharedPDFs(filenames, from: folder, queue: queue) : [:]
                for filename in filenames {
                    try Task.checkCancellation()
                    guard store.folderRevision == revision else { complete = false; unverifiedProgress = true; break }
                    if let copy = earlier[filename] ?? published[filename] {
                        // This file is not converted or copied again, whatever became of its copy.
                        if copy.noteSaved == true {
                            added += 1
                            continue
                        }
                        let earlierError = store.errorMessage
                        switch await store.earlierCopy(copy, context: batch.envelope.context,
                                                       justScanned: published[filename] != nil) {
                        case .added(let record):
                            try await queue.noteAdded(.init(name: filename, path: record.relativePath,
                                                           sha256: copy.sha256, noteSaved: true), for: folder)
                            added += 1
                        case .otherFolder:
                            complete = false; notesInOtherFolder = true
                        case .waiting:
                            complete = false; inFolder += 1
                            holdBackAlert(since: earlierError)
                        // The user removed the copy. Sheaf never puts a deleted file back.
                        case .gone: break
                        }
                        continue
                    }
                    let file = folder.appendingPathComponent(filename)
                    let kind = file.pathExtension.lowercased()
                    let source: URL
                    var converter: ScanPDFWriter?
                    if kind == "pdf" {
                        source = file
                    } else {
                        let writer = ScanPDFWriter()
                        do {
                            source = try await writer.preparePDF(fromSharedImage: file).url
                            converter = writer
                        } catch ScanPDFWriter.SharedImageError.tooLarge {
                            largeImages += 1
                            continue
                        } catch ScanPDFWriter.SharedImageError.unreadable {
                            // ImageIO still gets the first attempt regardless of the extension.
                            if UTType(filenameExtension: kind)?.conforms(to: .image) == true {
                                unreadableImages += 1
                            } else { skipped += 1 }
                            continue
                        }
                    }
                    // Releasing the writer removes its temporary PDF, so it lives until addPDF has returned.
                    defer { withExtendedLifetime(converter) {} }
                    // The share extension prefixes each file with its position in the batch, as in "0-Report.pdf".
                    let name = PDFLibraryStore.sharedStem(filename)
                    // A file that reached the folder is written down at once, so no later
                    // attempt at this batch copies it a second time.
                    let earlierError = store.errorMessage
                    var recordedCopy = false
                    switch await store.addPDFReportingOutcome(from: source, suggestedName: name, context: batch.envelope.context,
                                                              onCopied: { path, sha256, destination in
                        let identity = await store.sharedFileIdentity(at: path, in: destination)
                        try await queue.noteAdded(.init(name: filename, path: path, sha256: sha256,
                                                       originalFile: identity, destination: destination.directoryID), for: folder)
                        recordedCopy = true
                    }) {
                    case .added(let record):
                        added += 1
                        try await queue.noteAdded(.init(name: filename, path: record.relativePath,
                                                       sha256: record.sha256, noteSaved: true), for: folder)
                    case .copied(let path, let sha256, let destination):
                        complete = false; inFolder += 1
                        // What the store says of this copy is what the line below says of it.
                        holdBackAlert(since: earlierError)
                        if !recordedCopy {
                            let identity = await store.sharedFileIdentity(at: path, in: destination)
                            try await queue.noteAdded(.init(name: filename, path: path, sha256: sha256,
                                                           originalFile: identity, destination: destination.directoryID), for: folder)
                        }
                    case .notCopied:
                        complete = false; waiting += 1
                        if let failure = holdBackAlert(since: earlierError) { reason = failure }
                    }
                }
                // A batch leaves the inbox only when every PDF in it has reached the folder.
                if complete {
                    do {
                        try await queue.acknowledge(folder)
                    } catch let failure as IntakeQueue.BatchCleanupError {
                        try Task.checkCancellation()
                        // The copies and notes are committed. Other shares can still finish.
                        if batchFailure == nil { batchFailure = failure.reason }
                    }
                }
            }
        } catch is CancellationError {
            return
        } catch {
            saidSharedItemsWait = true
            sharedItemsMessage = "Shared items are still waiting: " + error.localizedDescription
            return
        }
        // These numbers describe the batches this drain handled. A retried batch
        // counts the files an earlier attempt added, so it reports the whole share.
        var notes: [String] = []
        if skipped > 0 {
            notes.append("\(skipped) shared \(skipped == 1 ? "item was" : "items were") not added: Sheaf keeps PDFs and images only.")
        }
        if largeImages > 0 {
            notes.append(largeImages == 1 ? "1 shared image was too large to turn into a PDF."
                         : "\(largeImages) shared images were too large to turn into PDFs.")
        }
        if unreadableImages > 0 {
            notes.append(unreadableImages == 1 ? "1 shared image could not be read."
                         : "\(unreadableImages) shared images could not be read.")
        }
        if oversized > 0 {
            // An image over its own limit is counted here too, so this names neither kind.
            notes.append("\(oversized) shared \(oversized == 1 ? "item was" : "items were") too large to add.")
        }
        if waiting > 0 {
            // These stay in the inbox and are tried again at the next activation.
            notes.append("\(waiting) shared \(waiting == 1 ? "item is" : "items are") waiting to be added to your folder.")
            // The sidebar already shows the folder's own trouble, so it is not said twice.
            if let reason, reason != store.folderError { notes.append(reason) }
        }
        if inFolder > 0 {
            // The user can see these PDFs in the folder, so they are never said to be waiting for it.
            notes.append(inFolder == 1 ? "1 shared PDF is in your folder, but its library entry is still waiting."
                         : "\(inFolder) shared PDFs are in your folder, but their library entries are still waiting.")
        }
        if notesInOtherFolder {
            notes.append("Shared notes are waiting. Choose the folder where you first added those PDFs to finish saving the notes.")
        }
        if unverifiedProgress {
            notes.append("Sheaf kept shared items for retry because it couldn’t verify which files were already added.")
        }
        if let batchFailure {
            notes.append("Shared items are still waiting: " + batchFailure)
        }
        if !notes.isEmpty {
            let sentences = notes.joined(separator: " ")
            sharedItemsMessage = added > 0 ? "Added \(added) \(added == 1 ? "PDF" : "PDFs"). " + sentences : sentences
        } else if added > 0 || saidSharedItemsWait {
            // A line about what an earlier share left out stays until the next
            // activation. A line saying something is waiting is no longer true.
            sharedItemsMessage = nil
        }
        saidSharedItemsWait = waiting > 0 || inFolder > 0 || unverifiedProgress || notesInOtherFolder
            || batchFailure != nil
        if added > 0 { indexer.start() }
    }

    /// How many shared files wait in the inbox for a folder: the files of its
    /// published batches, less any that a folder already took, which are never
    /// added a second time. This only reads. Nothing is acknowledged or set
    /// aside, and a batch that cannot be read or does not match its manifest
    /// is not counted.
    private static func sharedItemsWaiting(in queue: IntakeQueue) async -> Int {
        guard let folders = try? await queue.folders() else { return 0 }
        var count = 0
        for folder in folders {
            guard let batch = try? await queue.validate(folder),
                  let names = try? batch.envelope.validatedFilenames(),
                  let taken = try? await queue.addedFiles(for: folder, filenames: names) else { continue }
            let inAFolder = Set(taken.map(\.name))
            count += names.filter { !inAFolder.contains($0) }.count
        }
        return count
    }

    private func releaseMemory() {
        workBudget.noteMemoryPressure()
        indexer.releaseMemory()
        NotificationCenter.default.post(name: .gatherMemoryPressure, object: nil)
        Task { await SheafCoverStore.shared.releaseMemory() }
    }
}
