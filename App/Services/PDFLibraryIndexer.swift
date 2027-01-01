import Foundation
import Observation
import SwiftData
import SheafCore
#if os(macOS)
import AppKit
#endif

/// Turns the PDFs in the library into searchable text and automatic collections.
/// It reads each PDF in place, saves page text as it goes so a long document
/// resumes where it stopped, keeps the search index current, suggests keywords,
/// and groups PDFs that share them. Everything runs on this device.
///
/// One task alternates extraction with analysis and grouping, so useful
/// collections appear while the rest of a large folder is still being read.
/// Records are written only through `PDFLibraryStore`.
@MainActor @Observable
final class PDFLibraryIndexer {
    let store: PDFLibraryStore
    let workBudget: BackgroundWorkBudget
    private let extractor: any TextExtracting
    private let analyzer: any InsightAnalyzing
    private let intelligence: LibraryIntelligence
    private let pageText: PageTextStore
    private let searchIndex: PersistentSearchIndex
    private let preferences: UserDefaults
    private let batchPause: Duration
    private let searchRefreshInterval: Duration

    /// Paused by the user. Kept across launches.
    private(set) var isPaused: Bool
    /// The PDF being read or analyzed right now.
    private(set) var currentTitle: String?
    /// Automatic collections, by name. Empty until analysis has run.
    private(set) var smartCollections: [SmartCollection] = []
    /// Advances when `smartCollections` or related-PDF suggestions may have changed.
    private(set) var organizationRevision = 0
    /// Analysis can finish after the last page update. Both kinds of evidence
    /// refresh an open search, without observing every extraction checkpoint.
    var searchRevision: Int { indexedTextRevision + store.keywordRevision }
    private var indexedTextRevision = 0
    private(set) var searchIndexError: String?
    /// Set when Sheaf's own page-text storage could not be used, or is damaged and could not be
    /// set aside, so reading or suggesting keywords stopped with the PDF still waiting. No PDF is
    /// at fault. Cleared once a later batch of pages or a PDF's keywords are saved, or a run ends
    /// with no PDF left waiting for either.
    private(set) var readingError: String?
    private(set) var hiddenTopics: Set<String>

    /// Observed, so `isRunning` and `isSettled` refresh when the work ends.
    @ObservationIgnored private var task: Task<Void, Never>?
    #if os(macOS)
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?
    #endif
    @ObservationIgnored private var runAgain = false
    @ObservationIgnored private var organizeTask: Task<Void, Never>?
    @ObservationIgnored private var organizationGeneration = 0
    /// The saved-text revision the search cache holds for each PDF. Nil until it has been read
    /// from the cache. Observed, so `searchCacheMissingCount` refreshes as the cache is filled.
    private var indexedRevisions: [UUID: String]?
    /// The last read of the cache's revisions failed, so it counts as holding nothing until a
    /// later read succeeds or `run()` rebuilds it.
    private var searchCacheUnreadable = false
    /// Set when `search` or `updateSearchIndex` was told by SQLite that the search cache is damaged,
    /// for the next `updateSearchIndex`, which rebuilds the cache and fills it from the saved text.
    @ObservationIgnored private var searchCacheDamaged = false
    /// Set when that rebuild is begun. It is done once in a launch: storage that goes on damaging
    /// the cache must not have every PDF's text put into it again and again.
    @ObservationIgnored private var rebuiltDamagedSearchCache = false
    /// True while `searchIndexError` is one that `search` set. A later search that finds a page
    /// clears such an error. One that `updateSearchIndex` set stays until an update succeeds,
    /// also when a search fails while it is showing.
    @ObservationIgnored private var searchErrorCameFromSearch = false
    @ObservationIgnored private var searchCacheCheck: Task<Void, Never>?
    /// Number of records inspected to find search updates, for the integration checks.
    @ObservationIgnored private(set) var searchRevisionChecks = 0
    /// The saved text each PDF had when this process went on reading it, and the text saved for
    /// it since. The search cache keeps the earlier text until the whole PDF is read, and every
    /// batch only adds pages after it, so `search` goes on showing those pages meanwhile.
    /// Kept in memory only: another launch checks the file again before it continues.
    @ObservationIgnored private var resumedText: [UUID: (earlier: String, latest: String)] = [:]
    /// PDFs set aside until the next folder scan: not downloaded, or changed since the scan.
    /// Observed, so `pendingCount` and `waitingCount` refresh when a scan clears it.
    private var deferred: Set<UUID> = []
    /// PDFs a reader shows, in the order the readers showed them, so the last was opened most
    /// recently. A PDF shown in two readers, as in two windows, is here twice. See `prefer(_:)`.
    @ObservationIgnored private var preferred: [UUID] = []
    /// Each pass advances in library order. Keep the candidate under the
    /// cursor until its save succeeds, including when a reader preempts it.
    @ObservationIgnored private var readingOffset = 0
    @ObservationIgnored private var analysisOffset = 0
    @ObservationIgnored private(set) var queueRecordChecks = 0
    @ObservationIgnored private var needsScan = false
    @ObservationIgnored private var requestedScan = false
    /// PDFs that already asked for a scan, with the file the record named then.
    /// A PDF asks again only after its record changes or the user retries it, so a
    /// PDF that an incomplete scan cannot mark missing does not rescan in a loop.
    @ObservationIgnored private var scanRequests: [UUID: ScannedFile] = [:]
    /// Set by the first `run()` of a launch, which counts a read the last process did not finish.
    @ObservationIgnored private var checkedInterruptedRead = false
    /// Set by `index` or `analyze` when it stopped because Sheaf's saved page text is damaged, for
    /// `run()`, which has the damaged store set aside and goes on with a fresh one.
    @ObservationIgnored private var metDamagedText = false
    /// Set once a damaged text store has been dealt with in this launch. It is done once: storage
    /// that goes on damaging what Sheaf saves must not have every PDF read again and again.
    @ObservationIgnored private var replacedDamagedText = false
    /// The store's two revisions as they were at the last regroup that finished and at the last
    /// look for unused page text that finished. Nil until the first of each in this launch.
    /// While the revisions are unchanged no PDF has changed, so a regroup would show the same
    /// collections and no more text can have gone out of use. Neither is done again until then:
    /// each reads every PDF on the main actor.
    @ObservationIgnored private var groupedRevisions: SavedRevisions?
    /// When the reading task may next regroup. See `regroupWhileReading`.
    @ObservationIgnored private var regroupNotBefore: ContinuousClock.Instant?
    @ObservationIgnored private var sweptRevisions: SavedRevisions?

    /// The store's two revisions, read together. Every saved change to a record advances one of
    /// them: the store saves only in `commit`, which advances `revision` whether or not it reloads the list, and in `saveProcessing`, which advances `processingRevision`.
    private struct SavedRevisions: Equatable {
        let records: Int
        let processing: Int
    }

    private var savedRevisions: SavedRevisions {
        SavedRevisions(records: store.revision, processing: store.processingRevision)
    }

    /// The batch of pages being read: the record, its file, and the text saved before the batch.
    /// It is kept in `preferences` while the batch runs, so a process that ends during the batch
    /// leaves it behind for the next launch.
    private struct ReadingMarker: Equatable {
        let id: UUID
        let sha256: String
        let textRevision: String?

        init(_ document: PDFRecord) {
            id = document.id; sha256 = document.sha256; textRevision = document.textRevision
        }

        init?(_ value: Any?) {
            guard let values = value as? [String: Any], let id = (values["id"] as? String).flatMap(UUID.init(uuidString:)),
                  let sha256 = values["sha256"] as? String,
                  values["textRevision"] == nil || values["textRevision"] is String else { return nil }
            self.id = id; self.sha256 = sha256; textRevision = values["textRevision"] as? String
        }

        var values: [String: Any] {
            var values: [String: Any] = ["id": id.uuidString, "sha256": sha256]
            if let textRevision { values["textRevision"] = textRevision }
            return values
        }
    }

    private struct ScannedFile: Equatable {
        let relativePath: String
        let sha256: String
        let byteCount: Int64
        let modifiedAt: Date?

        init(_ document: PDFRecord) {
            relativePath = document.relativePath
            sha256 = document.sha256; byteCount = document.byteCount; modifiedAt = document.fileModifiedAt
        }
    }

    private static let pausedKey = "sheafIndexingPaused"
    private static let hiddenTopicsKey = "sheafHiddenTopics"
    private static let readingNowKey = "sheafReadingNow"
    private static let interruptedReadsKey = "sheafInterruptedReads"
    private static let interruptedTwiceMessage =
        "Sheaf stopped twice while reading this PDF, so it was set aside. Use “Read this PDF again” to retry."

    /// The search cache's file in a library's storage folder. It is kept alone in a folder of its
    /// own, which `PersistentSearchIndex` marks as excluded from backups.
    static func searchCacheURL(in storageDirectory: URL) -> URL {
        storageDirectory.appendingPathComponent("SearchCache", isDirectory: true).appendingPathComponent("Search.sqlite")
    }

    init(store: PDFLibraryStore, storageDirectory: URL, workBudget: BackgroundWorkBudget,
         preferences: UserDefaults = .standard, extractor: any TextExtracting = TextExtractor(),
         analyzer: (any InsightAnalyzing)? = nil, batchPause: Duration = .milliseconds(150),
         searchRefreshInterval: Duration = .seconds(2)) {
        self.store = store
        self.workBudget = workBudget
        self.preferences = preferences
        self.extractor = extractor
        self.batchPause = batchPause
        self.searchRefreshInterval = searchRefreshInterval
        let intelligence = LibraryIntelligence()
        self.intelligence = intelligence
        self.analyzer = analyzer ?? intelligence
        pageText = PageTextStore(url: storageDirectory.appendingPathComponent("PageText.sqlite"))
        // An earlier version kept the search cache beside the library, where backups copied it.
        searchIndex = PersistentSearchIndex(url: Self.searchCacheURL(in: storageDirectory),
                                            legacyURL: storageDirectory.appendingPathComponent("Search.sqlite"))
        isPaused = preferences.bool(forKey: Self.pausedKey)
        hiddenTopics = Set(preferences.stringArray(forKey: Self.hiddenTopicsKey) ?? [])
        store.onChange = { [weak self] in self?.libraryChanged() }
        store.onScan = { [weak self] in self?.folderScanned() }
        workBudget.onChange = { [weak self] in self?.start() }
        #if os(macOS)
        terminationObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetReadingMarker() }
        }
        #endif
    }

    #if os(macOS)
    isolated deinit {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
    }
    #endif

    // MARK: Control

    var isRunning: Bool { task != nil }

    /// Discard derived snapshots without changing search coverage, saved
    /// text, or the results a reader is currently looking at.
    func releaseMemory() {
        lastSearchCatalog = nil
        lastSurvey = nil
        Task { [searchIndex] in await searchIndex.releaseMemory() }
    }

    /// What the counts below need to know of the library, from one read of each record.
    private struct Survey {
        /// Visible PDFs still in the folder whose text is queued or being read.
        var unread: [(id: UUID, isQueued: Bool)] = []
        /// Visible PDFs that are not being read and have saved text, with the text's revision.
        var read: [(id: UUID, revision: String)] = []
        /// Whether a PDF is waiting for its keywords, as `nextUnanalyzed` finds one.
        var hasUnanalyzed = false
    }

    /// The last survey, and the store's `revision` and `processingStatusRevision` it was made at.
    /// A record changes only in a save, and every save that can change a count advances one of
    /// the two. Saving how far a PDF has been read while it is still being read advances neither:
    /// no count depends on that PDF's saved text or its message. So the survey holds until they
    /// move, not only until the next few pages are saved.
    @ObservationIgnored private var lastSurvey: (revisions: (records: Int, status: Int), value: Survey)?
    /// One immutable input to successive searches, including the page
    /// revisions that belong to the same visible records as the metadata.
    private struct SearchCatalog {
        let saved: SavedRevisions
        var metadata: [SearchDocument] = []
        var text: [UUID: String] = [:]
        var unfinished: [UUID] = []
    }

    @ObservationIgnored private var lastSearchCatalog: SearchCatalog?
    @ObservationIgnored private(set) var searchCatalogBuilds = 0
    /// How many times the library was read for a survey. Only checks read this.
    @ObservationIgnored private(set) var surveyCount = 0

    /// The sidebar asks for these counts each time it is drawn, several times over, and each
    /// used to read every record. Now every record is read once for each saved change that can
    /// change a count, and a view that asks is drawn again when the store's revisions move, not
    /// for every record.
    private var survey: Survey {
        let revisions = (records: store.revision, status: store.processingStatusRevision)
        if let lastSurvey, lastSurvey.revisions == revisions { return lastSurvey.value }
        var survey = Survey()
        for document in store.documents where !document.isHidden {
            let state = document.processingState
            let revision = document.textRevision
            if state == .queued || state == .indexing {
                if !document.isMissing { survey.unread.append((document.id, state == .queued)) }
            } else if let revision {
                survey.read.append((document.id, revision))
                if !survey.hasUnanalyzed, state == .ready || state == .review, !document.hasCurrentInsights,
                   document.analysisFailedRevision != revision {
                    survey.hasUnanalyzed = true
                }
            }
        }
        surveyCount += 1
        lastSurvey = (revisions, survey)
        return survey
    }

    /// Visible PDFs still in the folder whose text is queued or being read, whether they
    /// can be read now or are set aside until the next scan.
    var unreadCount: Int { survey.unread.count }

    /// PDFs whose text has not been read yet and can be read now. PDFs set aside
    /// until the next scan are counted by `waitingCount` instead.
    var pendingCount: Int {
        let deferred = deferred
        return survey.unread.count { !deferred.contains($0.id) }
    }

    /// Unread PDFs set aside until a download or the next folder scan.
    var waitingCount: Int {
        let deferred = deferred
        return survey.unread.count { $0.isQueued && deferred.contains($0.id) }
    }

    /// Visible PDFs whose text has been read but is not in the search cache yet, so search
    /// cannot find their pages. Zero until the cache's saved revisions are known. PDFs
    /// still queued or being read are counted by `pendingCount` and `waitingCount` instead.
    var searchCacheMissingCount: Int {
        guard let cached = indexedRevisions ?? (searchCacheUnreadable ? [:] : nil) else { return 0 }
        return survey.read.count { cached[$0.id] != $0.revision }
    }

    /// True once reading and grouping are done for now: nothing is running, no
    /// regrouping is scheduled, and no visible PDF that can be read now is waiting
    /// to be read or analyzed. PDFs set aside until the next scan do not count.
    var isSettled: Bool {
        scheduledGroupings == 0 && pendingCount == 0 && !survey.hasUnanalyzed
    }
    /// Grouping passes scheduled or under way outside the reading task. Observed, so `isSettled` refreshes.
    private var scheduledGroupings = 0

    var failedDocuments: [PDFRecord] {
        store.documents.filter { !$0.isHidden && $0.processingState == .failed }
    }

    /// Begins or continues work. Safe to call often: at launch, after a scan,
    /// when the app becomes active, and after pausing ends.
    func start() {
        // Knowing what the search cache holds is not heavy work; filling it is.
        checkSearchCache()
        guard !isPaused, workBudget.allowsHeavyWork else { return }
        guard task == nil else { runAgain = true; return }
        task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await run()
            task = nil
            currentTitle = nil
            if runAgain { runAgain = false; start() }
        }
    }

    func pause() {
        isPaused = true
        preferences.set(true, forKey: Self.pausedKey)
        task?.cancel()
    }

    func resume() {
        isPaused = false
        preferences.set(false, forKey: Self.pausedKey)
        start()
    }

    /// Stops work and waits for it to wind down. Saved progress is kept.
    func stop() async {
        runAgain = false
        organizeTask?.cancel()
        task?.cancel()
        await task?.value
    }

    /// Groups the library as it was saved, without reading anything, so a launch
    /// shows its automatic collections while the folder is still being scanned.
    func showSavedCollections() {
        guard organizeTask == nil, smartCollections.isEmpty else { return }
        scheduledGroupings += 1
        organizeTask = Task(priority: .userInitiated) { [weak self] in
            defer { self?.scheduledGroupings -= 1 }
            await self?.organize()
        }
    }

    /// Returns once nothing is running or scheduled. For a clean shutdown and for checks.
    func waitUntilIdle() async {
        while task != nil || organizeTask != nil {
            if let task { await task.value }
            if let organizing = organizeTask {
                await organizing.value
                if organizeTask == organizing { organizeTask = nil }
            }
            await Task.yield()
        }
    }

    /// Reads a PDF again from its first page.
    func retry(_ document: PDFRecord) {
        guard store.saveProcessing(changingKeywordsOf: document, {
            document.processingState = .queued
            document.processingMessage = nil
            document.textRevision = nil
            document.insights = nil
            document.analysisFailedRevision = nil
        }) else { return }
        deferred.remove(document.id)
        readingOffset = 0
        scanRequests[document.id] = nil
        forgetInterruptedReads(of: document.id)
        start()
    }

    func retryFailed() { for document in failedDocuments { retry(document) } }

    /// Called when a reader shows this PDF, and `stopPreferring(_:)` when it no longer does.
    /// Meanwhile the PDF is read before every other PDF waiting to be read, so Find and search
    /// soon have its text. PDFs are otherwise read in the library's order, each to its last page
    /// before the next is begun, and a first scan gives every PDF one date, so that order is by
    /// path: a PDF the user opened could wait behind a long scan. A PDF being read meanwhile
    /// waits after its current batch, with the pages read so far, and is read on from there when
    /// its turn comes again. With several readers, the PDF opened last goes first.
    func prefer(_ id: UUID) { preferred.append(id) }

    func stopPreferring(_ id: UUID) {
        if let index = preferred.lastIndex(of: id) { preferred.remove(at: index) }
    }

    private var canWork: Bool { !Task.isCancelled && !isPaused && workBudget.allowsHeavyWork }

    private func libraryChanged() {
        readingOffset = 0
        analysisOffset = 0
        scheduleOrganization()
        start()
    }

    private func folderScanned() {
        // Every set-aside PDF is tried again after a scan; only a changed record may ask for another.
        deferred.removeAll()
        readingOffset = 0
        requestedScan = false
        scanRequests = scanRequests.filter { id, file in store.document(id).map { ScannedFile($0) == file } == true }
        // A PDF whose file changed starts counting interrupted reads again.
        if let counts = preferences.dictionary(forKey: Self.interruptedReadsKey) {
            let kept = counts.filter { _, value in
                ReadingMarker(value).map { store.document($0.id)?.sha256 == $0.sha256 } == true
            }
            if kept.count != counts.count {
                if kept.isEmpty { preferences.removeObject(forKey: Self.interruptedReadsKey) }
                else { preferences.set(kept, forKey: Self.interruptedReadsKey) }
            }
        }
        start()
    }

    // MARK: Reads that ended the app

    /// Records the batch of pages about to be read from this PDF. `index` writes it just
    /// before each extraction and clears it when the batch ends; only a process that ends
    /// during the batch leaves it behind. Checks call it to leave the marker such a process would.
    func markReading(_ document: PDFRecord) {
        preferences.set(ReadingMarker(document).values, forKey: Self.readingNowKey)
        // The marker matters only if the app ends moments from now, so it must
        // not still be waiting in memory then.
        preferences.synchronize()
    }

    /// An app that leaves the screen or quits in the ordinary way has not been
    /// ended by a PDF. Without this, quitting twice during the same batch would
    /// set a healthy PDF aside.
    func forgetReadingMarker() { clearReadingMarker() }

    private func clearReadingMarker() {
        preferences.removeObject(forKey: Self.readingNowKey)
    }

    private func forgetInterruptedReads(of id: UUID) {
        guard var counts = preferences.dictionary(forKey: Self.interruptedReadsKey),
              counts[id.uuidString] != nil else { return }
        counts[id.uuidString] = nil
        if counts.isEmpty { preferences.removeObject(forKey: Self.interruptedReadsKey) }
        else { preferences.set(counts, forKey: Self.interruptedReadsKey) }
    }

    /// A marker left by the last process means it ended while reading that batch. Each one
    /// is counted for the same PDF, file and saved text; at the second, the PDF is set aside
    /// as failed, so a PDF that ends the app does not end it again at every launch.
    private func countInterruptedRead() {
        let value = preferences.object(forKey: Self.readingNowKey)
        guard value != nil else { return }
        clearReadingMarker()
        guard let marker = ReadingMarker(value) else { return }
        var counts = preferences.dictionary(forKey: Self.interruptedReadsKey) ?? [:]
        let earlier = counts[marker.id.uuidString]
        // Only the first and second interruptions matter. A saved counter can overflow
        // on addition, and a preferences Boolean also bridges to an integer.
        let previous = (earlier as? [String: Any])?["count"] as? NSNumber
        let repeated = ReadingMarker(earlier) == marker && previous.map {
            CFGetTypeID($0) == CFNumberGetTypeID() && !CFNumberIsFloatType($0) && $0.int64Value > 0
        } == true
        var entry = marker.values
        entry["count"] = repeated ? 2 : 1
        counts[marker.id.uuidString] = entry
        preferences.set(counts, forKey: Self.interruptedReadsKey)
        guard repeated, let document = store.document(marker.id), ReadingMarker(document) == marker,
              [.queued, .indexing].contains(document.processingState) else { return }
        _ = store.saveProcessing {
            document.processingState = .failed
            document.processingMessage = Self.interruptedTwiceMessage
        }
    }

    // MARK: The work

    private func run() async {
        readingOffset = 0
        analysisOffset = 0
        if !checkedInterruptedRead {
            checkedInterruptedRead = true
            countInterruptedRead()
        }
        // A launch after a crash or force-quit can find a PDF still marked as being read.
        let interrupted = store.documents.filter { $0.processingState == .indexing }
        if !interrupted.isEmpty {
            guard store.saveProcessing({ for document in interrupted { document.processingState = .queued } }) else { return }
        }
        guard canWork else { return }
        await updateSearchIndex()
        guard canWork else { return }
        // Restore saved groups before beginning a potentially long PDF.
        await organize()
        while canWork {
            // At most one completed PDF is analyzed between extractions. This
            // prevents a large OCR backlog from withholding every collection,
            // without letting analysis starve newly discovered PDFs.
            if let document = nextUnanalyzed() {
                // Analysis can still form a collection, so the library is not settled until it is grouped again.
                scheduledGroupings += 1
                defer { scheduledGroupings -= 1 }
                guard await analyze(document) else {
                    // Only damaged page text is put right here; the PDF then gets its turn again.
                    guard await replaceDamagedText(), canWork else { return }
                    continue
                }
                guard canWork else { return }
                await regroupWhileReading()
            }
            guard canWork else { return }
            if let document = nextQueued() {
                let id = document.id
                guard await index(document) else {
                    guard await replaceDamagedText(), canWork else { return }
                    continue
                }
                guard canWork else { return }
                await updateSearchIndex(afterReading: id)
            } else if nextUnanalyzed() == nil {
                break
            }
        }
        guard canWork else { return }
        // No PDF is left waiting to be read or for keywords, so nothing is held up by Sheaf's own
        // text storage. A fault met in this run ended it before here. Without this the message
        // would stay when the waiting PDFs were hidden, went missing, were set aside, or failed
        // for their own fault.
        readingError = nil
        await retireUnusedText()
        if needsScan, !requestedScan {
            // A PDF changed after the last scan. Scan once more; the scan restarts this work.
            needsScan = false; requestedScan = true
            Task { [store] in await store.scanFolder() }
        }
    }

    /// Called when `index` or `analyze` stopped the work. Returns true when the cause was damaged
    /// page text and reading can go on: the damaged store was set aside under its kept name, or
    /// the file there now is one SQLite finds sound, and the next use starts or opens it. A store
    /// that only cannot be opened never gets here. This succeeds once in a launch. While saved
    /// text is in use nothing is moved, and when damage is met again after that once, the PDFs
    /// wait with the reason shown, as for storage that cannot be used; a later start tries them again.
    private func replaceDamagedText() async -> Bool {
        guard metDamagedText else { return false }
        metDamagedText = false
        if !replacedDamagedText, (try? await pageText.setAsideDamaged()) == true {
            replacedDamagedText = true
            return true
        }
        readingError = PageTextError.damaged.localizedDescription
        return false
    }

    /// Waiting to be read, and can be read now: shown in the library, in the folder, and not set
    /// aside until the next scan.
    private func canReadNow(_ document: PDFRecord) -> Bool {
        document.processingState == .queued && !document.isHidden && !document.isMissing && !deferred.contains(document.id)
    }

    /// Of the PDFs a reader shows that can be read now, the one opened last. Nil when there is
    /// none, and when `reading`, the PDF being read, was opened in a reader after it: a PDF that
    /// goes first is not put back to waiting for one that goes after it.
    private func preferredQueued(reading: UUID? = nil) -> PDFRecord? {
        for id in preferred.reversed() {
            if id == reading { return nil }
            if let document = store.document(id), canReadNow(document) { return document }
        }
        return nil
    }

    /// The PDF to read next: one a reader shows, as `preferredQueued` finds it, or else the first
    /// in the library's order.
    private func nextQueued() -> PDFRecord? {
        if let preferred = preferredQueued() { return preferred }
        let records = store.documents
        while readingOffset < records.count {
            queueRecordChecks += 1
            let document = records[readingOffset]
            if canReadNow(document) { return document }
            readingOffset += 1
        }
        return nil
    }

    private func nextUnanalyzed() -> PDFRecord? {
        let records = store.documents
        while analysisOffset < records.count {
            queueRecordChecks += 1
            let document = records[analysisOffset]
            let state = document.processingState
            if (state == .ready || state == .review), !document.isHidden, let revision = document.textRevision,
               !document.hasCurrentInsights, document.analysisFailedRevision != revision { return document }
            analysisOffset += 1
        }
        return nil
    }

    /// Reads one PDF's text, a few pages at a time. Returns false when all work should stop. Stops
    /// after a batch, with the PDF waiting again, when a PDF a reader shows is to be read before it.
    private func index(_ document: PDFRecord) async -> Bool {
        let id = document.id, digest = document.sha256, path = document.relativePath
        guard store.saveProcessing({
            document.processingState = .indexing
            if document.processingMessage == nil { document.processingMessage = "Reading…" }
        }) else { return false }
        currentTitle = document.title
        // A scan, an edit, or Hide may replace this job while extraction is suspended.
        func owns() -> Bool {
            store.document(id) === document && document.sha256 == digest && document.relativePath == path &&
            document.processingState == .indexing && !document.isHidden && !document.isMissing
        }
        func setAside(_ message: String, forgettingText: Bool = false) -> Bool {
            deferred.insert(id)
            return store.saveProcessing {
                document.processingState = .queued
                if forgettingText { document.textRevision = nil }
                // A wait replaces the progress report, but the saved pages still need review.
                let review = document.textRevision == nil ? nil : Self.carriedReviewNotice(document.processingMessage)
                document.processingMessage = Self.progressMessage(message, review: review)
            }
        }
        // Asks for one scan per PDF, until its record changes or it is retried.
        func requestScan() {
            let file = ScannedFile(document)
            guard scanRequests[id] != file else { return }
            scanRequests[id] = file
            needsScan = true
        }
        do {
            let lease = try await store.folder.open(relativePath: path, requestingDownload: false)
            defer { withExtendedLifetime(lease) {} }
            guard owns() else { return true }
            let sameFile = lease.byteCount == document.byteCount && lease.modifiedAt == document.fileModifiedAt
            let matches = sameFile ? try await store.folder.contentMatches(lease, sha256: digest) : false
            guard owns() else { return true }
            guard matches else {
                // The file is not the one the last scan identified. Let a scan identify it first.
                requestScan()
                return setAside("Changed in the folder. Waiting for the next scan.")
            }
            var saved: PageTextSnapshot?
            if let revision = document.textRevision { saved = try await pageText.snapshot(revision: revision) }
            guard owns() else { return true }
            // The file was just checked against this record, and `saved` is what has been read
            // from it. A PDF read from its first page has no earlier pages to go on showing.
            resumedText[id] = saved.map { (earlier: $0.revision, latest: $0.revision) }
            var checkpoint = try await pageText.begin(from: saved)
            defer { withExtendedLifetime(checkpoint) {} }
            // Review notices from earlier pages ride along in the saved progress
            // message, so a document resumed after a relaunch still ends in review.
            var reviewNotice = checkpoint.count > 0 ? Self.carriedReviewNotice(document.processingMessage) : nil
            while true {
                guard owns() else { return true }
                guard canWork else {
                    _ = store.saveProcessing { document.processingState = .queued }
                    return false
                }
                // Left behind only if the process ends during this batch.
                markReading(document)
                defer { clearReadingMarker() }
                let result = try await extractor.extract(url: lease.url, kind: .pdf, startingAt: checkpoint.count,
                                                         indexedTextBytes: checkpoint.textBytes)
                try Task.checkCancellation()
                guard owns() else { return true }
                let unchanged = await store.folder.isUnchanged(lease)
                guard owns() else { return true }
                guard unchanged else {
                    // Pages read so far may mix two versions of the file. Start over after a scan.
                    requestScan()
                    return setAside("Changed while being read. Waiting for the next scan.", forgettingText: true)
                }
                checkpoint = try await pageText.append(result.pages, to: checkpoint)
                guard owns() else { return true }
                if result.requiresReview, let batchNotice = result.notice, reviewNotice?.contains(batchNotice) != true {
                    reviewNotice = reviewNotice.map { $0 + " " + batchNotice } ?? batchNotice
                }
                let finished = result.nextPage == nil
                let notice = Self.combinedNotice(reviewNotice, result.notice ??
                    (finished && !checkpoint.hasReadableText ? ExtractionResult.noReadableTextNotice : nil))
                let revision = checkpoint.revision
                let saved: Bool
                if let next = result.nextPage {
                    // Still being read: only how far, which neither the outline nor the counts show.
                    let progress = "Read \(next) of \(result.totalPages) pages…"
                    saved = store.saveProcessing(progressOf: document, textRevision: revision,
                                                 message: Self.progressMessage(progress, review: reviewNotice))
                } else {
                    saved = store.saveProcessing(changingKeywordsOf: document) {
                        document.textRevision = revision
                        document.processingMessage = notice
                        document.processingState = result.requiresReview || reviewNotice != nil ? .review : .ready
                        document.insights = nil
                        document.analysisFailedRevision = nil
                    }
                }
                guard saved else { return false }
                readingError = nil
                resumedText[id]?.latest = revision
                clearReadingMarker()
                forgetInterruptedReads(of: id)
                if finished {
                    // The queue cursor is at or before this PDF, even when a
                    // reader chose a later PDF first. It now needs analysis.
                    analysisOffset = min(analysisOffset, readingOffset)
                    return true
                }
                // A PDF a reader shows goes first. This one waits for it with the pages read so far,
                // and is read on from there when its turn comes again in this run.
                if preferredQueued(reading: id) != nil {
                    return store.saveProcessing { document.processingState = .queued }
                }
                // Leave room for reading and for other apps during a large backlog.
                try await Task.sleep(for: batchPause)
            }
        } catch PDFFolder.FolderError.notDownloaded {
            guard owns() else { return true }
            return setAside("Not on this device yet. Open it to download it from iCloud.")
        } catch let error as PDFFolder.FolderError {
            guard owns() else { return true }
            // The file or the folder is not where the last scan found it.
            // A request made earlier in this run is kept.
            if error == .notAPDF { requestScan() }
            return setAside(error.localizedDescription)
        } catch is CancellationError {
            if owns() { _ = store.saveProcessing { document.processingState = .queued } }
            return false
        } catch PageTextError.unavailable {
            // Sheaf's own text storage could not be used; the PDF is not at fault. It stays
            // waiting with the pages already saved, and reading stops so the next PDF is not
            // failed for the same cause. A later start reads it once the storage can be used.
            // Nothing is being read meanwhile, so its row must not go on saying "Reading…". A
            // "Read N of M pages…" message stays: it carries the review notices of the saved pages.
            if owns() {
                _ = store.saveProcessing {
                    document.processingState = .queued
                    if document.processingMessage == "Reading…" { document.processingMessage = nil }
                }
            }
            readingError = PageTextError.unavailable.localizedDescription
            return false
        } catch PageTextError.damaged {
            // Sheaf's saved page text is damaged, which no later start mends; the PDF is not at
            // fault. It stays waiting as above, with the text revision its record names, and
            // `run()` has the damaged store set aside and reads the PDF into a fresh one.
            if owns() {
                _ = store.saveProcessing {
                    document.processingState = .queued
                    if document.processingMessage == "Reading…" { document.processingMessage = nil }
                }
            }
            metDamagedText = true
            return false
        } catch {
            guard owns() else { return true }
            // A provider may report its own error after cancellation.
            if Task.isCancelled {
                _ = store.saveProcessing { document.processingState = .queued }
                return false
            }
            return store.saveProcessing {
                document.processingState = .failed
                document.processingMessage = error.localizedDescription
            }
        }
    }

    private static let reviewSeparator = " Needs review: "

    private static func progressMessage(_ message: String, review: String?) -> String {
        message + (review.map { reviewSeparator + $0 } ?? "")
    }

    private static func carriedReviewNotice(_ message: String?) -> String? {
        guard let message, let range = message.range(of: reviewSeparator) else { return nil }
        let notice = String(message[range.upperBound...])
        return notice.isEmpty ? nil : notice
    }

    private static func combinedNotice(_ review: String?, _ batch: String?) -> String? {
        guard let review else { return batch }
        guard let batch, !review.contains(batch) else { return review }
        return review + " " + batch
    }

    /// Saved text for a PDF, or nil when none has been saved. If a record names
    /// text that no longer exists, the PDF is queued to be read again.
    func textSnapshot(for document: PDFRecord) async throws -> PageTextSnapshot? {
        guard store.isInLibrary(document) else { return nil }
        let digest = document.sha256
        while let revision = document.textRevision {
            try Task.checkCancellation()
            let snapshot = try await pageText.snapshot(revision: revision)
            try Task.checkCancellation()
            // The lease keeps the text alive even if a scan replaced this PDF or
            // Settings forgot it. Retry an append only while the contents still agree.
            guard store.isInLibrary(document), document.sha256 == digest else { return nil }
            guard document.textRevision == revision else { continue }
            if let snapshot { return snapshot }
            guard store.saveProcessing(changingKeywordsOf: document, {
                document.textRevision = nil
                document.insights = nil
                document.processingState = .queued
                document.processingMessage = nil
            }) else { throw PageTextError.unavailable }
            readingOffset = 0
            start()
            break
        }
        return nil
    }

    /// Reads which saved text the search cache holds, without waiting for `run()`:
    /// a paused or deferred library must still be able to say that search is incomplete.
    /// It reads one small table and changes nothing; filling the cache stays in `run()`.
    /// A read that failed is tried again by the next `start()` or `search()`, so a cache that
    /// can be opened again stops being counted as holding nothing.
    private func checkSearchCache() {
        guard indexedRevisions == nil, searchCacheCheck == nil else { return }
        searchCacheCheck = Task(priority: .utility) { [weak self, searchIndex] in
            let saved = try? await searchIndex.revisions()
            guard let self else { return }
            searchCacheCheck = nil
            // `run()` may have read or rebuilt the cache, and filled it further, in the meantime.
            guard indexedRevisions == nil else { return }
            if let saved {
                indexedRevisions = saved
                searchCacheUnreadable = false
            } else if !searchCacheUnreadable {
                searchCacheUnreadable = true
            }
        }
    }

    /// Called when SQLite said the search cache is damaged, which no later attempt mends. The cache
    /// counts as holding nothing from then on, so `searchCacheMissingCount` says search is
    /// incomplete, and the next `updateSearchIndex` rebuilds it. Returns true when that rebuild is
    /// still to come, for the caller to ask for the run that does it. After this launch's one
    /// rebuild it changes nothing and returns false: the damage is then only reported, as any
    /// other failure of the cache is, and neither a search nor an update asks for more work.
    private func noteDamagedSearchCache() -> Bool {
        guard !rebuiltDamagedSearchCache else { return false }
        searchCacheDamaged = true
        indexedRevisions = [:]
        return true
    }

    /// Reconcile the full cache when a run starts, after an error, or after a
    /// rebuild. Between extractions only the PDF just read can have new pages.
    /// Catalog edits and scans already schedule another run via start().
    private func updateSearchIndex(afterReading id: UUID? = nil) async {
        // A long refill makes its new text searchable as it goes, at most once per interval,
        // and a refill that is paused or deferred part-way announces what it added.
        var unannounced = false
        var announced = ContinuousClock.now
        defer { if unannounced { indexedTextRevision += 1 } }
        do {
            let incremental = id != nil && indexedRevisions != nil && !searchCacheDamaged && searchIndexError == nil
            if searchCacheDamaged {
                // Both are set before the rebuild is tried, so one that fails is not tried again
                // in this launch; what follows then reports whatever the cache still answers.
                searchCacheDamaged = false
                rebuiltDamagedSearchCache = true
                try await searchIndex.rebuild()
                // The new cache holds nothing, whatever was added to the damaged one meanwhile,
                // and has shown no fault. The refill below goes on from the saved page text.
                indexedRevisions = [:]
                searchIndexError = nil
                searchErrorCameFromSearch = false
            }
            if indexedRevisions == nil {
                // A temporary open or read failure must leave the files intact.
                // Only SQLite's explicit damage report schedules a rebuild below.
                indexedRevisions = try await searchIndex.revisions()
                searchCacheUnreadable = false
            }
            // Run even on a fresh launch with nothing left to index. Retry from
            // the same revision map after cancellation or a catalog read failure.
            if !incremental, let cached = indexedRevisions {
                let candidates = Set(cached.keys.filter { store.document($0) == nil })
                if !candidates.isEmpty {
                    let removed = try await searchIndex.prune(candidates: candidates) { [weak self] in
                        guard let self else { throw CancellationError() }
                        return try await self.savedDocumentIDs()
                    }
                    for id in removed {
                        indexedRevisions?.removeValue(forKey: id)
                        resumedText.removeValue(forKey: id)
                    }
                    if !removed.isEmpty {
                        unannounced = true
                        searchIndexError = nil
                        searchErrorCameFromSearch = false
                    }
                }
            }
            let records: [PDFRecord]
            if incremental, let id {
                guard let record = store.document(id) else { return }
                records = [record]
            } else {
                records = store.documents
            }
            searchRevisionChecks += records.count
            let pending = records.compactMap { document -> UUID? in
                guard let revision = document.textRevision, indexedRevisions?[document.id] != revision else { return nil }
                return document.id
            }
            guard !pending.isEmpty else {
                if !incremental && !searchErrorCameFromSearch { searchIndexError = nil }
                return
            }
            var skippedDamagedText = false
            for id in pending {
                guard canWork else { return }
                guard let document = store.document(id) else { continue }
                let snapshot: PageTextSnapshot
                do {
                    guard let saved = try await textSnapshot(for: document) else { continue }
                    snapshot = saved
                    guard canWork else { return }
                    try await searchIndex.update(id: id, snapshot: snapshot)
                } catch PageTextError.invalidCheckpoint {
                    // This PDF's own saved text failed validation. Its revision stays
                    // pending, but the other PDFs can still be made searchable.
                    guard canWork, !searchCacheDamaged else { return }
                    skippedDamagedText = true
                    searchIndexError = PageTextError.invalidCheckpoint.localizedDescription
                    searchErrorCameFromSearch = false
                    continue
                }
                // A search found the cache damaged meanwhile. Nothing more is counted as held by
                // it, and the run that search asked for rebuilds it.
                guard !searchCacheDamaged else { return }
                indexedRevisions?[id] = snapshot.revision
                unannounced = true
                if ContinuousClock.now - announced >= searchRefreshInterval {
                    indexedTextRevision += 1
                    unannounced = false
                    announced = .now
                }
            }
            guard !skippedDamagedText else { return }
            searchIndexError = nil
            searchErrorCameFromSearch = false
            indexedTextRevision += 1
            unannounced = false
        } catch is CancellationError {
        } catch {
            searchIndexError = error.localizedDescription
            // This error is the update's now, whatever a search said before: no search ends it.
            searchErrorCameFromSearch = false
            // A damaged cache is rebuilt at the start of the next pass. This run may have no
            // other, so one more run follows it. Work that has been paused, deferred or stopped
            // is not started again here: the start that ends a pause or a deferral does it.
            if case SearchIndexError.damaged = error, noteDamagedSearchCache(), canWork { runAgain = true }
        }
    }

    /// Suggests keywords for one PDF. Returns false when all work should stop.
    private func analyze(_ document: PDFRecord) async -> Bool {
        guard store.isInLibrary(document), let revision = document.textRevision else { return true }
        let digest = document.sha256
        currentTitle = document.title
        do {
            guard let snapshot = try await textSnapshot(for: document), snapshot.revision == revision else { return true }
            let result = try await analyzer.analyze(digest: digest, filename: document.filename, snapshot: snapshot)
            try Task.checkCancellation()
            guard store.isInLibrary(document), document.sha256 == digest, document.textRevision == revision,
                  [.ready, .review].contains(document.processingState) else { return true }
            guard store.saveProcessing(changingKeywordsOf: document, {
                document.insights = result
                document.analysisFailedRevision = nil
            }) else { return false }
            // This PDF's saved text was just read, so Sheaf's own text storage can be used again.
            readingError = nil
            try await Task.sleep(for: batchPause)
            return true
        } catch is CancellationError {
            return false
        } catch PageTextError.unavailable {
            // Sheaf's own text storage could not be used; the PDF is not at fault, so it is not
            // marked as one whose keywords could not be worked out. That mark lasts until the PDF
            // is read again, so its keywords would never be suggested. The work stops, so the next
            // PDF does not meet the same cause, and a later start suggests the keywords once the
            // storage can be used.
            readingError = PageTextError.unavailable.localizedDescription
            return false
        } catch PageTextError.damaged {
            // Sheaf's saved page text is damaged; the PDF is not at fault and is not marked.
            // `run()` has the damaged store set aside, and the PDF is then read again.
            metDamagedText = true
            return false
        } catch {
            guard !Task.isCancelled else { return false }
            guard store.isInLibrary(document), document.sha256 == digest, document.textRevision == revision else { return true }
            return store.saveProcessing { document.analysisFailedRevision = revision }
        }
    }

    // MARK: Automatic collections

    private func scheduleOrganization(after delay: Duration = .milliseconds(500)) {
        organizeTask?.cancel()
        scheduledGroupings += 1
        organizeTask = Task(priority: .utility) { [weak self] in
            defer { self?.scheduledGroupings -= 1 }
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.organize()
        }
    }

    /// Regroups after a PDF's keywords are suggested, so collections appear while a large
    /// folder is still being read, without regrouping taking more than about a tenth of the
    /// time. A regroup goes through every PDF's keywords, so in a large library one after
    /// each PDF came to more work than reading the PDFs. The next regroup waits ten times as
    /// long as the last one took: in a small library that is no wait at all. A regroup that
    /// is put off is scheduled for when its wait ends, so the last PDFs read are grouped too.
    private func regroupWhileReading() async {
        let now = ContinuousClock.now
        if let regroupNotBefore, now < regroupNotBefore {
            scheduleOrganization(after: now.duration(to: regroupNotBefore))
            return
        }
        await organize()
        regroupNotBefore = .now + now.duration(to: .now) * 10
    }

    /// Groups PDFs that share suggested keywords. Hidden PDFs and rejected keywords take no part.
    /// Returns at once when no PDF has changed since the last regroup that finished.
    private func organize() async {
        // Taken before the PDFs are read below: a change saved while the groups are worked out
        // leaves the store ahead of what is remembered, so the next call regroups.
        let revisions = savedRevisions
        // Checked before the generation advances, so related PDFs go on being answered from
        // the last regroup.
        guard revisions != groupedRevisions else { return }
        organizationGeneration += 1
        let generation = organizationGeneration
        // Keywords already decoded are read as they are. The rest, which is every PDF's at
        // the first regroup of a launch, are decoded off the main actor and kept. The PDFs
        // are handed on in the library's order either way.
        let keywords = store.suggestedKeywords
        var resolved: [(id: UUID, insights: DocumentInsights?)] = []
        var undecoded: [Int: SuggestedKeywordCache.Source] = [:]
        for document in store.documents where !document.isHidden {
            guard let source = keywords.source(of: document) else { continue }
            if let kept = keywords.kept(for: source) { resolved.append((source.id, kept)) }
            else { undecoded[resolved.count] = source; resolved.append((source.id, nil)) }
        }
        if !undecoded.isEmpty {
            let places = undecoded.keys.sorted()
            let decoded = await SuggestedKeywordCache.decode(places.compactMap { undecoded[$0] })
            keywords.keep(decoded)
            // A PDF hidden or changed while its keywords were decoded leaves the store's
            // revisions ahead of `revisions`, so the next call regroups without it.
            guard generation == organizationGeneration else { return }
            for (place, item) in zip(places, decoded) { resolved[place].insights = item.insights }
        }
        let snapshots = resolved.compactMap { item in item.insights.map { InsightDocument(id: item.id, insights: $0) } }
        do {
            let topics = try await intelligence.organize(snapshots, revision: generation)
            guard generation == organizationGeneration else { return }
            smartCollections = topics.filter { !hiddenTopics.contains($0.id) }.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
            // Only a regroup that is shown is remembered. One that was superseded or cancelled
            // returned above or threw, so the next call does its work.
            groupedRevisions = revisions
            organizationRevision += 1
        } catch {
            // A newer library revision superseded this calculation.
        }
    }

    /// PDFs that share topics with this one, with the shared keywords and a source passage.
    func relatedDocuments(for document: PDFRecord) async -> [RelatedDocument] {
        let generation = organizationGeneration
        guard !document.isHidden, document.hasCurrentInsights,
              let related = try? await intelligence.relatedDocuments(for: document.id, revision: generation),
              generation == organizationGeneration else { return [] }
        return related.filter { store.document($0.id)?.isHidden == false }
    }

    /// Stops showing one automatic collection. Its PDFs and their keywords are unchanged.
    func hideTopic(_ id: String) {
        hiddenTopics.insert(id)
        preferences.set(hiddenTopics.sorted(), forKey: Self.hiddenTopicsKey)
        smartCollections.removeAll { $0.id == id }
        organizationRevision += 1
    }

    func restoreHiddenTopics() {
        hiddenTopics = []
        preferences.removeObject(forKey: Self.hiddenTopicsKey)
        // No PDF changed, but the collections to show did: the regroup must not be skipped.
        groupedRevisions = nil
        scheduleOrganization()
    }

    // MARK: Search

    /// Searches titles, context, tags, suggested keywords, and page text of the
    /// PDFs shown in the library. Every hit says why it matched and on which page.
    func search(_ query: String) async -> [SearchHit] {
        await searchWithCoverage(query).hits
    }

    #if DEBUG && (os(macOS) || targetEnvironment(simulator))
    var simulatePageSearchFailure = false
    #endif

    func searchWithCoverage(_ query: String) async -> LibrarySearch.Response {
        // Results are shown with `searchCacheMissingCount`, so it is known before they are.
        checkSearchCache()
        await searchCacheCheck?.value
        let catalog = searchCatalog()
        let metadata = catalog.metadata
        let revisions = searchableRevisions(in: catalog)
        do {
            #if DEBUG && (os(macOS) || targetEnvironment(simulator))
            if simulatePageSearchFailure && SearchEngine.needsDocumentText(query) { throw CocoaError(.fileReadUnknown) }
            #endif
            let hits = try await searchIndex.search(query, metadata: metadata, expectedRevisions: revisions)
            // A page found for a query with words in it shows the cache was opened and searched,
            // so the error an earlier search met is over. Nothing less shows that: a search that
            // finds no page may not have opened the cache, and a query of filters alone never
            // opens it, though a suggested keyword can still give its hit a page.
            if searchErrorCameFromSearch, hits.contains(where: { $0.pageNumber != nil }),
               SearchEngine.needsDocumentText(query) {
                searchIndexError = nil
                searchErrorCameFromSearch = false
            }
            return .init(hits: hits)
        } catch is CancellationError {
            return .init(hits: [])
        } catch {
            // The error is this search's only when none was showing, or one a search set. One a
            // failed update set stays the update's, so no later search that finds a page ends it.
            searchErrorCameFromSearch = searchIndexError == nil || searchErrorCameFromSearch
            searchIndexError = error.localizedDescription
            // A damaged cache is rebuilt by the next run, which this asks for. `start()` does
            // nothing while reading is paused or deferred; the count shown with the results says
            // meanwhile that search is incomplete.
            if case SearchIndexError.damaged = error, noteDamagedSearchCache() { start() }
            // Titles, context, and tags stay searchable without the text index.
            return .init(hits: await Self.metadataMatches(query, in: metadata),
                         pageSearchFailed: SearchEngine.needsDocumentText(query))
        }
    }

    // Losing access to the text cache must not move a library-wide search
    // back onto the main actor.
    @concurrent
    private nonisolated static func metadataMatches(_ query: String, in metadata: [SearchDocument]) async -> [SearchHit] {
        SearchEngine.search(query, in: metadata)
    }

    private func searchCatalog() -> SearchCatalog {
        let saved = savedRevisions
        if let lastSearchCatalog, lastSearchCatalog.saved == saved { return lastSearchCatalog }
        let keywords = store.suggestedKeywords
        var catalog = SearchCatalog(saved: saved)
        for document in store.documents where !document.isHidden {
            let metadata = document.searchMetadata(keywords: keywords.insights(for: document)?.keywords ?? [])
            catalog.metadata.append(metadata)
            if let revision = document.textRevision {
                catalog.text[metadata.id] = revision
                if document.processingState == .queued || document.processingState == .indexing {
                    catalog.unfinished.append(metadata.id)
                }
            }
        }
        searchCatalogBuilds += 1
        lastSearchCatalog = catalog
        return catalog
    }

    /// The index can catch up without a record save. Check the live cache
    /// only for unfinished PDFs, where it can still hold a verified earlier
    /// prefix of the pages this process has gone on reading.
    private func searchableRevisions(in catalog: SearchCatalog) -> [UUID: String] {
        var text = catalog.text
        for id in catalog.unfinished {
            guard let resumed = resumedText[id], resumed.latest != resumed.earlier,
                  text[id] == resumed.latest, indexedRevisions?[id] == resumed.earlier else { continue }
            text[id] = resumed.earlier
        }
        return text
    }

    // MARK: Housekeeping

    /// Removes saved text that no record names any more, such as the text of an
    /// earlier version of a rewritten PDF. Skipped whenever anything is reading text,
    /// and when no PDF has changed since the last time it finished.
    private func retireUnusedText() async {
        // Taken before the saved records are read: a change saved meanwhile leaves the store
        // ahead of what is remembered, so the next run looks again.
        let revisions = savedRevisions
        guard revisions != sweptRevisions else { return }
        let retired = try? await pageText.retireUnreachable { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.savedTextRevisions()
        }
        // Put off because text was being read, or failed: nothing is remembered, so the next run tries again.
        if let retired, !retired.busy { sweptRevisions = revisions }
    }

    private func savedDocumentIDs() throws -> Set<UUID> {
        let context = ModelContext(store.container)
        context.autosaveEnabled = false
        var fetch = FetchDescriptor<PDFRecord>()
        fetch.includePendingChanges = false
        fetch.propertiesToFetch = [\.id]
        return Set(try context.fetch(fetch).map(\.id))
    }

    private func savedTextRevisions() throws -> Set<String> {
        guard task != nil, nextQueued() == nil else { throw CancellationError() }
        return try store.savedTextRevisions()
    }
}
