import Foundation

/// Rules for a PDF's place inside the folder the user chose. Paths are relative
/// to that folder and compared exactly; they never grant access to a file.
public enum PDFLibraryPath {
    /// A combining mark at the beginning of a filename can form one
    /// Character with the slash before it. The filesystem still sees a slash.
    public static func components(of relativePath: String) -> [String] {
        relativePath.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
    }

    public static func isValid(_ relativePath: String) -> Bool {
        !relativePath.isEmpty && relativePath.utf8.count <= 4_096 &&
            !relativePath.unicodeScalars.contains("\\") && !relativePath.unicodeScalars.contains("\0") &&
            components(of: relativePath).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." } &&
            relativePath.lowercased().hasSuffix(".pdf")
    }

    public static func filename(of relativePath: String) -> String {
        let scalars = relativePath.unicodeScalars
        guard let slash = scalars.lastIndex(of: "/") else { return relativePath }
        return String(scalars[scalars.index(after: slash)...])
    }

    /// The title a PDF shows until the user writes their own.
    public static func defaultTitle(for relativePath: String) -> String {
        let name = filename(of: relativePath)
        let stem = name.lowercased().hasSuffix(".pdf") ? String(name.dropLast(4)) : name
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? name : trimmed
    }

    public static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public enum PDFProcessingState: String, Codable, CaseIterable, Sendable {
    case queued, indexing, ready, review, failed
}

public enum PDFLibraryError: LocalizedError, Equatable {
    case invalidPath(String)
    case invalidContent(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let path): "“\(path)” is not a PDF path inside the chosen folder."
        case .invalidContent(let path): "The contents of “\(path)” could not be identified."
        }
    }
}

/// One PDF as a folder scan found it. `sha256` is nil when the file exists but
/// its bytes are not on this device yet, such as an iCloud Drive placeholder,
/// or when the scan could not read them, such as a file over the size limit.
public struct PDFFileObservation: Equatable, Sendable {
    public let relativePath: String
    public let sha256: String?
    public let byteCount: Int64
    public let modifiedAt: Date?
    /// False only when the file's bytes are still with its provider, such as
    /// iCloud Drive. A file on this device that could not be hashed is downloaded.
    public let isDownloaded: Bool

    /// When `isDownloaded` is not given, a file is downloaded exactly when it has a hash.
    public init(relativePath: String, sha256: String?, byteCount: Int64, modifiedAt: Date? = nil,
                isDownloaded: Bool? = nil) throws {
        guard PDFLibraryPath.isValid(relativePath) else { throw PDFLibraryError.invalidPath(relativePath) }
        guard byteCount >= 0, sha256.map(PDFLibraryPath.isDigest) ?? true else {
            throw PDFLibraryError.invalidContent(relativePath)
        }
        self.relativePath = relativePath; self.sha256 = sha256
        self.byteCount = byteCount; self.modifiedAt = modifiedAt
        self.isDownloaded = isDownloaded ?? (sha256 != nil)
    }
}

/// The part of a library entry that decides how a scanned file is matched.
public struct KnownPDF: Equatable, Sendable {
    public let id: UUID
    public let relativePath: String
    public let sha256: String
    /// The size of the contents `sha256` identifies, or zero when it is not known.
    public let byteCount: Int64

    public init(id: UUID, relativePath: String, sha256: String, byteCount: Int64 = 0) {
        self.id = id; self.relativePath = relativePath; self.sha256 = sha256; self.byteCount = byteCount
    }
}

/// What one folder scan means for the library. A file is matched to an entry by
/// its path first. A file at an unknown path takes over an entry whose own path
/// is gone and whose contents are identical: that is a rename or a move, and the
/// entry keeps everything the user wrote. While such a file cannot be read yet, an
/// entry of its size waits instead of being called missing. Nothing here deletes an entry.
public struct PDFLibraryPlan: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public let id: UUID
        public let file: PDFFileObservation
    }

    /// Found at the known path, with the same contents or contents not readable yet.
    public var present: [PDFFileObservation] = []
    /// Found at the known path with different contents.
    public var revised: [Change] = []
    /// The same contents now live at a different path.
    public var moved: [Change] = []
    public var added: [PDFFileObservation] = []
    /// Entries whose file a complete scan did not find. They stay in the library.
    /// An entry with the same nonzero size as a file in `waiting` is not one: it may be that file.
    public var missing: [UUID] = []
    /// New paths that cannot be decided yet: the bytes are not on this device,
    /// or an incomplete scan cannot tell a moved file from a copy.
    public var waiting: [String] = []
    /// The paths in `waiting` whose bytes are really not on this device, so a
    /// download can help. A file that is here but could not be read is not one.
    public var notDownloaded: [String] = []

    public init() {}

    public var isEmpty: Bool {
        revised.isEmpty && moved.isEmpty && added.isEmpty && missing.isEmpty
    }

    /// An incomplete scan (a subfolder could not be read, or the scan was stopped)
    /// never reports a file as missing or moved, because the file may simply not
    /// have been reached. A complete scan does not report an entry missing while a
    /// file at a new path has the entry's size and contents the scan could not read,
    /// such as a PDF renamed while iCloud holds its bytes: once those contents are
    /// read, they decide.
    public static func make(known: [KnownPDF], observed: [PDFFileObservation], scanIsComplete: Bool) -> Self {
        var plan = Self()
        // Keep only indices in the lookup. Removing each matched path leaves
        // just the absent entries, without a second set of every path.
        var unmatched = Dictionary(known.indices.lazy.map { (known[$0].relativePath, $0) },
                                   uniquingKeysWith: { first, _ in first })
        var previousPath: String?
        var unplaced: [PDFFileObservation] = []

        for file in observed.sorted(by: { $0.relativePath < $1.relativePath }) {
            guard previousPath != file.relativePath else { continue }
            previousPath = file.relativePath
            guard let index = unmatched.removeValue(forKey: file.relativePath) else { unplaced.append(file); continue }
            let entry = known[index]
            if let digest = file.sha256, digest != entry.sha256 {
                plan.revised.append(.init(id: entry.id, file: file))
            } else {
                plan.present.append(file)
            }
        }

        if unplaced.isEmpty {
            if scanIsComplete {
                plan.missing = unmatched.values.sorted { known[$0].relativePath < known[$1].relativePath }.map { known[$0].id }
            }
            return plan
        }
        let absentInPathOrder: [Int]
        var absentByDigest: [String: [Int]] = [:]
        let possibleMoves: Set<String>
        if scanIsComplete {
            possibleMoves = []
            // Each group holds positions in the same ordered list used for missing
            // records. Pop the earliest path first, even for identical copies.
            absentInPathOrder = unmatched.values.sorted { known[$0].relativePath < known[$1].relativePath }
            for position in absentInPathOrder.indices.reversed() {
                let index = absentInPathOrder[position]
                absentByDigest[known[index].sha256, default: []].append(position)
            }
        } else {
            absentInPathOrder = []
            // A partial scan cannot pair moves. Every new copy of an unmatched
            // digest must wait, so neither path order nor multiplicity matters.
            possibleMoves = Set(unmatched.values.lazy.map { known[$0].sha256 })
        }
        // The sizes of new paths whose contents could not be read. Zero is left out: a scan
        // records zero for a file whose size it does not know, such as an older system's
        // iCloud placeholder.
        var unreadSizes = Set<Int64>()
        var moved = [Bool](repeating: false, count: absentInPathOrder.count)

        for file in unplaced {
            guard let digest = file.sha256 else {
                plan.waiting.append(file.relativePath)
                if !file.isDownloaded { plan.notDownloaded.append(file.relativePath) }
                if scanIsComplete, file.byteCount > 0 { unreadSizes.insert(file.byteCount) }
                continue
            }
            if possibleMoves.contains(digest) {
                plan.waiting.append(file.relativePath)
                continue
            }
            guard let position = absentByDigest[digest]?.popLast() else {
                plan.added.append(file); continue
            }
            moved[position] = true
            let index = absentInPathOrder[position]
            plan.moved.append(.init(id: known[index].id, file: file))
        }

        if scanIsComplete, plan.moved.count < absentInPathOrder.count {
            // An entry the size of a file that could not be read may be that file under a
            // new name. It is left undecided until the file is read: then its contents move
            // the entry, or the entry is missing.
            for (position, index) in absentInPathOrder.enumerated() where !moved[position] {
                let entry = known[index]
                if !unreadSizes.contains(entry.byteCount) { plan.missing.append(entry.id) }
            }
        }
        return plan
    }
}
