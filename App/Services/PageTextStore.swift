import Foundation
import SQLite3
import CryptoKit
import Darwin
import SheafCore

/// The page store, search cache and Find use the same lowercase digest of the original bytes.
enum PageTextDigest {
    private static let digits = Array("0123456789abcdef".utf8)

    static func hex(_ data: Data) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(SHA256.Digest.byteCount * 2)
        for byte in SHA256.hash(data: data) {
            bytes.append(digits[Int(byte >> 4)])
            bytes.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Copies share the same descriptor, so the last reader/job/export releases ownership.
struct PageTextSnapshot: Sendable {
    fileprivate let record: PageTextRevision
    fileprivate let ownership: PageTextOwnership
    var databaseURL: URL { record.databaseURL }
    var generation: String { record.generation }
    var revision: String { record.revision }
    var count: Int { record.count }
    var textBytes: Int { record.textBytes }
    var hasReadableText: Bool { record.hasReadableText }

    fileprivate init(_ record: PageTextRevision, ownership: PageTextOwnership) {
        precondition(record.databaseURL == ownership.databaseURL)
        self.record = record; self.ownership = ownership
    }
}

fileprivate struct PageTextRevision: Sendable {
    let databaseURL: URL
    let generation: String
    let revision: String
    let count: Int
    let textBytes: Int
    let hasReadableText: Bool
}

/// A permanent lock inode fences new snapshots against collection, including other processes.
/// Acquisition never blocks an actor: a collector may be awaiting durable MainActor roots.
fileprivate final class PageTextOwnership: Sendable {
    let databaseURL: URL
    private let descriptor: Int32
    private init(databaseURL: URL, descriptor: Int32) {
        self.databaseURL = databaseURL; self.descriptor = descriptor
    }
    deinit { Darwin.close(descriptor) }

    static func acquireShared(_ url: URL) async throws -> PageTextOwnership {
        while true {
            try Task.checkCancellation()
            if let lease = try acquire(url, mode: LOCK_SH) {
                try Task.checkCancellation()
                return lease
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    static func acquireExclusive(_ url: URL) throws -> PageTextOwnership? {
        try Task.checkCancellation()
        return try acquire(url, mode: LOCK_EX)
    }
    private static func acquire(_ url: URL, mode: Int32) throws -> PageTextOwnership? {
        let descriptor = Darwin.open(url.path + ".readers", O_RDWR | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC,
                                     S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw PageTextError.unavailable }
        var transferred = false
        defer { if !transferred { Darwin.close(descriptor) } }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw PageTextError.unavailable }
        guard flock(descriptor, mode | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR { return nil }
            throw PageTextError.unavailable
        }
        try Task.checkCancellation()
        transferred = true
        return PageTextOwnership(databaseURL: url, descriptor: descriptor)
    }
}

struct PageTextRetirement: Sendable {
    let busy: Bool
    let revisions: Int
    let mappings: Int
    let bodies: Int
    static let deferred = Self(busy: true, revisions: 0, mappings: 0, bodies: 0)
}
enum PageTextRetirementBoundary: String, Sendable { case beforeCommit, afterCommit }

/// Immutable revisions expose committed prefixes. Old binaries keep their separate v1
/// file; only the version-isolated database participates in the ownership protocol.
actor PageTextStore {
    private let database: PageTextDatabase
    private let legacy: PageTextDatabase
    init(url: URL) {
        database = PageTextDatabase(url: url.deletingPathExtension().appendingPathExtension("leased-v2.sqlite"), reportsDamage: true)
        legacy = PageTextDatabase(url: url, readOnly: true, reportsDamage: false)
    }

    func snapshot(revision: String, checkpoint: @Sendable () -> Void = {}) async throws -> PageTextSnapshot? {
        let ownership = try await PageTextOwnership.acquireShared(database.url)
        let result = try lookup(revision, ownership: ownership)
        checkpoint()
        return result
    }

    private func lookup(_ revision: String, ownership: PageTextOwnership) throws -> PageTextSnapshot? {
        if let existing = try database.snapshot(revision) { return PageTextSnapshot(existing, ownership: ownership) }
        var info = stat()
        if lstat(legacy.url.path, &info) != 0 {
            guard errno == ENOENT else { throw PageTextError.unavailable }
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw PageTextError.unavailable }
        // Unreadable/unsupported legacy storage fails closed, preserving partial checkpoints.
        guard let source = try legacy.snapshot(revision) else { return nil }
        var copied = try database.fork(nil)
        for start in stride(from: 1, through: source.count, by: 20) {
            try Task.checkCancellation()
            copied = try autoreleasepool {
                let pages = try (start...min(start + 19, source.count)).map { try legacy.page(generation: source.generation, number: $0).page }
                return try database.append(pages, to: copied)
            }
        }
        guard copied.count == source.count, copied.textBytes == source.textBytes,
              copied.hasReadableText == source.hasReadableText else { throw PageTextError.invalidCheckpoint }
        // Only the complete copy receives the durable identity. Interrupted temporary
        // revisions remain unreachable and are eligible for a later idle collection.
        let installed = try database.install(copied, as: revision)
        return PageTextSnapshot(installed, ownership: ownership)
    }

    func migrate(revision: String, encodedPages: Data,
                 beforeCreate: @Sendable () async throws -> Void = {}) async throws -> PageTextSnapshot {
        let ownership = try await PageTextOwnership.acquireShared(database.url)
        if let existing = try lookup(revision, ownership: ownership) { return existing }
        try await beforeCreate()
        let result = try autoreleasepool {
            let pages = encodedPages.isEmpty ? [] : try JSONDecoder().decode([ExtractedPage].self, from: encodedPages)
            return try database.create(revision: revision, pages: pages)
        }
        return PageTextSnapshot(result, ownership: ownership)
    }

    func begin(from source: PageTextSnapshot?) async throws -> PageTextSnapshot {
        let ownership: PageTextOwnership
        if let source {
            guard source.databaseURL == database.url else { throw PageTextError.invalidCheckpoint }
            ownership = source.ownership
        } else { ownership = try await PageTextOwnership.acquireShared(database.url) }
        return PageTextSnapshot(try database.fork(source?.record), ownership: ownership)
    }

    func append(_ pages: [ExtractedPage], to checkpoint: PageTextSnapshot) throws -> PageTextSnapshot {
        guard checkpoint.databaseURL == database.url else { throw PageTextError.invalidCheckpoint }
        return PageTextSnapshot(try database.append(pages, to: checkpoint.record), ownership: checkpoint.ownership)
    }

    struct ReceivedIndex: Sendable {
        let metadata: DerivedIndex
        let snapshot: PageTextSnapshot
        let legacyPages: Data
    }

    func importChunkedIndex(_ url: URL) async throws -> ReceivedIndex {
        let ownership = try await PageTextOwnership.acquireShared(database.url)
        let reader = try ChunkedIndexReader(url)
        var record = try database.fork(nil)
        for offset in reader.manifest.pages.indices {
            record = try autoreleasepool { try database.append([reader.page(offset + 1)], to: record) }
        }
        let snapshot = PageTextSnapshot(record, ownership: ownership)
        var metadata = reader.manifest.metadata
        if let insights = reader.manifest.insights, insights.version == DocumentInsights.currentVersion {
            let pages = try PageTextReader(snapshot)
            try pages.validate(insights, originalSHA256: metadata.originalSHA256)
            metadata.insights = insights
        }
        return .init(metadata: metadata, snapshot: snapshot, legacyPages: try encodedPages(snapshot))
    }

    func encodedPages(_ snapshot: PageTextSnapshot) throws -> Data {
        let reader = try PageTextReader(snapshot)
        var data = Data("[".utf8)
        for number in 1...max(1, snapshot.count) where number <= snapshot.count {
            try Task.checkCancellation()
            try autoreleasepool {
                if number > 1 { data.append(UInt8(ascii: ",")) }
                data.append(try JSONEncoder().encode(reader.page(number)))
            }
        }
        data.append(UInt8(ascii: "]"))
        return data
    }

    func retireUnreachable(retaining durableRoots: @Sendable () async throws -> Set<String>,
                           checkpoint: @Sendable (PageTextRetirementBoundary) throws -> Void = { _ in }) async throws -> PageTextRetirement {
        guard let ownership = try PageTextOwnership.acquireExclusive(database.url) else { return .deferred }
        defer { withExtendedLifetime(ownership) {} }
        let roots = try await durableRoots()
        try Task.checkCancellation()
        return try database.retire(retaining: roots, checkpoint: checkpoint)
    }

    /// Sets a damaged store aside, so the next use starts a fresh one and PDFs can be read again.
    /// Nothing is deleted: the file is renamed, with its `-wal` and `-shm` files, to the one kept
    /// name `….leased-v2.damaged.sqlite` beside it, where only a damaged store kept earlier is
    /// replaced. The lock files stay where they are. The text is worked out again from the PDFs.
    ///
    /// The exclusive lock is held, as in `retireUnreachable`, so no saved text is in use here or
    /// in another process and none is opened meanwhile. Returns false, with nothing changed, while
    /// some is. Under the lock SQLite is asked again through a connection of its own, and the file
    /// is moved only if it is still found damaged: a store that was already replaced, or one that
    /// only could not be opened, stays where it is with all its text. Returns true once the store
    /// can be tried again, and throws `unavailable`, with the store where it was, when it could
    /// not be checked or moved.
    func setAsideDamaged() throws -> Bool {
        guard let ownership = try PageTextOwnership.acquireExclusive(database.url) else { return false }
        defer { withExtendedLifetime(ownership) {} }
        database.close()
        guard try PageTextDatabase.isDamaged(database.url) else { return true }
        let store = database.url.path
        let aside = database.url.deletingPathExtension().appendingPathExtension("damaged.sqlite").path
        // The store's own file goes first: once it has the kept name, the next open starts a fresh
        // store, and SQLite uses nothing of a `-wal` or `-shm` file it finds beside a store with
        // no pages, so one that could not follow does no harm.
        guard Darwin.rename(store, aside) == 0 else { throw PageTextError.unavailable }
        for suffix in ["-wal", "-shm"] {
            // When the damaged store has no such file, one kept with an earlier damaged store is not its own.
            if Darwin.rename(store + suffix, aside + suffix) != 0 { Darwin.unlink(aside + suffix) }
        }
        return true
    }
}

/// A connection is confined to its worker for one read operation; no live model
/// or SQLite pointer crosses an actor boundary.
final class PageTextReader {
    let snapshot: PageTextSnapshot
    private let database: PageTextDatabase
    init(_ snapshot: PageTextSnapshot) throws {
        self.snapshot = snapshot
        // A snapshot is always of the leased store, never of the legacy file.
        database = PageTextDatabase(url: snapshot.databaseURL, readOnly: true, reportsDamage: true)
        guard let known = try database.snapshot(snapshot.revision), known.generation == snapshot.generation,
              known.count == snapshot.count, known.textBytes == snapshot.textBytes else { throw PageTextError.invalidCheckpoint }
    }
    func page(_ number: Int) throws -> ExtractedPage {
        guard number > 0, number <= snapshot.count else { throw PageTextError.invalidCheckpoint }
        return try database.page(generation: snapshot.generation, number: number).page
    }
    func validate(_ insights: DocumentInsights, originalSHA256: String) throws {
        // Adjacent quotes can share one verified page from this immutable snapshot.
        // Drop it before reading another page, and never keep it across validations.
        var last: ExtractedPage?
        try insights.validate(originalSHA256: originalSHA256, totalPages: snapshot.count) { number in
            try Task.checkCancellation()
            if let last, last.number == number { return last.text }
            last = nil
            let loaded = try page(number)
            last = loaded
            return loaded.text
        }
    }
    func verifiedPage(_ number: Int) throws -> (page: ExtractedPage, digest: String?) {
        guard number > 0, number <= snapshot.count else { throw PageTextError.invalidCheckpoint }
        return try database.page(generation: snapshot.generation, number: number, includingDigest: true)
    }
    func window(startingAt: Int, count: Int = 20) throws -> [ExtractedPage] {
        let start = min(max(0, startingAt), snapshot.count)
        let end = min(snapshot.count, start + min(20, max(1, count)))
        return try (start..<end).map { try page($0 + 1) }
    }
}

private final class PageTextDatabase {
    let url: URL
    private let readOnly: Bool
    /// Whether a file that SQLite calls malformed, or no database, is reported as `damaged`, the
    /// one error that lets a store be set aside and started again. True for the leased store,
    /// whose text is worked out again from the PDFs. False for the legacy file, which keeps the
    /// errors it always had, so a legacy file that cannot be read is never replaced.
    private let reportsDamage: Bool
    private var connection: OpaquePointer?
    private var pageQuery: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    init(url: URL, readOnly: Bool = false, reportsDamage: Bool) {
        self.url = url; self.readOnly = readOnly; self.reportsDamage = reportsDamage
    }
    deinit { close() }

    /// Release the prepared lookup before closing its connection. The next use opens
    /// whatever file is at `url` by then.
    func close() {
        if let pageQuery { sqlite3_finalize(pageQuery) }
        pageQuery = nil
        if let connection { sqlite3_close(connection) }
        connection = nil
    }

    private static func saysDamaged(_ code: Int32) -> Bool {
        [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF)
    }

    /// The error for a call SQLite refused with `code`: `damaged` when SQLite says the file itself
    /// is malformed or no database and this is the leased store, and otherwise what it always was.
    private func failure(_ code: Int32, otherwise: PageTextError = .unavailable) -> PageTextError {
        reportsDamage && Self.saysDamaged(code) ? .damaged : otherwise
    }

    /// Whether SQLite finds the file at `url` damaged: it is no database, or its pages do not fit
    /// together. Asked through a connection of its own that only reads. A missing or empty file is
    /// not damaged, and one that cannot be opened or checked throws `unavailable`.
    static func isDamaged(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard errno == ENOENT else { throw PageTextError.unavailable }
            return false
        }
        guard info.st_mode & S_IFMT == S_IFREG, let path = LocalSQLiteFiles(url)?.checkedPath else {
            throw PageTextError.unavailable
        }
        var connection: OpaquePointer?, check: OpaquePointer?
        defer { sqlite3_finalize(check); sqlite3_close(connection) }
        var code = sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW, nil)
        if code == SQLITE_OK { code = sqlite3_exec(connection, "PRAGMA busy_timeout=3000", nil, nil, nil) }
        if code == SQLITE_OK { code = sqlite3_prepare_v2(connection, "PRAGMA integrity_check(1)", -1, &check, nil) }
        if code == SQLITE_OK { code = sqlite3_step(check) }
        // A sound file answers with the one row "ok"; any other row describes what is wrong with it.
        if code == SQLITE_ROW { return sqlite3_column_text(check, 0).map { String(cString: $0) } != "ok" }
        guard saysDamaged(code) else { throw PageTextError.unavailable }
        return true
    }

    private func open() throws -> OpaquePointer {
        if let connection { return connection }
        // Two stores can overlap briefly during library switching. Serialize
        // first-open schema setup; SQLite's busy handler does not retry every
        // journal-mode transition made by concurrent fresh connections.
        var setupLock: Int32 = -1
        if !readOnly {
            setupLock = Darwin.open(url.path + ".initializing", O_RDWR | O_CREAT | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard setupLock >= 0 else { throw PageTextError.unavailable }
            guard flock(setupLock, LOCK_EX) == 0 else { Darwin.close(setupLock); throw PageTextError.unavailable }
        }
        defer { if setupLock >= 0 { Darwin.close(setupLock) } }
        guard let path = LocalSQLiteFiles(url)?.checkedPath else { throw PageTextError.unavailable }
        var pointer: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let opened = sqlite3_open_v2(path, &pointer, flags | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW, nil)
        guard opened == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw failure(opened)
        }
        connection = pointer
        do {
            try execute("PRAGMA busy_timeout=3000")
            try execute("PRAGMA cache_size=-2048")
            let version = try statement("PRAGMA user_version")
            let status = sqlite3_step(version)
            let current = status == SQLITE_ROW ? sqlite3_column_int(version, 0) : -1
            sqlite3_finalize(version)
            guard status == SQLITE_ROW else { throw failure(status, otherwise: .unsupportedVersion) }
            guard current == 1 || (!readOnly && current == 0) else { throw PageTextError.unsupportedVersion }
            if !readOnly { try execute("PRAGMA synchronous=FULL") }
            if current == 0 {
                try execute("PRAGMA journal_mode=WAL")
                try execute("CREATE TABLE IF NOT EXISTS revisions (revision TEXT PRIMARY KEY, generation TEXT NOT NULL, count INTEGER NOT NULL, bytes INTEGER NOT NULL, readable INTEGER NOT NULL)")
                try execute("CREATE TABLE IF NOT EXISTS bodies (digest TEXT PRIMARY KEY, body BLOB NOT NULL) WITHOUT ROWID")
                try execute("CREATE TABLE IF NOT EXISTS pages (generation TEXT NOT NULL, number INTEGER NOT NULL, digest TEXT NOT NULL, PRIMARY KEY(generation, number)) WITHOUT ROWID")
                try execute("PRAGMA user_version=1")
            }
            if !readOnly { try execute("CREATE INDEX IF NOT EXISTS revisions_generation ON revisions(generation,count)") }
        } catch { sqlite3_close(pointer); connection = nil; throw error }
        return pointer
    }
    private func execute(_ sql: String) throws {
        let code = sqlite3_exec(try open(), sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw failure(code) }
    }
    private func statement(_ sql: String, _ values: [String] = []) throws -> OpaquePointer {
        var result: OpaquePointer?
        let code = sqlite3_prepare_v2(try open(), sql, -1, &result, nil)
        guard code == SQLITE_OK, let result else { throw failure(code) }
        for (offset, value) in values.enumerated() {
            guard sqlite3_bind_text(result, Int32(offset + 1), value, Int32(value.utf8.count), transient) == SQLITE_OK else {
                sqlite3_finalize(result); throw PageTextError.unavailable
            }
        }
        return result
    }
    private func run(_ sql: String, _ values: [String] = []) throws {
        let query = try statement(sql, values); defer { sqlite3_finalize(query) }
        let code = sqlite3_step(query)
        guard code == SQLITE_DONE else { throw failure(code) }
    }
    private func text(_ query: OpaquePointer, _ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(query, column) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(query, column))), as: UTF8.self)
    }
    func snapshot(_ revision: String) throws -> PageTextRevision? {
        // A generation may have grown past this revision. Check its last promised page
        // by key, leaving verification of individual pages to the reader.
        let query = try statement("""
            SELECT generation,count,bytes,readable,
                   r.count=0 OR EXISTS (SELECT 1 FROM pages p WHERE p.generation=r.generation AND p.number=r.count)
            FROM revisions r WHERE revision=?
            """, [revision])
        defer { sqlite3_finalize(query) }
        let status = sqlite3_step(query)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw failure(status) }
        // SQLite converts fractions and nonnumeric text to integers on request. Check
        // the stored types first. The search index reads page numbers as signed Int32.
        guard sqlite3_column_type(query, 1) == SQLITE_INTEGER, sqlite3_column_type(query, 2) == SQLITE_INTEGER,
              sqlite3_column_type(query, 3) == SQLITE_INTEGER else { throw PageTextError.invalidCheckpoint }
        let generation = text(query, 0), count = Int(sqlite3_column_int64(query, 1))
        let bytes = Int(sqlite3_column_int64(query, 2)), readable = sqlite3_column_int64(query, 3)
        guard UUID(uuidString: generation) != nil, (0...Int(Int32.max)).contains(count),
              (0...DerivedIndex.maximumTextBytes).contains(bytes), (0...1).contains(readable),
              count > 0 || bytes == 0, bytes > 0 || readable == 0,
              sqlite3_column_int(query, 4) != 0 else { throw PageTextError.invalidCheckpoint }
        return .init(databaseURL: url, generation: generation, revision: revision, count: count,
                     textBytes: bytes, hasReadableText: readable == 1)
    }
    func page(generation: String, number: Int, includingDigest: Bool = false) throws -> (page: ExtractedPage, digest: String?) {
        try Task.checkCancellation()
        let query: OpaquePointer
        if let pageQuery {
            query = pageQuery
        } else {
            query = try statement("""
                SELECT bodies.body,pages.digest FROM pages JOIN bodies ON bodies.digest=pages.digest
                WHERE generation=? AND number=?
                """)
            pageQuery = query
        }
        // Reuse the compiled query, never the row or its read transaction.
        defer { sqlite3_reset(query); sqlite3_clear_bindings(query) }
        guard sqlite3_bind_text(query, 1, generation, Int32(generation.utf8.count), transient) == SQLITE_OK,
              sqlite3_bind_int64(query, 2, Int64(number)) == SQLITE_OK else { throw PageTextError.unavailable }
        let status = sqlite3_step(query)
        guard status == SQLITE_ROW else { throw failure(status, otherwise: .invalidCheckpoint) }
        let size = Int(sqlite3_column_bytes(query, 0))
        guard size <= DerivedIndex.maximumTextBytes else { throw PageTextError.invalidCheckpoint }
        let data = sqlite3_column_blob(query, 0).map { Data(bytes: $0, count: size) } ?? Data()
        let digest = PageTextDigest.hex(data)
        guard digest == text(query, 1), let body = String(data: data, encoding: .utf8) else {
            throw PageTextError.invalidCheckpoint
        }
        // Only reuse the verified digest when decoding preserved the exact UTF-8 bytes.
        let identical = includingDigest && body.utf8.withContiguousStorageIfAvailable { buffer in
            guard buffer.count == data.count else { return false }
            if buffer.isEmpty { return true }
            return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                guard let source = bytes.baseAddress, let decoded = buffer.baseAddress else { return false }
                return memcmp(source, decoded, buffer.count) == 0
            }
        } == true
        return (ExtractedPage(number: number, text: body), identical ? digest : nil)
    }
    private func record(_ snapshot: PageTextRevision) throws {
        try run("INSERT INTO revisions(revision,generation,count,bytes,readable) VALUES(?,?,?,?,?)",
            [snapshot.revision, snapshot.generation, String(snapshot.count), String(snapshot.textBytes), snapshot.hasReadableText ? "1" : "0"])
    }
    func install(_ source: PageTextRevision, as revision: String) throws -> PageTextRevision {
        try execute("BEGIN IMMEDIATE")
        do {
            if let existing = try snapshot(revision) {
                guard existing.count == source.count, existing.textBytes == source.textBytes,
                      existing.hasReadableText == source.hasReadableText else { throw PageTextError.invalidCheckpoint }
                try execute("COMMIT")
                return existing
            }
            let result = PageTextRevision(databaseURL: url, generation: source.generation, revision: revision,
                count: source.count, textBytes: source.textBytes, hasReadableText: source.hasReadableText)
            try record(result); try Task.checkCancellation(); try execute("COMMIT")
            return result
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func retire(retaining roots: Set<String>, checkpoint: @Sendable (PageTextRetirementBoundary) throws -> Void) throws -> PageTextRetirement {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("CREATE TEMP TABLE IF NOT EXISTS retained_revisions (revision TEXT PRIMARY KEY) WITHOUT ROWID")
            try execute("DELETE FROM retained_revisions")
            for revision in roots {
                try Task.checkCancellation()
                try run("INSERT INTO retained_revisions VALUES(?)", [revision])
            }
            try execute("DELETE FROM revisions WHERE revision NOT IN (SELECT revision FROM retained_revisions)")
            let revisions = Int(sqlite3_changes(try open()))
            try Task.checkCancellation()
            try execute("DELETE FROM pages WHERE NOT EXISTS (SELECT 1 FROM revisions WHERE revisions.generation=pages.generation AND pages.number<=revisions.count)")
            let mappings = Int(sqlite3_changes(try open()))
            try Task.checkCancellation()
            try execute("DELETE FROM bodies WHERE digest NOT IN (SELECT digest FROM pages)")
            let bodies = Int(sqlite3_changes(try open()))
            try Task.checkCancellation()
            try checkpoint(.beforeCommit)
            try execute("COMMIT")
            try checkpoint(.afterCommit)
            return .init(busy: false, revisions: revisions, mappings: mappings, bodies: bodies)
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func create(revision: String, pages: [ExtractedPage]) throws -> PageTextRevision {
        let empty = PageTextRevision(databaseURL: url, generation: UUID().uuidString, revision: UUID().uuidString, count: 0, textBytes: 0, hasReadableText: false)
        return try append(pages, to: empty, revision: revision, reusingExistingRevision: true)
    }
    func fork(_ source: PageTextRevision?) throws -> PageTextRevision {
        try Task.checkCancellation()
        let result = PageTextRevision(databaseURL: url, generation: UUID().uuidString, revision: UUID().uuidString,
            count: source?.count ?? 0, textBytes: source?.textBytes ?? 0, hasReadableText: source?.hasReadableText ?? false)
        try execute("BEGIN IMMEDIATE")
        do {
            if let source {
                guard source.databaseURL == url, let known = try snapshot(source.revision), known.generation == source.generation, known.count == source.count, known.textBytes == source.textBytes else { throw PageTextError.invalidCheckpoint }
                // The primary key permits one row per page. Require a body for every
                // integer page in this prefix before resuming past it.
                try run("""
                    INSERT INTO pages(generation,number,digest)
                    SELECT ?,p.number,p.digest FROM pages AS p JOIN bodies AS b ON b.digest=p.digest
                    WHERE p.generation=? AND p.number BETWEEN 1 AND ? AND typeof(p.number)='integer'
                    """, [result.generation, source.generation, String(source.count)])
                guard sqlite3_changes64(try open()) == source.count else { throw PageTextError.invalidCheckpoint }
            }
            try record(result); try Task.checkCancellation(); try execute("COMMIT")
            return result
        } catch { try? execute("ROLLBACK"); throw error }
    }
    private func insert(_ pages: [ExtractedPage], after source: PageTextRevision) throws -> (bytes: Int, readable: Bool) {
        var bytes = source.textBytes
        var readable = source.hasReadableText
        guard !pages.isEmpty else { return (bytes, readable) }

        // A full reread can restore a damaged body shared by several pages.
        // Leave healthy duplicates untouched, including empty pages.
        let body = try statement("""
            INSERT INTO bodies(digest,body) VALUES(?,?)
            ON CONFLICT(digest) DO UPDATE SET body=excluded.body
            WHERE bodies.body IS NOT excluded.body
            """)
        defer { sqlite3_finalize(body) }
        let mapping = try statement("INSERT INTO pages(generation,number,digest) VALUES(?,?,?)", [source.generation])
        defer { sqlite3_finalize(mapping) }

        for (offset, page) in pages.enumerated() {
            try Task.checkCancellation()
            guard page.number == source.count + offset + 1 else { throw PageTextError.invalidCheckpoint }
            bytes += page.text.utf8.count
            guard bytes <= DerivedIndex.maximumTextBytes else { throw PageTextError.invalidCheckpoint }
            readable = readable || !page.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let data = Data(page.text.utf8)
            let digest = PageTextDigest.hex(data)
            let length = Int32(digest.utf8.count)
            let bound = data.isEmpty ? sqlite3_bind_zeroblob(body, 2, 0) : data.withUnsafeBytes {
                sqlite3_bind_blob(body, 2, $0.baseAddress, Int32($0.count), transient)
            }
            guard bound == SQLITE_OK,
                  sqlite3_bind_text(body, 1, digest, length, transient) == SQLITE_OK,
                  sqlite3_bind_int64(mapping, 2, Int64(page.number)) == SQLITE_OK,
                  sqlite3_bind_text(mapping, 3, digest, length, transient) == SQLITE_OK else {
                throw PageTextError.unavailable
            }
            let stored = sqlite3_step(body)
            guard stored == SQLITE_DONE else { throw failure(stored) }
            sqlite3_reset(body)
            sqlite3_clear_bindings(body)
            let mapped = sqlite3_step(mapping)
            guard mapped == SQLITE_DONE else { throw failure(mapped) }
            sqlite3_reset(mapping) // The generation stays bound for the entire batch.
        }
        return (bytes, readable)
    }

    func append(_ pages: [ExtractedPage], to source: PageTextRevision, revision: String = UUID().uuidString,
                reusingExistingRevision: Bool = false) throws -> PageTextRevision {
        try Task.checkCancellation()
        try execute("BEGIN IMMEDIATE")
        do {
            // Independent stores can both miss the first lookup while reopening a
            // library. Recheck after acquiring the write lock, before inserting
            // any pages, so both callers select the same immutable migration.
            if reusingExistingRevision, let existing = try snapshot(revision) {
                try Task.checkCancellation(); try execute("COMMIT")
                return existing
            }
            let (bytes, readable) = try insert(pages, after: source)
            let result = PageTextRevision(databaseURL: url, generation: source.generation, revision: revision,
                count: source.count + pages.count, textBytes: bytes, hasReadableText: readable)
            try record(result); try Task.checkCancellation(); try execute("COMMIT")
            return result
        } catch { try? execute("ROLLBACK"); throw error }
    }
}

enum PageTextError: LocalizedError {
    case unavailable, invalidCheckpoint, unsupportedVersion, superseded
    /// SQLite found the leased store itself malformed, or no database. That does not mend, so the
    /// store is set aside and started again. Every other failure to use the storage stays
    /// `unavailable`: it may be usable again later, with all its text.
    case damaged
    var errorDescription: String? {
        switch self {
        case .unavailable: "Sheaf couldn't read or save the text it keeps for search. The file in your folder is unchanged."
        case .damaged: "The text Sheaf keeps for search is damaged. The files in your folder are unchanged."
        case .invalidCheckpoint: "The text Sheaf saved for this PDF is damaged. Choose Read this PDF again to read it from the first page."
        case .unsupportedVersion: "This text store needs a newer version of Sheaf."
        case .superseded: "Newer text replaced this reading snapshot."
        }
    }
}
