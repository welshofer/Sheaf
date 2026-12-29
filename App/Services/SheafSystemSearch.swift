import Foundation
import AppIntents
import CoreSpotlight
import UniformTypeIdentifiers
import SheafCore

/// What another part of the system asked this window to show: a PDF chosen in
/// Spotlight or Shortcuts, or a search to run in the library.
enum SheafOpenRequest: Equatable {
    case document(UUID)
    case search(String)
}

@MainActor
protocol SheafSearchIndex {
    var available: Bool { get }
    func clear(domain: String) async throws
    func remove(_ identifiers: [String]) async throws
    func submit(_ items: [CSSearchableItem]) async throws
}

private struct SystemSearchIndex: SheafSearchIndex {
    let index = CSSearchableIndex.default()
    var available: Bool { CSSearchableIndex.isIndexingAvailable() }
    func clear(domain: String) async throws { try await index.deleteSearchableItems(withDomainIdentifiers: [domain]) }
    func remove(_ identifiers: [String]) async throws { try await index.deleteSearchableItems(withIdentifiers: identifiers) }
    func submit(_ items: [CSSearchableItem]) async throws { try await index.indexSearchableItems(items) }
}

/// Lists the library's PDFs in the system's own search on this device, so a title,
/// note, tag, or suggested keyword typed into Spotlight finds the PDF and opens it
/// in Sheaf. The index is the device's: nothing is uploaded, and the entries are
/// removed when a PDF is hidden, is gone from the folder, or the library is cleared.
/// Sheaf works the same when the system's index is unavailable.
@MainActor
final class SheafSpotlight {
    static let domain = "sheaf.pdf"
    private struct Entry: Equatable {
        let title: String, notes: String, tags: [String], keywords: [String], path: String
    }

    private let store: PDFLibraryStore
    private let index: any SheafSearchIndex
    private var indexed: [UUID: Entry] = [:]
    private var needsReset = true
    private var updating = false
    private var refreshAgain = false
    private let delay: Duration
    private var pending: Task<Void, Never>?
    private var wholeLibrary = false
    private var keywordChanges: Set<UUID> = []

    init(store: PDFLibraryStore, index: (any SheafSearchIndex)? = nil, delay: Duration = .seconds(2)) {
        self.store = store
        self.index = index ?? SystemSearchIndex()
        self.delay = delay
        store.onSuggestedKeywordsChange = { [weak self] id in
            guard let self else { return }
            if !wholeLibrary { keywordChanges.insert(id) }
            schedule()
        }
    }

    func libraryChanged() {
        wholeLibrary = true
        schedule()
    }

    /// An unchanged foreground scan sends no change notification. Give an
    /// interrupted publication another chance without polling while unavailable.
    func retryIfNeeded() {
        // If a write is still in flight, publishPending rechecks needsReset
        // after it settles. A successful write leaves no work to repeat.
        if needsReset || updating { schedule() }
    }

    /// Keep the first deadline. Continuous analysis must not indefinitely
    /// postpone a change such as a PDF being hidden or forgotten.
    private func schedule() {
        guard pending == nil else { return }
        pending = Task { [weak self, delay] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            pending = nil
            await publishPending()
        }
    }

    func refresh() async {
        wholeLibrary = true
        await publishPending()
    }

    /// A change during a write needs a fresh snapshot after that write settles.
    private func publishPending() async {
        guard !updating else { refreshAgain = true; return }
        updating = true
        defer { updating = false }
        repeat {
            refreshAgain = false
            let ids = needsReset || wholeLibrary ? nil : keywordChanges
            wholeLibrary = false
            keywordChanges.removeAll()
            if ids?.isEmpty != true { await update(only: ids) }
        } while refreshAgain
    }

    private func update(only ids: Set<UUID>?) async {
        guard index.available else { needsReset = true; return }
        let revision = store.revision
        // An edit or Hide while a request is in flight may affect both
        // submitted and pending entries. Reconcile as soon as it settles.
        defer {
            if store.revision != revision {
                wholeLibrary = true
                refreshAgain = true
            }
        }
        let records = ids?.compactMap { store.document($0) } ?? store.documents
        var current: [UUID: Entry] = [:]
        for document in records where store.isInLibrary(document) && !document.isHidden && !document.isMissing {
            let keywords = store.suggestedKeywords.insights(for: document)?.keywords.map(\.label) ?? []
            current[document.id] = Entry(title: document.title, notes: document.context, tags: document.tags,
                                         keywords: Array(keywords.prefix(24)), path: document.relativePath)
        }
        do {
            if needsReset {
                try await index.clear(domain: Self.domain)
                indexed.removeAll()
                indexed.reserveCapacity(current.count)
                needsReset = false
            } else {
                let removed: [UUID]
                if let ids {
                    removed = ids.compactMap { indexed[$0] != nil && current[$0] == nil ? $0 : nil }
                } else {
                    removed = indexed.keys.filter { current[$0] == nil }
                }
                if !removed.isEmpty {
                    try await index.remove(removed.map(\.uuidString))
                    for id in removed { indexed[id] = nil }
                }
            }
            guard store.revision == revision else { return }
            // Keep the value snapshot for comparison, but build only the
            // searchable items for this submission, even during a full reset.
            let limit = 500
            var batch: [(UUID, Entry)] = []
            batch.reserveCapacity(min(limit, current.count))
            for (id, entry) in current where indexed[id] != entry {
                batch.append((id, entry))
                if batch.count == limit {
                    try await submit(batch)
                    guard store.revision == revision else { return }
                    batch.removeAll(keepingCapacity: true)
                }
            }
            if !batch.isEmpty { try await submit(batch) }
        } catch {
            // A failed submission can still have published some of its items.
            // The next refresh must rebuild even the entries unchanged since the last success.
            needsReset = true
        }
    }

    /// Record exactly what succeeded, even if a later batch is superseded.
    private func submit(_ batch: [(UUID, Entry)]) async throws {
        try await index.submit(batch.map { id, entry in Self.item(for: id, entry: entry) })
        for (id, entry) in batch { indexed[id] = entry }
    }

    private static func item(for id: UUID, entry: Entry) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .pdf)
        attributes.title = entry.title
        attributes.displayName = entry.title
        attributes.contentDescription = entry.notes.isEmpty ? PDFLibraryPath.filename(of: entry.path) : entry.notes
        attributes.keywords = entry.tags + entry.keywords
        attributes.comment = entry.notes.isEmpty ? nil : entry.notes
        return CSSearchableItem(uniqueIdentifier: id.uuidString, domainIdentifier: Self.domain, attributeSet: attributes)
    }
}

// MARK: Shortcuts

/// One PDF in the library, as Shortcuts and Siri name it.
struct SheafPDFEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "PDF")
    static let defaultQuery = SheafPDFQuery()

    let id: UUID
    let title: String
    let filename: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(filename)")
    }

    @MainActor init(_ record: PDFRecord) {
        id = record.id
        title = record.title
        filename = record.filename
    }
}

struct SheafPDFQuery: EntityStringQuery {
    @MainActor func entities(for identifiers: [UUID]) async throws -> [SheafPDFEntity] {
        try Task.checkCancellation()
        guard let store = SheafSession.current?.store else { return [] }
        // Resolving previously selected PDFs has no suggestion limit.
        return store.documents(withIDs: Set(identifiers))
            .filter { !$0.isHidden && !$0.isMissing }
            .map(SheafPDFEntity.init)
    }

    @MainActor func entities(matching string: String) async throws -> [SheafPDFEntity] {
        let words = string.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        return try suggestions(matching: words)
    }

    @MainActor func suggestedEntities() async throws -> [SheafPDFEntity] {
        try suggestions(matching: [])
    }

    @MainActor private func suggestions(matching words: [String]) throws -> [SheafPDFEntity] {
        guard let store = SheafSession.current?.store else { return [] }
        var results: [SheafPDFEntity] = []
        for record in store.documents {
            try Task.checkCancellation()
            guard !record.isHidden, !record.isMissing else { continue }
            if !words.isEmpty {
                let text = (record.title + " " + record.filename + " " + record.tags.joined(separator: " ")).lowercased()
                guard words.allSatisfy(text.contains) else { continue }
            }
            results.append(SheafPDFEntity(record))
            if results.count == 50 { break }
        }
        return results
    }
}

struct OpenSheafPDFIntent: AppIntent {
    static let title: LocalizedStringResource = "Open PDF"
    static let description = IntentDescription("Opens a PDF from your Sheaf library.")
    static let openAppWhenRun = true

    @Parameter(title: "PDF") var pdf: SheafPDFEntity

    @MainActor func perform() async throws -> some IntentResult {
        SheafSession.deliver(.document(pdf.id))
        return .result()
    }
}

struct SearchSheafIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Sheaf"
    static let description = IntentDescription("Searches the titles, tags, and text of your PDFs in Sheaf.")
    static let openAppWhenRun = true

    @Parameter(title: "Search for") var text: String

    @MainActor func perform() async throws -> some IntentResult {
        SheafSession.deliver(.search(text))
        return .result()
    }
}

struct SheafShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SearchSheafIntent(), phrases: ["Search \(.applicationName)"],
                    shortTitle: "Search Sheaf", systemImageName: "magnifyingglass")
        AppShortcut(intent: OpenSheafPDFIntent(), phrases: ["Open a PDF in \(.applicationName)"],
                    shortTitle: "Open PDF", systemImageName: "doc.text")
    }
}
