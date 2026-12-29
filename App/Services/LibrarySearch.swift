import Foundation
import Observation
import SheafCore

/// The library's search, kept out of the view so that reading PDFs cannot restart it.
///
/// The view runs `run` from one task whose identity is the query and `refresh`, and reports
/// every change to the library, and to the text read from it, with `libraryChanged`. A new
/// query cancels that task and its search, and waits before searching so that typing settles.
/// A change while a search for the same query waits or runs cancels nothing: once the hits of
/// a search that began before the change are shown, one more search follows. Reading a folder
/// changes the library once for every PDF, and a search that each change restarted could show
/// nothing until reading ended.
@MainActor @Observable
final class LibrarySearch {
    /// What the last search for `queryForHits` found, or nil until its first search returns.
    private(set) var hits: [SearchHit]? { didSet { displayed = nil } }
    /// The query `hits` belongs to. Hits are shown only while this is still the query.
    private(set) var queryForHits = ""
    /// Advances when the library changes while no search waits or runs. It is part of the
    /// identity of the view's search task, so that task then searches once more.
    private(set) var refresh = 0

    struct Response {
        let hits: [SearchHit]
        var pageSearchFailed = false
    }

    private var pageSearchFailed = false

    struct Results {
        let pageSearchFailed: Bool
        fileprivate(set) var hits: [SearchHit] = []
        fileprivate var positions: [UUID: Int] = [:]

        subscript(id: UUID) -> SearchHit? { positions[id].map { hits[$0] } }
    }

    @ObservationIgnored private var displayed: (store: ObjectIdentifier, revision: Int, results: Results)?

    /// Keep usable results during a refresh, even if a search that started
    /// before a library change finishes late. A page belongs to the contents
    /// searched. A missing PDF can still have those contents in the library.
    func results(for query: String, in store: PDFLibraryStore) -> Results? {
        guard query == queryForHits, let hits else { return nil }
        let revision = store.revision
        if let displayed, displayed.store == ObjectIdentifier(store), displayed.revision == revision {
            return displayed.results
        }
        var results = Results(pageSearchFailed: pageSearchFailed)
        for hit in hits {
            guard let document = store.document(hit.id), !document.isHidden,
                  document.sha256 == hit.originalSHA256 else { continue }
            results.positions[hit.id] = results.hits.count
            results.hits.append(hit)
        }
        displayed = (ObjectIdentifier(store), revision, results)
        return results
    }

    @ObservationIgnored private let settle: Duration
    /// The call of `run` that is waiting or searching. A later call takes its place.
    @ObservationIgnored private var running: UUID?
    /// Set by a change that arrived after the search now running began.
    @ObservationIgnored private var changed = false

    init(settle: Duration = .milliseconds(250)) {
        self.settle = settle
    }

    /// Shows what `find` returns for `query`, in the order it returns it, and searches again
    /// for as long as the library changed meanwhile. Returns once the hits shown are current,
    /// or when the caller's task is cancelled. Hits for the same query stay while it is
    /// searched again; a new query shows none until its first search returns.
    func run(_ query: String, find: @MainActor (String) async -> [SearchHit]) async {
        await runWithCoverage(query) { Response(hits: await find($0)) }
    }

    func runWithCoverage(_ query: String, find: @MainActor (String) async -> Response) async {
        // A task cancelled before it began belongs to an earlier query; the task that replaced it shows this one.
        guard !Task.isCancelled else { return }
        let job = UUID()
        running = job
        defer { if running == job { running = nil } }
        if queryForHits != query { hits = nil; queryForHits = query }
        guard !query.isEmpty else { hits = nil; return }
        repeat {
            // Typing, and a burst of changes, settle before each search.
            try? await Task.sleep(for: settle)
            guard !Task.isCancelled, running == job else { return }
            // This search reads the library as it is now, so only a later change asks for another.
            changed = false
            let found = await find(query)
            guard !Task.isCancelled, running == job else { return }
            pageSearchFailed = found.pageSearchFailed
            hits = found.hits
        } while changed
    }

    /// The library, or the text read from it, changed.
    func libraryChanged() {
        if running != nil { changed = true }
        else if !queryForHits.isEmpty { refresh += 1 }
    }
}
