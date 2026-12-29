import Foundation
import SQLite3
import CryptoKit
import SheafCore

/// Disposable, device-local text cache. Only immutable page snapshots cross this actor boundary.
/// Trigrams preserve Gather's substring/phrase matching, rather than silently changing it to word matching.
actor PersistentSearchIndex {
    private final class Connection {
        let handle: OpaquePointer
        init(_ handle: OpaquePointer) { self.handle = handle }
        deinit { sqlite3_close(handle) }
    }
    private let url: URL
    /// Where an earlier version kept the cache. Its files are deleted when the cache is opened.
    private let legacyURL: URL?
    private var connection: Connection?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `url` is the cache's file, alone in a folder of its own: that folder is excluded from
    /// backups when the cache is opened. See `prepareFolder()`.
    init(url: URL, legacyURL: URL? = nil) {
        self.url = url
        self.legacyURL = legacyURL
    }

    func releaseMemory() {
        if let connection { sqlite3_db_release_memory(connection.handle) }
    }

    /// Makes the cache's folder if it is missing and marks it as excluded from backups. The cache
    /// holds every page's text twice and can be filled again from the saved page text at any time,
    /// so it is kept out of iCloud and Finder backups and Time Machine. The mark is on the folder,
    /// not the files, so the `-wal` and `-shm` files SQLite keeps beside the cache and the files
    /// `rebuild()` makes are left out too. It is set each time the cache is opened, so a folder
    /// made again, or one that lost the mark, gets it back. The files an earlier version left at
    /// `legacyURL`, beside the library, are deleted. None of this stops the cache from opening:
    /// a folder that cannot be made fails the open itself, and one that cannot be marked is
    /// backed up, as the cache was before.
    private func prepareFolder() {
        let manager = FileManager.default
        var folder = url.deletingLastPathComponent()
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        guard let legacyURL else { return }
        for suffix in ["", "-wal", "-shm"] {
            let file = URL(fileURLWithPath: legacyURL.path + suffix)
            if manager.fileExists(atPath: file.path) { try? manager.removeItem(at: file) }
        }
    }

    private func database() throws -> OpaquePointer {
        if let connection { return connection.handle }
        prepareFolder()
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw SearchIndexError.unavailable
        }
        connection = Connection(pointer)
        do {
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA cache_size=-4096")
            try execute("PRAGMA busy_timeout=3000")
            let version = try statement("PRAGMA user_version")
            let current = sqlite3_step(version) == SQLITE_ROW ? sqlite3_column_int(version, 0) : -1
            sqlite3_finalize(version)
            if current != 7 {
                try execute("DROP TABLE IF EXISTS pages")
                try execute("DROP TABLE IF EXISTS page_keys")
                try execute("DROP TABLE IF EXISTS documents")
            }
            try execute("CREATE TABLE IF NOT EXISTS documents (id TEXT PRIMARY KEY, revision TEXT NOT NULL)")
            try execute("CREATE TABLE IF NOT EXISTS page_keys (document TEXT NOT NULL, number INTEGER NOT NULL, digest TEXT NOT NULL, rowid INTEGER PRIMARY KEY)")
            // The ordered index also serves lookups by document alone. Upgrade
            // in place so previously indexed pages stay searchable.
            try execute("CREATE INDEX IF NOT EXISTS page_document_order ON page_keys(document,number)")
            try execute("DROP INDEX IF EXISTS page_documents")
            try execute("CREATE VIRTUAL TABLE IF NOT EXISTS pages USING fts5(body, document UNINDEXED, number UNINDEXED, original UNINDEXED, tokenize='trigram')")
            try execute("PRAGMA user_version=7")
        } catch { connection = nil; throw error }
        return pointer
    }

    private func execute(_ sql: String) throws {
        let db = try database()
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw failure(code) }
    }

    /// The error for a call SQLite refused with `code`: `damaged` when SQLite says the cache's file
    /// is malformed or no database, which no later attempt mends, and `unavailable` otherwise.
    private func failure(_ code: Int32) -> SearchIndexError {
        [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) ? .damaged : .unavailable
    }

    private func statement(_ sql: String, values: [String] = []) throws -> OpaquePointer {
        let db = try database()
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw failure(code) }
        for (offset, value) in values.enumerated() {
            guard sqlite3_bind_text(statement, Int32(offset + 1), value, Int32(value.utf8.count), transient) == SQLITE_OK else {
                sqlite3_finalize(statement); throw SearchIndexError.unavailable
            }
        }
        return statement
    }
    private func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(statement, column) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
    }
    private func run(_ sql: String, _ values: [String]) throws {
        let statement = try statement(sql, values: values)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE else { throw failure(code) }
    }

    func revisions() throws -> [UUID: String] {
        let statement = try statement("SELECT id, revision FROM documents")
        defer { sqlite3_finalize(statement) }
        var result: [UUID: String] = [:]
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            if let id = UUID(uuidString: text(statement, 0)) { result[id] = text(statement, 1) }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw failure(status) }
        return result
    }

    /// A missing entry in the live list is only a candidate. A failed read of
    /// the committed catalog must never be treated as an empty library.
    func prune(candidates: Set<UUID>, savedIDs: @Sendable () async throws -> Set<UUID>) async throws -> Set<UUID> {
        let forgotten = candidates.subtracting(try await savedIDs())
        try Task.checkCancellation()
        guard !forgotten.isEmpty else { return [] }
        try execute("BEGIN IMMEDIATE")
        do {
            for id in forgotten {
                try Task.checkCancellation()
                let values = [id.uuidString]
                // Use the indexed row IDs while the keys still exist. The document
                // column in the FTS table is unindexed.
                try run("DELETE FROM pages WHERE rowid IN (SELECT rowid FROM page_keys WHERE document=?)", values)
                try run("DELETE FROM page_keys WHERE document=?", values)
                try run("DELETE FROM documents WHERE id=?", values)
            }
            try Task.checkCancellation()
            try execute("COMMIT")
            return forgotten
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func update(id: UUID, revision: String, encodedPages: Data) throws {
        try autoreleasepool {
            let pages = encodedPages.isEmpty ? [] : try JSONDecoder().decode([ExtractedPage].self, from: encodedPages)
            try updatePages(id: id, revision: revision, count: pages.count) { pages[$0] }
        }
    }

    func update(id: UUID, snapshot: PageTextSnapshot) throws {
        let reader = try PageTextReader(snapshot)
        try updatePages(id: id, revision: snapshot.revision, count: snapshot.count) { try reader.page($0 + 1) }
    }

    private func updatePages(id: UUID, revision: String, count: Int, pageAt: (Int) throws -> ExtractedPage) throws {
        try Task.checkCancellation()
        try autoreleasepool {
            try execute("BEGIN IMMEDIATE")
            do {
                let existing = try statement("SELECT rowid,number,digest FROM page_keys WHERE document=?", values: [id.uuidString])
                defer { sqlite3_finalize(existing) }
                var rows: [Int: (row: Int64, digest: String)] = [:]
                var status = sqlite3_step(existing)
                while status == SQLITE_ROW {
                    rows[Int(sqlite3_column_int(existing, 1))] = (sqlite3_column_int64(existing, 0), text(existing, 2))
                    status = sqlite3_step(existing)
                }
                guard status == SQLITE_DONE else { throw failure(status) }
                let insert = try statement("INSERT INTO pages(body,document,number,original) VALUES(?,?,?,?)")
                defer { sqlite3_finalize(insert) }
                let db = try database()
                for offset in 0..<count {
                    try Task.checkCancellation()
                    try autoreleasepool {
                    let page = try pageAt(offset)
                    guard !page.text.isEmpty else { return }
                    let digest = SHA256.hash(data: Data(page.text.utf8)).map { String(format: "%02x", $0) }.joined()
                    if let old = rows.removeValue(forKey: page.number) {
                        if old.digest == digest { return }
                        try run("DELETE FROM pages WHERE rowid=?", [String(old.row)])
                        try run("DELETE FROM page_keys WHERE rowid=?", [String(old.row)])
                    }
                    sqlite3_reset(insert); sqlite3_clear_bindings(insert)
                    let values = [SearchEngine.normalize(page.text), id.uuidString, String(page.number), page.text]
                    for (offset, value) in values.enumerated() {
                        guard sqlite3_bind_text(insert, Int32(offset + 1), value, Int32(value.utf8.count), transient) == SQLITE_OK else { throw SearchIndexError.unavailable }
                    }
                    let inserted = sqlite3_step(insert)
                    guard inserted == SQLITE_DONE else { throw failure(inserted) }
                    try run("INSERT INTO page_keys(document,number,digest,rowid) VALUES(?,?,?,?)", [id.uuidString, String(page.number), digest, String(sqlite3_last_insert_rowid(db))])
                    }
                }
                for old in rows.values {
                    try run("DELETE FROM pages WHERE rowid=?", [String(old.row)])
                    try run("DELETE FROM page_keys WHERE rowid=?", [String(old.row)])
                }
                try run("INSERT OR REPLACE INTO documents(id,revision) VALUES(?,?)", [id.uuidString, revision])
                try Task.checkCancellation()
                try execute("COMMIT")
            } catch { try? execute("ROLLBACK"); throw error }
        }
    }

    private final class QueryProgress {
        let observe: @Sendable (Bool) -> Void
        init(_ observe: @escaping @Sendable (Bool) -> Void) { self.observe = observe }
    }

    func search(_ query: String, metadata: [SearchDocument], expectedRevisions: [UUID: String]? = nil,
                sqliteProgress: @escaping @Sendable (Bool) -> Void = { _ in }) throws -> [SearchHit] {
        try Task.checkCancellation()
        let parsed = SearchQuery(query)
        guard parsed.validationMessage == nil else { return [] }
        let terms = parsed.terms
        let metadata = metadata.filter { parsed.matchesMetadata($0) }
        guard !terms.isEmpty, !metadata.isEmpty else { return SearchEngine.search(query, in: metadata) }
        let db = try database()
        try execute("CREATE TEMP TABLE IF NOT EXISTS query_scope (document TEXT PRIMARY KEY) WITHOUT ROWID")
        try execute("DELETE FROM query_scope")
        defer { try? execute("DELETE FROM query_scope") }
        // A caller with revision-bound records must never search a previous PDF's pages
        // while extraction is paused or has failed for its replacement.
        let insert = try statement(expectedRevisions == nil
            ? "INSERT OR IGNORE INTO query_scope(document) VALUES(?)"
            : "INSERT OR IGNORE INTO query_scope(document) SELECT id FROM documents WHERE id=? AND revision=?")
        defer { sqlite3_finalize(insert) }
        for document in metadata {
            try Task.checkCancellation()
            sqlite3_reset(insert); sqlite3_clear_bindings(insert)
            let id = document.id.uuidString
            guard sqlite3_bind_text(insert, 1, id, Int32(id.utf8.count), transient) == SQLITE_OK else { throw SearchIndexError.unavailable }
            if let expectedRevisions {
                guard let revision = expectedRevisions[document.id] else { continue }
                guard sqlite3_bind_text(insert, 2, revision, Int32(revision.utf8.count), transient) == SQLITE_OK else {
                    throw SearchIndexError.unavailable
                }
            }
            try requireDone(sqlite3_step(insert))
        }
        // This actor method never suspends. Each invocation installs its own handler,
        // observing only the currently executing Swift task, and removes it before
        // another query/update can enter. A late cancellation cannot interrupt its successor.
        let progress = QueryProgress(sqliteProgress)
        sqlite3_progress_handler(db, 1_000, { pointer in
            guard let pointer else { return 0 }
            let progress = Unmanaged<QueryProgress>.fromOpaque(pointer).takeUnretainedValue()
            progress.observe(false)
            if Task.isCancelled { progress.observe(true); return 1 }
            return 0
        }, Unmanaged.passUnretained(progress).toOpaque())
        defer {
            sqlite3_progress_handler(db, 0, nil, nil)
            withExtendedLifetime(progress) { }
        }
        var matches: [UUID: [Int: String]] = [:]
        for term in Set(terms) {
            try Task.checkCancellation()
            if term.count < 3 {
                try shortMatches(term, into: &matches)
                continue
            }
            // Trigram candidates join the scope in SQL, before sorting and returning.
            let sql = "SELECT keys.document,keys.number,keys.rowid FROM pages JOIN page_keys AS keys ON keys.rowid=pages.rowid JOIN query_scope AS scope ON scope.document=keys.document WHERE pages MATCH ? ORDER BY keys.number,keys.rowid"
            let value = "\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            let statement = try statement(sql, values: [value])
            defer { sqlite3_finalize(statement) }
            var status = sqlite3_step(statement)
            guard status == SQLITE_ROW else { try requireDone(status); continue }
            // Keep large bodies out of the sort. Reuse this lookup for
            // every candidate needing a whole-letter check for the term.
            let original = try self.statement("SELECT original,body FROM pages WHERE rowid=?")
            defer { sqlite3_finalize(original) }
            var foundDocuments = Set<UUID>()
            while status == SQLITE_ROW {
                try Task.checkCancellation()
                // SQLite compares code points, so `instr` and `MATCH` also return a page where the
                // term's last letter carries one more vowel sign or tone mark, as Hindi and Thai
                // write them. `SearchEngine.search` compares whole letters and rejects that page,
                // so a document is found only by a page that passes the same check here; until
                // then its next row is tried.
                if let id = UUID(uuidString: text(statement, 0)), !foundDocuments.contains(id) {
                    let reset = sqlite3_reset(original)
                    guard reset == SQLITE_OK else { throw failure(reset) }
                    let bound = sqlite3_bind_int64(original, 1, sqlite3_column_int64(statement, 2))
                    guard bound == SQLITE_OK else { throw failure(bound) }
                    let originalStatus = sqlite3_step(original)
                    if originalStatus != SQLITE_ROW { try requireDone(originalStatus); throw SearchIndexError.unavailable }
                    if text(original, 1).contains(term) {
                        foundDocuments.insert(id)
                        matches[id, default: [:]][Int(sqlite3_column_int(statement, 1))] = text(original, 0)
                    }
                }
                status = sqlite3_step(statement)
            }
            try requireDone(status)
        }
        try Task.checkCancellation()
        let candidates = metadata.map { document in
            var result = document
            result.pages = (matches[document.id] ?? [:]).sorted { $0.key < $1.key }.map { .init(number: $0.key, text: $0.value) }
            return result
        }
        let results = SearchEngine.search(query, in: candidates)
        try Task.checkCancellation()
        return results
    }

    /// Short terms have no trigram. Seek each eligible PDF in page order
    /// and stop at its first whole-letter match. Limiting the SQL rows to
    /// one would let an earlier partial grapheme hide a later valid hit.
    private func shortMatches(_ term: String, into matches: inout [UUID: [Int: String]]) throws {
        let documents = try statement("SELECT document FROM query_scope")
        defer { sqlite3_finalize(documents) }
        let pages = try statement("""
            SELECT keys.number, pages.body, pages.original
            FROM page_keys AS keys CROSS JOIN pages ON pages.rowid = keys.rowid
            WHERE keys.document = ?2 AND instr(pages.body, ?1) > 0
            ORDER BY keys.number, keys.rowid
            """, values: [term])
        defer { sqlite3_finalize(pages) }

        while true {
            try Task.checkCancellation()
            let next = sqlite3_step(documents)
            guard next == SQLITE_ROW else { try requireDone(next); return }
            sqlite3_reset(pages)
            guard sqlite3_bind_value(pages, 2, sqlite3_column_value(documents, 0)) == SQLITE_OK else {
                throw SearchIndexError.unavailable
            }
            while true {
                let status = sqlite3_step(pages)
                guard status == SQLITE_ROW else { try requireDone(status); break }
                try Task.checkCancellation()
                guard text(pages, 1).contains(term) else { continue }
                if let id = UUID(uuidString: text(documents, 0)) {
                    matches[id, default: [:]][Int(sqlite3_column_int(pages, 0))] = text(pages, 2)
                }
                break
            }
        }
    }

    private func requireDone(_ status: Int32) throws {
        if status == SQLITE_INTERRUPT { throw CancellationError() }
        guard status == SQLITE_DONE else { throw failure(status) }
    }

    func rebuild() throws {
        connection = nil
        for suffix in ["", "-wal", "-shm"] {
            let file = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
        _ = try database()
    }
}

enum SearchIndexError: LocalizedError {
    case unavailable
    /// SQLite called the cache's file malformed, or no database. Trying again does not mend that;
    /// rebuilding the cache from the saved page text does. It is said in the same words.
    case damaged
    var errorDescription: String? { "Sheaf couldn't update its search cache. Your PDFs, notes, tags, and collections are unaffected." }
}
