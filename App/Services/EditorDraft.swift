import Foundation
import Observation
import SheafCore
import Darwin

struct EditorFields: Codable, Equatable, Sendable {
    var title = ""
    var text = ""
    var context = ""
    var tags = ""
    var collectionIDs: Set<UUID> = []
    var collection: CollectionDraftFields? = nil

    var metadata: MetadataEdit {
        MetadataEdit(title: title, context: context, tags: tags.components(separatedBy: ","), collectionIDs: collectionIDs)
    }

    mutating func copy(_ field: MetadataEdit.Field, from other: EditorFields) {
        switch field {
        case .title: title = other.title
        case .context: context = other.context
        case .tags: tags = other.tags
        case .collections: collectionIDs = other.collectionIDs
        }
    }
}

struct CollectionDraftFields: Codable, Equatable, Sendable {
    var rules: SmartCollectionRules?
    var terms: String
    var mergeTarget: UUID? = nil
}

struct EditorDraft: Codable, Sendable {
    let baseline: EditorFields
    let fields: EditorFields
}

/// Recoverable writing stays beside the local database, outside originals and sync.
/// A shared registry prevents concurrent windows from claiming the same draft.
actor EditorDraftStore {
    static let shared = EditorDraftStore()
    // This bounds encoded JSON, including escaping and the saved baseline. It is
    // not a text limit and never permits truncating a person's writing.
    static let maximumEncodedBytes = 64 * 1_024 * 1_024
    enum Access: Sendable, Equatable { case open, startFresh }
    private struct Version: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
    }
    private struct Lease {
        let file: URL
        let key: String
        // Only a successful read or write grants ownership of an existing file.
        var version: Version?
    }
    private var leases: [UUID: Lease] = [:]
    private var opening: [UUID: (directory: URL, key: String)] = [:]
    private let maximumBytes: Int
    private let accessWillBegin: @Sendable (Access) async -> Void
    private(set) var completedWrites = 0

    init(maximumBytes: Int = maximumEncodedBytes,
         accessWillBegin: @escaping @Sendable (Access) async -> Void = { _ in }) {
        self.maximumBytes = max(1, min(maximumBytes, Self.maximumEncodedBytes))
        self.accessWillBegin = accessWillBegin
    }

    func open(directory: URL, key: String, owner: UUID) async throws -> EditorDraft? {
        opening[owner] = (directory, key)
        defer { opening[owner] = nil }
        await accessWillBegin(.open)
        guard opening[owner] != nil else { throw CancellationError() }
        let file: URL
        if let existing = leases[owner] { file = existing.file }
        else {
            let directoryExists = try entryExists(directory)
            if directoryExists { try IntakeValidation.requireDirectory(directory) }
            let files = directoryExists
                ? try FileManager.default.contentsOfDirectory(at: directory,
                    includingPropertiesForKeys: [.contentModificationDateKey]) : []
            let claimed = Set(leases.values.map { entryIdentity($0.file) })
            let recoverable = files.filter {
                $0.lastPathComponent.hasPrefix(key + "-") && $0.pathExtension == "json" && !claimed.contains(entryIdentity($0))
            }.sorted {
                let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return left == right ? $0.lastPathComponent < $1.lastPathComponent : left > right
            }
            // Keys are app-owned constants/UUIDs, never titles or user paths.
            file = recoverable.first ?? directory.appendingPathComponent(key + "-" + UUID().uuidString + ".json")
            leases[owner] = Lease(file: file, key: key)
        }
        leases[owner]?.version = nil
        guard let directory = try openParent(of: file) else { return nil }
        defer { Darwin.close(directory) }
        let name = file.lastPathComponent
        guard let version = try Self.version(of: name, in: directory) else { return nil }
        let draft = try JSONDecoder().decode(EditorDraft.self,
            from: IntakeValidation.readData(file, maximumBytes: maximumBytes))
        guard try Self.version(of: name, in: directory) == version else { throw POSIXError(.ESTALE) }
        leases[owner]?.version = version
        return draft
    }

    /// Move only this owner's unreadable entry. A failed move keeps its lease;
    /// preserved entries are outside the directory scanned for draft recovery.
    func startFresh(owner: UUID) async throws {
        await accessWillBegin(.startFresh)
        guard let lease = leases[owner] else { throw CocoaError(.fileNoSuchFile) }
        let directory = lease.file.deletingLastPathComponent()
        try IntakeValidation.requireDirectory(directory)
        let preserved = directory.appendingPathComponent("Preserved", isDirectory: true)
        if try !entryExists(preserved) {
            try FileManager.default.createDirectory(at: preserved, withIntermediateDirectories: false)
        }
        try IntakeValidation.requireDirectory(preserved)
        let retained = preserved.appendingPathComponent(UUID().uuidString + "-" + lease.file.lastPathComponent)
        // Moving the entry within the same local directory tree is atomic and
        // preserves a rejected symlink or special file without following it.
        try FileManager.default.moveItem(at: lease.file, to: retained)
        let fresh = directory.appendingPathComponent(lease.key + "-" + UUID().uuidString + ".json")
        leases[owner] = Lease(file: fresh, key: lease.key)
    }

    private func openParent(of file: URL) throws -> Int32? {
        let fd = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 { return fd }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func version(of name: String, in directory: Int32) throws -> Version? {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        return Version(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                       seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    func save(_ draft: EditorDraft, owner: UUID) throws {
        guard let lease = leases[owner] else { throw CocoaError(.fileNoSuchFile) }
        let data = try JSONEncoder().encode(draft)
        guard data.count <= maximumBytes else { throw POSIXError(.EFBIG) }
        try FileManager.default.createDirectory(at: lease.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let directory = try openParent(of: lease.file) else { throw CocoaError(.fileNoSuchFile) }
        defer { Darwin.close(directory) }
        // Write beside the destination and check ownership just before the
        // atomic rename. A redirected path cannot change the open directory.
        let name = lease.file.lastPathComponent
        let pending = "." + UUID().uuidString + ".tmp"
        let fd = openat(directory, pending, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var installed = false
        defer { if !installed { unlinkat(directory, pending, 0) } }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard let version = try Self.version(of: pending, in: directory) else { throw POSIXError(.ENOENT) }
        let current = try Self.version(of: name, in: directory)
        guard current == nil || current == lease.version else { throw POSIXError(.ESTALE) }
        let flags: UInt32 = current == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(directory, pending, directory, name, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        installed = true
        leases[owner]?.version = version
        completedWrites += 1
    }

    func remove(owner: UUID) throws {
        guard let lease = leases[owner], let directory = try openParent(of: lease.file) else { return }
        defer { Darwin.close(directory) }
        let name = lease.file.lastPathComponent
        if let current = try Self.version(of: name, in: directory) {
            guard current == lease.version else { throw POSIXError(.ESTALE) }
            guard unlinkat(directory, name, 0) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        leases[owner]?.version = nil
    }

    func release(owner: UUID) {
        opening[owner] = nil
        leases[owner] = nil
    }

    /// Settings forgets only the drafts generated for PDF editors. A missing
    /// directory is normal. Never follow a substitute directory or recursively
    /// remove a tree found where a draft file was expected.
    func discardPDFDrafts(in directory: URL, for ids: Set<UUID>?) -> Bool {
        // A write that started first has finished on this actor. Withdraw
        // ownership before cleanup so no later close can put the draft back.
        let location = entryIdentity(directory)
        func forgotten(_ folder: URL, _ key: String) -> Bool {
            guard key.hasPrefix("pdf-"), let id = UUID(uuidString: String(key.dropFirst(4))),
                  ids?.contains(id) != false else { return false }
            return entryIdentity(folder) == location
        }
        leases = leases.filter { !forgotten($0.value.file.deletingLastPathComponent(), $0.value.key) }
        opening = opening.filter { !forgotten($0.value.directory, $0.value.key) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fd = Darwin.open(directory.path, flags)
        guard fd >= 0 else { return errno == ENOENT }
        return Self.discardEntries(fd, ids: ids, preserved: false)
    }

    private static func discardEntries(_ fd: Int32, ids: Set<UUID>?, preserved: Bool) -> Bool {
        guard let directory = fdopendir(fd) else { Darwin.close(fd); return false }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { return false }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            guard let id = draftRecordID(name, preserved: preserved), ids?.contains(id) != false else { continue }
            names.append(name)
        }
        var cleared = true
        for name in names {
            if unlinkat(fd, name, 0) != 0 && errno != ENOENT { cleared = false }
        }
        // Only Start Over clears drafts retained for recovery. Stay relative
        // to the directory we opened, including for its one known child.
        if ids == nil, !preserved {
            let child = openat(fd, "Preserved", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { return errno == ENOENT && cleared }
            return discardEntries(child, ids: nil, preserved: true) && cleared
        }
        return cleared
    }

    private static func draftRecordID(_ name: String, preserved: Bool) -> UUID? {
        var leaf = name[...]
        if preserved {
            guard let token = UUID(uuidString: String(leaf.prefix(36))), leaf.hasPrefix(token.uuidString + "-") else { return nil }
            leaf = leaf.dropFirst(37)
        }
        guard leaf.hasPrefix("pdf-"), leaf.hasSuffix(".json"),
              let record = UUID(uuidString: String(leaf.dropFirst(4).prefix(36))),
              let draft = UUID(uuidString: String(leaf.dropLast(5).suffix(36))),
              leaf == "pdf-" + record.uuidString + "-" + draft.uuidString + ".json" else { return nil }
        return record
    }

    private func entryIdentity(_ url: URL) -> String {
        // Directory enumeration canonicalizes aliases such as /var -> /private/var.
        // Compare the actual parent while retaining the leaf: a rejected draft
        // symlink is its own entry, never an ownership claim on its target.
        url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent).path
    }

    private func entryExists(_ url: URL) throws -> Bool {
        var information = stat()
        if lstat(url.path, &information) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

@MainActor @Observable
final class EditorDraftSession {
    var fields: EditorFields
    private(set) var loaded = false
    private(set) var restored = false
    private(set) var originalChanged = false
    private(set) var error: String?
    private(set) var isOpening = false
    private(set) var preservationNotice: String?
    private let baseline: EditorFields
    private var draftBaseline: EditorFields
    private let directory: URL
    private let key: String
    private let owner = UUID()
    private let storage: EditorDraftStore
    private let isCurrent: @MainActor () -> Bool
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDraft: EditorDraft?
    @ObservationIgnored private var pendingRevision = 0
    @ObservationIgnored private var writtenRevision = 0
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var accessTask: Task<Void, Never>?
    @ObservationIgnored private var accessID: UUID?

    init(directory: URL, key: String, baseline: EditorFields = EditorFields(), storage: EditorDraftStore = .shared,
         isCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.isCurrent = isCurrent
        self.directory = directory
        self.key = key
        self.baseline = baseline
        self.storage = storage
        draftBaseline = baseline
        fields = baseline
    }

    deinit {
        let storage = storage, owner = owner
        Task { await storage.release(owner: owner) }
    }

    var isDirty: Bool { fields != draftBaseline }
    var metadataBaseline: MetadataEdit { draftBaseline.metadata }

    func resolve(_ field: MetadataEdit.Field, current: EditorFields, keepDraft: Bool) {
        draftBaseline.copy(field, from: current)
        if !keepDraft { fields.copy(field, from: current) }
        changed()
    }

    func load() async {
        guard !loaded, !closing, accessTask == nil, isCurrent() else { return }
        let id = UUID(); accessID = id; isOpening = true
        let task = Task {
            do {
                let draft = try await storage.open(directory: directory, key: key, owner: owner)
                guard accessID == id, !closing, isCurrent() else { return }
                fields = draft?.fields ?? baseline
                draftBaseline = draft?.baseline ?? baseline
                restored = draft != nil
                originalChanged = draft.map { $0.baseline != baseline } ?? false
                preservationNotice = nil
                error = nil; loaded = true
            } catch {
                guard accessID == id, !closing, isCurrent() else { return }
                self.error = "Your saved draft could not be opened. Retry, or keep it for recovery and start a new draft."
            }
        }
        accessTask = task
        await task.value
        if accessID == id { accessTask = nil; accessID = nil; isOpening = false }
    }

    func startFresh() async {
        guard !loaded, error != nil, !closing, accessTask == nil, isCurrent() else { return }
        let id = UUID(); accessID = id; isOpening = true
        let task = Task {
            do {
                try await storage.startFresh(owner: owner)
                guard accessID == id, !closing, isCurrent() else { return }
                fields = baseline; draftBaseline = baseline
                restored = false; originalChanged = false
                preservationNotice = "Previous draft kept on this device for recovery. Started a new draft; its writing was not recovered."
                error = nil; loaded = true
            } catch {
                guard accessID == id, !closing, isCurrent() else { return }
                self.error = "The previous draft could not be preserved. It has not been replaced. Try again before starting a new draft."
            }
        }
        accessTask = task
        await task.value
        if accessID == id { accessTask = nil; accessID = nil; isOpening = false }
    }

    func changed() {
        guard loaded, !closing, isCurrent() else { return }
        pendingDraft = isDirty ? EditorDraft(baseline: draftBaseline, fields: fields) : nil
        pendingRevision += 1
        guard writeTask == nil else { return }
        // One bounded debounce and one writer retain only the latest pending value.
        writeTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            await writePending()
        }
    }

    private func writePending() async {
        while writtenRevision < pendingRevision, isCurrent() {
            let revision = pendingRevision
            let draft = pendingDraft
            do {
                if let draft { try await storage.save(draft, owner: owner) }
                else { try await storage.remove(owner: owner) }
                error = nil
            } catch {
                self.error = "This draft could not be kept on this device. Your writing is still here; try saving again."
            }
            writtenRevision = revision
        }
        pendingDraft = nil
        writeTask = nil
    }

    func finish() async -> Bool {
        guard !closing else { return false }
        closing = true
        defer { closing = false }
        await waitForAccess()
        await waitForWrites()
        do { try await storage.remove(owner: owner); error = nil; loaded = false; return true }
        catch { self.error = "The draft could not be cleared. Try again before closing."; return false }
    }

    /// Closing an interrupted editor releases its claim without discarding writing.
    func close() async {
        guard !closing else { return }
        changed()
        closing = true
        await waitForAccess()
        await waitForWrites()
        loaded = false
        await storage.release(owner: owner)
        closing = false
    }

    private func waitForAccess() async {
        // Close owns the lease until the in-flight operation finishes. Invalidating
        // its identity prevents late results from reopening the dismissed editor.
        accessID = nil
        await accessTask?.value
        accessTask = nil; isOpening = false
    }

    func waitForWrites() async {
        // Cancellation ends only the debounce; writePending deliberately drains.
        writeTask?.cancel()
        await writeTask?.value
    }
}
