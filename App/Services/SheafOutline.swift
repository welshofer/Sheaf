import Foundation
import SheafCore

/// A branch in the single library outline.
enum SheafScope: Hashable {
    case all, recent, needsAttention, hidden
    /// Shown PDFs still in the folder whose contents are the same as another's.
    case duplicates
    case topic(String)
    case collection(UUID)

    var treeID: String {
        switch self {
        case .all: "library"
        case .recent: "recent"
        case .needsAttention: "attention"
        case .hidden: "hidden"
        case .duplicates: "duplicates"
        case .topic(let id): "topic-" + id
        case .collection(let id): "collection-" + id.uuidString
        }
    }
}

enum SheafSort: String, CaseIterable, Identifiable {
    case newest, title, modified, size
    var id: String { rawValue }
    var label: String {
        switch self {
        case .newest: "Newest first"
        case .title: "Title"
        case .modified: "Recently changed"
        case .size: "Largest first"
        }
    }
}

extension SheafSort {
    /// What a list sorted this way says beside a PDF: the value the order comes from.
    nonisolated func listDetail(byteCount: Int64, addedAt: Date, modifiedAt: Date?) -> String {
        let day = Date.FormatStyle.dateTime.day().month(.abbreviated).year()
        switch self {
        case .size: return ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
        case .modified: return modifiedAt.map { $0.formatted(day) } ?? "No date"
        case .newest, .title: return addedAt.formatted(day)
        }
    }
}

/// The PDFs under every branch of the library tree, worked out together.
///
/// The tree shows a count on every branch, open or closed, and is drawn again
/// whenever a PDF is opened, a branch is opened or closed, or a change is saved.
/// Filtering the whole library once for each branch read every PDF's record once
/// per branch, and sorting each branch by title read two titles from records in
/// every comparison. Reading a field from a record costs far more than comparing
/// two values. So each record is read once, the library is sorted by title once
/// when the sort is Title, and one walk puts each PDF under its branches. Every
/// branch has the PDFs that filtering the library for it gives, in the same order.
@MainActor
struct SheafOutline {
    private let branches: [SheafScope: [PDFRecord]]
    /// How many records the one read below went through: one for each PDF. Only
    /// checks read this. It is the outline's own count and cannot show a record
    /// being read again somewhere else, so the check that reads it also times the
    /// outline against a filter for each branch.
    let recordReads: Int
    /// Whether a shown PDF has saved passages, those that cannot be read included: the tree then
    /// lists Saved Passages. Found in the one read of each record, so it is what was saved when the
    /// outline was built.
    let hasVisiblePassages: Bool

    /// What the tree needs to know about one PDF, kept from the one read of its record.
    private struct Entry {
        let record: PDFRecord
        let isHidden: Bool
        var isRecent = false
        var needsAttention = false
        /// Read only when there are collections to list the PDF under.
        var collectionIDs: [UUID] = []
        /// Read only when there are automatic collections to look the PDF up in.
        var id: UUID?
        /// The contents hash of a shown PDF still in the folder, for finding its copies. Nil for any other.
        var contents: String?
        /// Read only when the sort is Title.
        var title = ""
        /// Read only when the sort is Recently changed. A file with no date sorts last.
        var modified = Date.distantPast
        /// Read only when the sort is Largest first.
        var bytes: Int64 = 0
    }

    /// - Parameters:
    ///   - documents: Every PDF, hidden ones included, in the order Newest first lists them.
    ///   - collections: The user's collections that have a branch.
    ///   - topics: The automatic collections that have a branch.
    ///   - now: Recent is the week before this.
    init(documents: [PDFRecord], collections: [PDFCollectionRecord], topics: [SmartCollection],
         sort: SheafSort, now: Date) {
        let cutoff = Calendar.current.date(byAdding: .day, value: -7, to: now) ?? .distantPast

        // Each branch has a place in `members`.
        var scopes: [SheafScope] = [.all, .recent, .needsAttention, .hidden, .duplicates]
        let library = 0, recent = 1, attention = 2, hidden = 3, duplicates = 4
        var collectionPlaces: [UUID: Int] = [:]
        for id in collections.map(\.id) where collectionPlaces[id] == nil {
            collectionPlaces[id] = scopes.count
            scopes.append(.collection(id))
        }
        // An automatic collection names its PDFs. Turned round, a PDF finds the
        // collections it is in with one lookup, not one for each collection.
        var topicPlaces: [UUID: [Int]] = [:]
        var topicIDs = Set<String>()
        for topic in topics where topicIDs.insert(topic.id).inserted {
            for id in topic.members.keys { topicPlaces[id, default: []].append(scopes.count) }
            scopes.append(.topic(topic.id))
        }

        // The one read of each record. Nothing below this reads a record again.
        // A hidden PDF is only ever listed under Hidden, so the rest of it is not read.
        let readsCollections = !collectionPlaces.isEmpty, readsID = !topicPlaces.isEmpty, readsTitle = sort == .title
        var reads = 0, passages = false
        var entries = documents.map { record -> Entry in
            reads += 1
            var entry = Entry(record: record, isHidden: record.isHidden)
            if readsTitle { entry.title = record.title }
            if sort == .modified { entry.modified = record.fileModifiedAt ?? .distantPast }
            if sort == .size { entry.bytes = record.byteCount }
            guard !entry.isHidden else { return entry }
            // Read only until a shown PDF is found to have saved passages.
            if !passages { passages = record.hasSavedPassages }
            entry.isRecent = record.addedAt >= cutoff
            let isMissing = record.isMissing
            entry.needsAttention = [.failed, .review].contains(record.processingState) || isMissing
            if !isMissing { entry.contents = record.sha256 }
            if readsCollections { entry.collectionIDs = record.collectionIDs }
            if readsID { entry.id = record.id }
            return entry
        }

        // One sort for the whole library, on the values already read. PDFs that tie keep
        // the order they had, so each branch comes out in the order that sorting that
        // branch alone gives.
        func reorder(_ ascending: (Entry, Entry) -> ComparisonResult) {
            let order = entries.indices.sorted { left, right in
                let comparison = ascending(entries[left], entries[right])
                return comparison == .orderedSame ? left < right : comparison == .orderedAscending
            }
            entries = order.map { entries[$0] }
        }
        switch sort {
        case .newest: break
        case .title: reorder { $0.title.localizedStandardCompare($1.title) }
        case .modified:
            reorder { $0.modified == $1.modified ? .orderedSame : ($0.modified > $1.modified ? .orderedAscending : .orderedDescending) }
        case .size:
            reorder { $0.bytes == $1.bytes ? .orderedSame : ($0.bytes > $1.bytes ? .orderedAscending : .orderedDescending) }
        }

        // Contents that more than one shown PDF in the folder has.
        var seen = Set<String>(), copied = Set<String>()
        for entry in entries {
            if let contents = entry.contents, !seen.insert(contents).inserted { copied.insert(contents) }
        }

        var members = [[PDFRecord]](repeating: [], count: scopes.count)
        for entry in entries {
            guard !entry.isHidden else {
                members[hidden].append(entry.record)
                continue
            }
            members[library].append(entry.record)
            if entry.isRecent { members[recent].append(entry.record) }
            if entry.needsAttention { members[attention].append(entry.record) }
            if let contents = entry.contents, copied.contains(contents) { members[duplicates].append(entry.record) }
            for id in entry.collectionIDs {
                // All memberships for one PDF are processed together. If it
                // already joined this branch it must still be the last member.
                guard let place = collectionPlaces[id], members[place].last !== entry.record else { continue }
                members[place].append(entry.record)
            }
            if let id = entry.id, let places = topicPlaces[id] {
                for place in places { members[place].append(entry.record) }
            }
        }
        branches = Dictionary(zip(scopes, members), uniquingKeysWith: { first, _ in first })
        recordReads = reads
        hasVisiblePassages = passages
    }

    /// The PDFs under a branch, in the sort order the outline was built with.
    /// A branch the outline was not built for has none.
    func members(of scope: SheafScope) -> [PDFRecord] { branches[scope] ?? [] }

    /// The heading over the search results: how many there are, once a search has returned.
    nonisolated static func searchResultsTitle(count: Int?) -> String {
        switch count {
        case nil: "Search results"
        case 0?: "No results"
        case 1?: "1 result"
        case let count?: "\(count.formatted()) results"
        }
    }

    /// What an empty Library says: its title and the line under it.
    ///
    /// A PDF that is not downloaded has no record until it arrives, so a folder
    /// whose PDFs are all still in iCloud leaves the Library empty. It then says
    /// where they are, not that there are none.
    /// - Parameter count: The PDFs the last scan found that are not on this device.
    nonisolated static func libraryEmptyText(notDownloaded count: Int) -> (title: String, line: String) {
        if count == 1 {
            return ("1 PDF is in iCloud and not on this device yet", "It appears here once it is downloaded.")
        }
        if count > 1 {
            return ("\(count.formatted()) PDFs are in iCloud and not on this device yet",
                    "They appear here once they are downloaded.")
        }
        return ("No PDFs yet", "PDFs added to your folder appear here.")
    }

    /// How many PDFs an empty Library says are in iCloud: the store's count, or
    /// none while a folder chosen since a scan was last seen to end is scanned.
    ///
    /// The store counts the PDFs that are not downloaded as a scan ends, and
    /// drops that count as a different folder is chosen, so it holds none for the
    /// new folder until that folder's first scan ends. This does not lean on
    /// that: an earlier folder's count would be a claim about the wrong folder,
    /// so while a scan runs, the count handed in is said only when the folder has
    /// not been chosen again since a scan was last seen to end. A repeat scan of
    /// the same folder, such as those that follow Download, keeps its count, and
    /// so does any time when no scan is running.
    /// - Parameters:
    ///   - count: The store's `waitingPaths.count`.
    ///   - isScanning: The store's `isScanningFolder`.
    ///   - folderRevision: The store's `folderRevision` now.
    ///   - scannedRevision: The store's `folderRevision` when no scan was last
    ///     seen running, or nil when one has been running all the while.
    nonisolated static func notDownloadedToSay(_ count: Int, isScanning: Bool, folderRevision: Int,
                                               scannedRevision: Int?) -> Int {
        isScanning && scannedRevision != folderRevision ? 0 : count
    }

    /// What `status(of:)` says about a PDF.
    struct Status: Equatable {
        let text: String
        /// The name of the symbol shown with `text`.
        let image: String
        /// The PDF is no longer in the folder, could not be read, or needs review: the PDFs listed
        /// under Needs attention. The overview marks its cover and says `text` in place of its
        /// path. A PDF waiting to be read or being read does not need attention.
        let needsAttention: Bool
    }

    /// What the library says about a PDF that is not ready to read: beside its title in the
    /// sidebar, and in the overview as its cover's spoken value. A PDF no longer in the folder
    /// says so first, whatever became of its reading. Nil for a PDF that is ready to read.
    static func status(of document: PDFRecord) -> Status? {
        if document.isMissing { return Status(text: "No longer in the folder", image: "questionmark.folder", needsAttention: true) }
        switch document.processingState {
        case .failed: return Status(text: "Could not be read", image: "exclamationmark.circle", needsAttention: true)
        case .review: return Status(text: "Needs review", image: "exclamationmark.circle", needsAttention: true)
        case .indexing: return Status(text: document.processingMessage ?? "Reading…", image: "text.viewfinder", needsAttention: false)
        case .queued: return Status(text: document.processingMessage ?? "Waiting to be read", image: "clock", needsAttention: false)
        case .ready: return nil
        }
    }

    /// The line under a PDF's title in the overview's list: why the PDF needs attention, or else
    /// its path in the folder. A PDF waiting to be read or being read keeps its path.
    static func overviewLine(of document: PDFRecord) -> String {
        guard let status = status(of: document), status.needsAttention else { return document.relativePath }
        return status.text
    }
}

/// The last outline built, kept until something it was built from changes.
///
/// The sidebar and the covers beside it are drawn again for every tap, every letter typed
/// into search, and every branch opened or closed, and each used to build the outline again,
/// reading every record. A record changes only in a save, and every save of anything an
/// outline is built from advances the store's `revision` or its `processingStatusRevision`.
/// Saving how far a PDF has been read while it is still being read advances neither: no
/// branch depends on that PDF's saved text or its message, so a folder's first read does not
/// build the outline again after every few pages. The automatic collections change only with
/// the indexer's organization revision. So an outline holds until one of those moves, the sort
/// changes, or the hour does, which is as often as Recent is worked out again.
@MainActor
final class SheafOutlineMemo {
    private struct Key: Equatable {
        let records: Int, status: Int, organization: Int, sort: SheafSort, hour: Int
    }
    private var last: (key: Key, outline: SheafOutline)?
    /// How many outlines were built. Only checks read this.
    private(set) var buildCount = 0

    func outline(store: PDFLibraryStore, indexer: PDFLibraryIndexer, sort: SheafSort, now: Date = .now) -> SheafOutline {
        let key = Key(records: store.revision, status: store.processingStatusRevision,
                      organization: indexer.organizationRevision, sort: sort,
                      hour: Int(now.timeIntervalSinceReferenceDate / 3_600))
        if let last, last.key == key { return last.outline }
        let outline = SheafOutline(documents: store.documents, collections: store.activeCollections,
                                   topics: indexer.smartCollections, sort: sort, now: now)
        buildCount += 1
        last = (key, outline)
        return outline
    }
}
