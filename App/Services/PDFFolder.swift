import Foundation
import CryptoKit
import Darwin
import SheafCore

/// The system file operations a chosen folder needs. Injected so the walk and
/// its rules can be checked without a sandbox, iCloud Drive, or large files.
struct PDFFolderFileServices: Sendable {
    #if DEBUG && (os(macOS) || targetEnvironment(simulator))
    var simulateRevokedDownloadLease = false
    #endif
    /// Permission to return to the folder in a later launch.
    var makeBookmark: @Sendable (URL) throws -> Data
    var resolveBookmark: @Sendable (Data) throws -> (url: URL, isStale: Bool)
    var beginAccess: @Sendable (URL) -> Bool
    var endAccess: @Sendable (URL) -> Void
    /// False while a file's bytes are still with its provider, such as iCloud Drive.
    var isDownloaded: @Sendable (URL) throws -> Bool
    var requestDownload: @Sendable (URL) throws -> Void
    /// Lowercase hexadecimal SHA-256 of the file's bytes. Reads, never writes.
    var sha256: @Sendable (URL) throws -> String
    /// Runs a change to the folder while other apps and iCloud are told about it.
    var coordinateWriting: @Sendable (URL, () -> Void) -> Void
    /// Moves a file to the system Trash, where the user can put it back. Never removes it outright.
    /// Returns where the file is now, when the system says, so Undo can put it back.
    var trash: @Sendable (URL) throws -> URL?
}

/// Keeps permission to use the chosen folder for as long as any copy is held,
/// including across actor hops and a reader that outlives the scan that found its file.
final class PDFFolderLease: Sendable {
    fileprivate let id = UUID()
    let rootURL: URL
    let directoryID: PDFFolder.DirectoryID?
    fileprivate var stillAtRoot: Bool {
        guard let directoryID else { return false }
        return PDFFolder.DirectoryID(rootURL) == directoryID
    }

    /// A resolved bookmark can still expose names and timestamps when the
    /// sandbox refuses file contents. Test the actual directory read grant
    /// before saving a bookmark or trusting a cached contents hash. A false
    /// startAccessing result alone is normal for an already accessible folder.
    fileprivate var canReadRoot: Bool {
        guard let directoryID else { return false }
        let fd = Darwin.open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return PDFFolder.DirectoryID(descriptor: fd) == directoryID
    }

    /// A child folder can be moved out and linked back. The PDF still
    /// has the same inode in that case, but reaching it now crosses a link.
    fileprivate func stillContains(_ url: URL, in parent: PDFFolder.DirectoryID) -> Bool {
        guard stillAtRoot else { return false }
        return parent == directoryID || PDFFolder.DirectoryID(url.deletingLastPathComponent()) == parent
    }

    private let scopedURL: URL
    private let accessing: Bool
    private let endAccess: @Sendable (URL) -> Void

    fileprivate init(url: URL, services: PDFFolderFileServices) {
        scopedURL = url
        accessing = services.beginAccess(url)
        endAccess = services.endAccess
        rootURL = url.standardizedFileURL.resolvingSymlinksInPath()
        directoryID = PDFFolder.DirectoryID(rootURL)
    }

    deinit { if accessing { endAccess(scopedURL) } }
}

/// A proof of the actual file, including replacement and metadata changes that size
/// and a preserved modification date alone cannot identify. The change time is set by
/// the system on every write and cannot be put back, so a file whose stamp is the one
/// its hash was taken under has the same bytes. That holds across launches too.
fileprivate struct PDFFileStamp: Equatable, Sendable, Codable {
    let device: Int32
    let inode: UInt64
    let byteCount: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64

    var modifiedAt: Date {
        Date(timeIntervalSince1970: Double(modifiedSeconds) + Double(modifiedNanoseconds) / 1_000_000_000)
    }
}

/// One PDF, opened where it lives. Holding this keeps the folder readable.
final class PDFFileLease: Sendable {
    let url: URL
    let relativePath: String
    let folder: PDFFolderLease
    /// The file's size and modified date when it was opened.
    let byteCount: Int64
    let modifiedAt: Date?
    fileprivate let stamp: PDFFileStamp
    fileprivate let parent: PDFFolder.DirectoryID

    fileprivate init(url: URL, relativePath: String, folder: PDFFolderLease, parent: PDFFolder.DirectoryID,
                     stamp: PDFFileStamp) {
        self.url = url; self.relativePath = relativePath; self.folder = folder
        self.parent = parent
        self.stamp = stamp
        byteCount = stamp.byteCount; modifiedAt = stamp.modifiedAt
    }
}

/// The folder the user chose on this device. This actor finds the PDFs in it
/// and reads them in place. It changes the folder in three ways only, each one
/// the user asked for by name: it adds a new PDF the user shared or scanned into
/// Sheaf, renames one PDF, or moves one PDF to the Trash. It never replaces a
/// file, never moves one to another folder, and never removes one outright.
/// Permission and paths stay on this device.
actor PDFFolder {
    struct Selection: Codable, Equatable, Sendable {
        let displayName: String
    }

    /// What the library already knows about a file, so an unchanged file is not read again.
    struct Fingerprint: Sendable {
        let relativePath: String
        let sha256: String
        let byteCount: Int64
        let modifiedAt: Date?
    }

    struct Issue: Equatable, Sendable {
        let relativePath: String
        let message: String
    }

    struct Scan: Sendable {
        let downloads: DownloadList
        var folderID: UUID { downloads.folderID }
        let observations: [PDFFileObservation]
        /// False when part of the folder could not be listed. An incomplete scan
        /// cannot show that a file is gone.
        let isComplete: Bool
        let issues: [Issue]
        /// Files whose contents were read during this scan.
        let hashedFiles: Int
    }

    enum FolderError: LocalizedError, Equatable {
        case downloadRefused
        case readerChanged, tooLargeToRead
        case sourceChanged
        case destinationChanged
        case tooLarge(Int64)
        case notChosen, notAFolder, accessLost, invalidConfiguration, outsideFolder, notAPDF, notDownloaded, noFreeName
        /// A new file name that is empty, hidden, too long, or has a character a file name cannot have.
        case invalidName
        /// Another file already has the new name. Sheaf never replaces a file.
        case nameTaken
        case staleUndo, staleFileAction
        /// The folder was chosen again or forgotten while a scan was reading it.
        /// The scan recorded nothing, and whoever asked for it scans once more.
        case superseded
        /// A directory no longer matches the listing this scan is using.
        case scanChanged
        /// The folder that was just picked is not there, or Sheaf may not reach it.
        case cannotOpenChosen, wrongFolder, fileAccessDenied

        var errorDescription: String? {
            switch self {
            case .readerChanged: "This PDF changed while it was opening. Try again to open the current file."
            case .tooLargeToRead: "This PDF is too large for Sheaf to read."
            case .destinationChanged: "Sheaf stopped adding PDFs because the chosen folder changed. Check the previous folder before trying again."
            case .sourceChanged: "This PDF changed while Sheaf was adding it. Try again when the file is ready."
            case .notChosen: "Choose a folder of PDFs first."
            case .notAFolder: "Choose a folder, not a file."
            case .cannotOpenChosen: "Sheaf couldn’t open this folder. Choose it again, or choose another folder. Nothing in it was changed."
            case .wrongFolder: "Choose the original folder to reconnect it. To switch folders, use Choose a different folder in Settings."
            case .fileAccessDenied: "Sheaf doesn’t have permission to read this PDF. Check access to the file and its folder, then try again."
            case .accessLost: "Sheaf can no longer open this folder. Choose it again to continue. Nothing in the folder was changed."
            case .invalidConfiguration: "The saved folder choice could not be read. Choose the folder again."
            case .outsideFolder: "That file is not inside the chosen folder."
            case .notAPDF: "That file is no longer a PDF in the chosen folder."
            case .notDownloaded: "This PDF is not on this device yet. A download has been requested."
            case .downloadRefused: "iCloud couldn’t start the download. Check your connection and try again."
            case .tooLarge(let limit):
                "This PDF is too large to add. The limit is \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .memory))."
            case .noFreeName: "The folder already has too many PDFs with this name."
            case .invalidName: "That name can’t be used for a file. Leave out / \\ : and a leading period, and keep it shorter. Nothing in the folder was changed."
            case .nameTaken: "Another file in that folder already has this name. Nothing in the folder was changed."
            case .staleFileAction: "Sheaf couldn’t confirm the file and folder. Check the selected folder and choose it again if needed, then retry the file action."
            case .staleUndo: "The file or its folder has changed. Sheaf couldn’t undo this action."
            case .superseded: "The folder choice changed while Sheaf was reading the folder. Sheaf will read it again."
            case .scanChanged: "A folder changed during the scan. Scan the folder again to update the library."
            }
        }
    }

    private struct Configuration: Codable {
        var version = 1
        let displayName: String
        let bookmark: Data
        // Older choices have only the bookmark. This comparison helps when
        // even resolving it fails, but never grants access on its own.
        let directoryID: DirectoryID?
    }

    static let maximumScanItems = 200_000
    static let maximumDepth = 64
    private static let maximumConfigurationBytes = 1_048_576

    private let configurationURL: URL
    /// The private directory that supplied this library's saved state.
    private var supportDirectoryID: DirectoryID?
    private let services: PDFFolderFileServices
    private let maximumPDFBytes: Int64
    /// How many items one scan of this folder inspects before it stops and calls
    /// itself incomplete. `Self.maximumScanItems` unless a check asks for fewer.
    private let maximumScanItems: Int
    private var activeLease: PDFFolderLease?
    private var flatScanRoot: PDFFileStamp?
    private var shareWindow: ShareWindow?
    /// Keep the choice across a temporary loss of access. A bookmark can
    /// resolve to the same path after a different directory has taken it.
    private var chosenDirectoryID: DirectoryID?
    /// Hashes already taken in this folder, each with the stamp it was taken under.
    /// Saved after a scan and read back at the next launch, so an unchanged file is
    /// not read again just because the app was opened. Choosing or forgetting a
    /// folder clears them, here and on disk.
    private var verifiedFiles: [String: (stamp: PDFFileStamp, digest: String)] = [:]
    private let proofsURL: URL
    private var proofsLoaded = false
    private var savedProofCount = 0
    private var proofsChanged = false

    private struct SavedProofs: Codable {
        struct Proof: Codable { let stamp: PDFFileStamp; let digest: String }
        var version = 1
        var files: [String: Proof]
    }
    private static let maximumProofBytes = 64 * 1_048_576

    /// Reads the saved proofs once. A file that is missing, damaged, or from another
    /// version only means every PDF is read again, as before proofs were kept.
    private func loadProofs() {
        guard !proofsLoaded else { return }
        proofsLoaded = true
        guard let data = try? readSavedEntry(proofsURL, maximumBytes: Self.maximumProofBytes),
              let saved = try? JSONDecoder().decode(SavedProofs.self, from: data), saved.version == 1 else { return }
        for (path, proof) in saved.files where verifiedFiles[path] == nil
            && PDFLibraryPath.isValid(path) && PDFLibraryPath.isDigest(proof.digest) {
            verifiedFiles[path] = (proof.stamp, proof.digest)
        }
        savedProofCount = verifiedFiles.count
    }

    /// Keeps the proofs of the PDFs a scan just saw. Failing to save costs only time later.
    private func saveProofs(keeping paths: Set<String>?) {
        if let paths, verifiedFiles.keys.contains(where: { !paths.contains($0) }) {
            verifiedFiles = verifiedFiles.filter { paths.contains($0.key) }
            proofsChanged = true
        }
        guard proofsChanged || verifiedFiles.count != savedProofCount else { return }
        let saved = SavedProofs(files: verifiedFiles.mapValues { .init(stamp: $0.stamp, digest: $0.digest) })
        guard let data = try? JSONEncoder().encode(saved), data.count <= Self.maximumProofBytes else { return }
        if (try? writeSavedEntry(data, to: proofsURL)) != nil {
            savedProofCount = verifiedFiles.count
            proofsChanged = false
        }
    }

    private func forgetProofs() {
        verifiedFiles.removeAll()
        proofsLoaded = true
        savedProofCount = 0
        proofsChanged = false
        try? removeSavedEntry(proofsURL)
    }

    init(supportDirectory: URL, services: PDFFolderFileServices = .system,
         maximumPDFBytes: Int64 = DocumentLimits.maximumPDFBytes,
         maximumScanItems: Int = PDFFolder.maximumScanItems) {
        configurationURL = supportDirectory.appendingPathComponent("Folder.json")
        supportDirectoryID = DirectoryID(supportDirectory.resolvingSymlinksInPath())
        proofsURL = supportDirectory.appendingPathComponent("FolderProofs.json")
        self.services = services
        self.maximumPDFBytes = maximumPDFBytes
        self.maximumScanItems = maximumScanItems
    }

    // MARK: Choosing

    func selection() throws -> Selection? {
        try configuration().map { Selection(displayName: $0.displayName) }
    }

    /// Remembers a folder the user picked. Replaces any earlier choice.
    @discardableResult
    func choose(_ url: URL, reconnecting: Bool = false) throws -> Selection {
        guard url.isFileURL else { throw FolderError.notAFolder }
        // The lease begins access, and the folder's name can be read only after that.
        let lease = PDFFolderLease(url: url, services: services)
        guard Self.isDirectory(lease.rootURL) else {
            // The pickers offer folders only. Something that is there and is not a
            // folder is a file; anything else is a folder Sheaf cannot find or reach.
            throw FileManager.default.fileExists(atPath: lease.rootURL.path) ? FolderError.notAFolder : FolderError.cannotOpenChosen
        }
        guard let directoryID = lease.directoryID, lease.canReadRoot else { throw FolderError.cannotOpenChosen }
        if reconnecting {
            // Only the normal, confirmed folder switch can adopt a different
            // directory. A name alone cannot distinguish two folders.
            let original: DirectoryID?
            if let chosenDirectoryID {
                original = chosenDirectoryID
            } else if let saved = try configuration() {
                // Resolve only legacy choices. A path-based provider can now
                // resolve the bookmark to the very substitute we must reject.
                original = saved.directoryID ?? (try? services.resolveBookmark(saved.bookmark)).flatMap {
                    DirectoryID($0.url.standardizedFileURL.resolvingSymlinksInPath())
                }
            } else {
                original = nil
            }
            guard original == directoryID else { throw FolderError.wrongFolder }
        }
        let selection = Selection(displayName: Self.shownName(of: url))
        try persist(Configuration(displayName: selection.displayName, bookmark: try services.makeBookmark(url),
                                  directoryID: directoryID))
        activeLease = lease
        chosenDirectoryID = directoryID
        forgetProofs()
        return selection
    }

    /// Forgets the folder. The folder and its files are left exactly as they are.
    func disconnect() throws {
        // Keep the current choice usable if its bookmark cannot be removed.
        try removeSavedEntry(configurationURL)
        activeLease = nil
        chosenDirectoryID = nil
        forgetProofs()
    }

    func folderLease() throws -> PDFFolderLease {
        if let activeLease {
            guard activeLease.stillAtRoot, activeLease.canReadRoot else {
                self.activeLease = nil
                throw FolderError.accessLost
            }
            return activeLease
        }
        guard let configuration = try configuration() else { throw FolderError.notChosen }
        let resolved: (url: URL, isStale: Bool)
        do { resolved = try services.resolveBookmark(configuration.bookmark) }
        catch { throw FolderError.accessLost }
        let lease = PDFFolderLease(url: resolved.url, services: services)
        let expected = chosenDirectoryID ?? configuration.directoryID
        guard let directoryID = lease.directoryID,
              expected == nil || expected == directoryID else { throw FolderError.accessLost }
        chosenDirectoryID = directoryID
        // Do not replace a saved grant with a stale, metadata-only resolution.
        guard lease.canReadRoot else { throw FolderError.accessLost }
        if resolved.isStale, let bookmark = try? services.makeBookmark(resolved.url) {
            // A refreshed bookmark is a convenience; failing to save it must not block reading.
            try? persist(Configuration(displayName: configuration.displayName, bookmark: bookmark,
                                       directoryID: directoryID))
        }
        activeLease = lease
        return lease
    }

    /// After a copy, choosing the very same directory again can replace the
    /// scan without changing which file gets the record. A path alone cannot
    /// identify the directory if it was replaced between selections.
    func stillInDirectory(of original: PDFFolderLease) -> Bool {
        guard let id = original.directoryID, let current = activeLease else { return false }
        return current.directoryID == id && DirectoryID(current.rootURL) == id
    }

    // MARK: Scanning

    /// Lists every PDF under the folder. Symbolic links are never followed and
    /// hidden items are skipped. A hash is reused only while the file's identity,
    /// size and timestamps still match the verified stamp for that hash.
    /// A file that is not downloaded, cannot be read, or is too large is reported
    /// without a hash, so the library can tell "present" from "gone".
    ///
    /// Each file is read off this actor, so a PDF can be opened while a scan is
    /// in progress. If the folder is chosen again or forgotten during one of
    /// those reads, the scan ends with `FolderError.superseded` and records nothing more.
    func scan(known: [Fingerprint]) async throws -> Scan {
        shareWindow = nil
        flatScanRoot = nil
        let lease = try folderLease()
        var flatRoot = Self.measure(lease.rootURL, directory: true)
        loadProofs()
        let knownByPath = Dictionary(known.lazy.map { ($0.relativePath, $0.sha256) }, uniquingKeysWith: { first, _ in first })
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        let resourceKeys = Set(keys)
        var observations: [PDFFileObservation] = [], issues: [Issue] = []
        var downloads = DownloadList(folderID: lease.id)
        var placeholders: [String: (file: PDFFileObservation, target: DownloadTarget?)] = [:]
        var isComplete = true, hashedFiles = 0, inspected = 0
        guard let rootID = lease.directoryID else { throw FolderError.accessLost }
        var directories: [(url: URL, path: String, depth: Int, id: DirectoryID)] = [(lease.rootURL, "", 0, rootID)]
        var listings: [(url: URL, stamp: PDFFileStamp)] = []

        walk: while let directory = directories.popLast() {
            try Task.checkCancellation()
            // Other files may have been read since this directory was listed.
            // A new folder or link at its name cannot supply its children.
            guard DirectoryID(directory.url) == directory.id,
                  let stamp = Self.measure(directory.url, directory: true) else { throw FolderError.scanChanged }
            let children: [(url: URL, name: String)]
            do {
                children = try FileManager.default.contentsOfDirectory(at: directory.url, includingPropertiesForKeys: keys)
                    .map { ($0, $0.lastPathComponent) }
                    .sorted { $0.1 < $1.1 }
            } catch {
                if directory.path.isEmpty, Self.permissionDenied(error) {
                    activeLease = nil
                    throw FolderError.accessLost
                }
                issues.append(Issue(relativePath: directory.path, message: error.localizedDescription))
                isComplete = false
                continue
            }
            guard DirectoryID(directory.url) == directory.id else { throw FolderError.scanChanged }
            listings.append((directory.url, stamp))
            for (child, name) in children {
                try Task.checkCancellation()
                inspected += 1
                guard inspected <= maximumScanItems else {
                    issues.append(Issue(relativePath: "", message: "This folder has more items than Sheaf can scan at once."))
                    isComplete = false
                    break walk
                }
                func path(_ name: String) -> String { directory.path.isEmpty ? name : directory.path + "/" + name }

                // Older systems show a file that is not downloaded as ".Name.pdf.icloud".
                if let original = Self.placeholderOriginalName(name) {
                    var info = stat()
                    let inspectedMarker = lstat(child.path, &info) == 0
                    guard inspectedMarker, info.st_mode & S_IFMT == S_IFREG else {
                        // Links and folders can't request a download. Failure to
                        // identify a known item's marker can't prove it missing.
                        if !inspectedMarker || knownByPath[path(original)] != nil {
                            issues.append(Issue(relativePath: path(original), message: "This item could not be inspected."))
                            isComplete = false
                        }
                        continue
                    }
                    do {
                        let relativePath = path(original)
                        let file = try PDFFileObservation(relativePath: relativePath, sha256: nil, byteCount: 0, isDownloaded: false)
                        let target = DownloadTarget(Self.stamp(info), parent: directory.id, marker: name)
                        placeholders[relativePath] = (file, target)
                    } catch {
                        // A PDF that is here but cannot be recorded leaves the scan incomplete.
                        issues.append(Issue(relativePath: path(original),
                                            message: Self.unrecordableMessage(for: path(original), error: error)))
                        isComplete = false
                    }
                    continue
                }
                guard name.unicodeScalars.first != "." else { continue }
                guard let values = try? child.resourceValues(forKeys: resourceKeys) else {
                    issues.append(Issue(relativePath: path(name), message: "This item could not be inspected."))
                    isComplete = false
                    continue
                }
                guard values.isSymbolicLink != true else { continue }
                if values.isDirectory == true {
                    flatRoot = nil
                    guard directory.depth < Self.maximumDepth else {
                        issues.append(Issue(relativePath: path(name), message: "This folder is nested too deeply to scan."))
                        isComplete = false
                        continue
                    }
                    guard let id = DirectoryID(child) else {
                        issues.append(Issue(relativePath: path(name), message: "This folder could not be inspected."))
                        isComplete = false
                        continue
                    }
                    directories.append((child, path(name), directory.depth + 1, id))
                    continue
                }
                guard values.isRegularFile == true, name.lowercased().hasSuffix(".pdf") else { continue }

                let relativePath = path(name)
                var digest: String?
                var measured = Self.measure(child)
                // Only the provider saying so makes a file "not downloaded"; a file
                // that is here but has no hash is reported in the scan's issues.
                var isDownloaded = true
                do {
                    isDownloaded = try services.isDownloaded(child)
                    if isDownloaded, let before = measured {
                        if before.byteCount > maximumPDFBytes {
                            issues.append(Issue(relativePath: relativePath, message: FolderError.tooLargeToRead.localizedDescription))
                        } else if let knownDigest = knownByPath[relativePath],
                                  let verified = verifiedFiles[relativePath], verified.stamp == before,
                                  verified.digest == knownDigest {
                            digest = verified.digest
                        } else {
                            let reading = await contentsHash(of: child)
                            // The actor was free during that read. A proof belongs to the
                            // folder this scan began with, so nothing is kept once it is replaced.
                            guard activeLease === lease else { throw FolderError.superseded }
                            // A failed read can also mean the parent was replaced.
                            // Check before accepting bytes or visiting another sibling.
                            guard DirectoryID(directory.url) == directory.id else { throw FolderError.scanChanged }
                            let hashed = try reading.get()
                            hashedFiles += 1
                            // A file saved while it was being read is identified on the next scan.
                            if Self.measure(child) == before {
                                digest = hashed
                                verifiedFiles[relativePath] = (before, hashed)
                                proofsChanged = true
                            }
                            else {
                                measured = nil
                                issues.append(Issue(relativePath: relativePath, message: "This PDF changed while it was being read."))
                            }
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch FolderError.superseded {
                    throw FolderError.superseded
                } catch FolderError.scanChanged {
                    throw FolderError.scanChanged
                } catch FolderError.sourceChanged {
                    measured = nil
                    issues.append(Issue(relativePath: relativePath, message: "This PDF changed while it was being read."))
                } catch {
                    issues.append(Issue(relativePath: relativePath, message: error.localizedDescription))
                }
                if measured == nil { isComplete = false }
                do {
                    observations.append(try PDFFileObservation(
                        relativePath: relativePath, sha256: digest,
                        byteCount: measured?.byteCount ?? 0, modifiedAt: measured?.modifiedAt,
                        isDownloaded: isDownloaded))
                    if !isDownloaded { downloads.targets[relativePath] = DownloadTarget(measured, parent: directory.id) }
                } catch {
                    // A PDF that is here but cannot be recorded leaves the scan incomplete.
                    issues.append(Issue(relativePath: relativePath,
                                        message: Self.unrecordableMessage(for: relativePath, error: error)))
                    isComplete = false
                }
            }
        }
        try Task.checkCancellation()
        // A new directory at the chosen path says nothing about which
        // PDFs are missing. Discard the observations before saving proofs.
        guard lease.stillAtRoot else {
            activeLease = nil
            throw FolderError.accessLost
        }
        // A file can move into an already listed directory while a sibling
        // is being read. The walk can then miss it in both locations.
        if isComplete {
            for listing in listings {
                try Task.checkCancellation()
                if Self.measure(listing.url, directory: true) != listing.stamp {
                    isComplete = false
                    issues.append(Issue(relativePath: "", message: FolderError.scanChanged.localizedDescription))
                    break
                }
            }
        }
        // A provider can leave its marker alongside the actual file. Prefer the
        // file's own download state and measurements in either directory order.
        if !placeholders.isEmpty {
            for file in observations { placeholders.removeValue(forKey: file.relativePath) }
            for (path, item) in placeholders {
                observations.append(item.file)
                downloads.targets[path] = item.target
            }
        }
        // Only a scan that saw the whole folder may drop the proof of a file it did not see.
        saveProofs(keeping: isComplete ? Set(observations.lazy.map(\.relativePath)) : nil)
        if isComplete, issues.isEmpty, verifiedFiles.count == observations.count,
           observations.allSatisfy({ $0.sha256 != nil }), flatRoot == Self.measure(lease.rootURL, directory: true) {
            flatScanRoot = flatRoot
        }
        return Scan(downloads: downloads, observations: observations.sorted { $0.relativePath < $1.relativePath },
                    isComplete: isComplete, issues: issues, hashedFiles: hashedFiles)
    }

    /// Reads one file to hash it, away from this actor, so the folder can open
    /// and check other PDFs meanwhile. Touches none of the actor's state.
    @concurrent
    private nonisolated func contentsHash(of file: URL) async -> Result<String, any Error> {
        Result { try services.sha256(file) }
    }

    // MARK: Reading in place

    /// The file at a library path, for reading where it lives. A file that is not
    /// on this device is requested from its provider and reported as not downloaded.
    /// Background reading passes `requestingDownload: false`: only the user starts a download.
    func open(relativePath: String, requestingDownload: Bool = true) throws -> PDFFileLease {
        let (folder, url) = try locate(relativePath)
        guard let parent = DirectoryID(url.deletingLastPathComponent()) else { throw FolderError.outsideFolder }
        let requested = requestingDownload ? DownloadTarget(Self.measure(url), parent: parent) : nil
        let downloaded = try services.isDownloaded(url)
        guard folder.stillContains(url, in: parent) else { throw FolderError.outsideFolder }
        guard downloaded else {
            if requestingDownload {
                guard requested?.matches(url) == true else { throw FolderError.notAPDF }
                do { try services.requestDownload(url) }
                catch { throw FolderError.downloadRefused }
            }
            throw FolderError.notDownloaded
        }
        guard let measured = Self.measure(url) else { throw FolderError.notAPDF }
        return PDFFileLease(url: url, relativePath: relativePath, folder: folder, parent: parent, stamp: measured)
    }

    #if os(macOS)
    final class DragCopy: Sendable {
        let url: URL

        fileprivate init(filename: String) throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            url = directory.appendingPathComponent(filename)
        }

        deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    /// A checked source URL can still change before another app reads it.
    /// Only hand out the private file whose bytes were actually verified.
    func dragCopy(path: String, folderID: UUID, digest: String, modifiedAt: Date?) async throws -> DragCopy {
        guard activeLease?.id == folderID else { throw FolderError.staleFileAction }
        let file = try open(relativePath: path, requestingDownload: false)
        guard file.folder.id == folderID, file.modifiedAt == modifiedAt else { throw FolderError.staleFileAction }
        let copy = try await Self.copyForDrag(file, digest: digest)
        guard activeLease === file.folder, file.folder.canReadRoot, isUnchanged(file) else {
            throw FolderError.staleFileAction
        }
        return copy
    }

    @concurrent
    private nonisolated static func copyForDrag(_ file: PDFFileLease, digest: String) async throws -> DragCopy {
        let copy = try DragCopy(filename: file.url.lastPathComponent)
        let result = try VerifiedFileCopy.copy(from: file.url, to: copy.url, maximumBytes: file.byteCount)
        guard result.sha256 == digest else { throw FolderError.staleFileAction }
        return copy
    }
    #endif

    /// Ask once for a reader-initiated download. A slow provider may refuse
    /// duplicate requests even though the first one is still making progress.
    func openForReading(relativePath: String, pollInterval: Duration = .seconds(3),
                        waiting: @MainActor @Sendable () -> Void) async throws -> PDFFileLease {
        let choice = try folderLease()
        var request = true
        while true {
            try Task.checkCancellation()
            guard activeLease === choice else {
                // A failed scan releases the lease without changing the user's
                // choice. Its reader is still on screen and needs recovery UI.
                if chosenDirectoryID == choice.directoryID { throw FolderError.accessLost }
                throw CancellationError()
            }
            do { return try open(relativePath: relativePath, requestingDownload: request) }
            catch FolderError.notDownloaded {
                if request {
                    request = false
                    #if DEBUG && (os(macOS) || targetEnvironment(simulator))
                    if services.simulateRevokedDownloadLease { activeLease = nil }
                    #endif
                    await waiting()
                }
                try await Task.sleep(for: pollInterval)
            }
        }
    }

    /// A download or a search lookup may have taken time since the user
    /// chose this PDF. Verify the exact version before giving it to the reader.
    func validateForReading(_ lease: PDFFileLease, sha256 digest: String) async throws {
        try Task.checkCancellation()
        guard lease.byteCount <= maximumPDFBytes else { throw FolderError.tooLargeToRead }
        guard lease.folder.canReadRoot else { throw FolderError.accessLost }
        do {
            guard activeLease === lease.folder,
                  try await contentMatches(lease, sha256: digest),
                  activeLease === lease.folder else { throw FolderError.readerChanged }
        } catch where Self.permissionDenied(error) {
            throw lease.folder.canReadRoot ? FolderError.fileAccessDenied : FolderError.accessLost
        }
        if Self.readAccessDenied(at: lease.url) {
            throw lease.folder.canReadRoot ? FolderError.fileAccessDenied : FolderError.accessLost
        }
    }

    private static func permissionDenied(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .fileReadNoPermission { return true }
        if let posix = error as? POSIXError { return posix.code == .EACCES || posix.code == .EPERM }
        return false
    }

    /// PDFKit returns nil for both access errors and malformed documents.
    /// Probe without reading bytes, following a final link or blocking on
    /// a FIFO. The lease checks the parent directories. O_NOFOLLOW_ANY
    /// would reject the system's own /var alias before reaching the file.
    nonisolated static func readAccessDenied(at url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errno == EACCES || errno == EPERM }
        Darwin.close(fd)
        return false
    }

    /// Warm opens reuse only a proof of this exact file. A cold read leaves
    /// the folder actor available for other requests, just like a scan.
    func contentMatches(_ lease: PDFFileLease, sha256 digest: String) async throws -> Bool {
        guard isUnchanged(lease) else { return false }
        if let verified = verifiedFiles[lease.relativePath], verified.stamp == lease.stamp {
            return verified.digest == digest
        }
        let reading = await contentsHash(of: lease.url)
        try Task.checkCancellation()
        guard isUnchanged(lease) else { return false }
        let actual = try reading.get()
        // An older reader can outlive a folder change. Its proof must
        // never be cached against the new selection's relative paths.
        if activeLease === lease.folder {
            verifiedFiles[lease.relativePath] = (lease.stamp, actual)
            proofsChanged = true
        }
        return actual == digest
    }

    /// False once the file has been saved again, replaced, or removed since it was opened.
    func isUnchanged(_ lease: PDFFileLease) -> Bool {
        lease.folder.stillContains(lease.url, in: lease.parent) && Self.measure(lease.url) == lease.stamp
    }

    /// Only the file and directory identities matter for a request. A
    /// provider can change the size and timestamps as the download proceeds.
    fileprivate struct DownloadTarget: Equatable, Sendable {
        let parent: DirectoryID
        let device: Int32
        let inode: UInt64
        let marker: String?

        init?(_ stamp: PDFFileStamp?, parent: DirectoryID, marker: String? = nil) {
            guard let stamp else { return nil }
            self.parent = parent
            device = stamp.device
            inode = stamp.inode
            self.marker = marker
        }

        func matches(_ url: URL) -> Bool {
            let source: URL
            if let marker {
                // Older iCloud placeholders stand for an absent logical
                // filename. Never use one to request a newly arrived item.
                var info = stat()
                guard lstat(url.path, &info) != 0, errno == ENOENT else { return false }
                source = url.deletingLastPathComponent().appendingPathComponent(marker)
            } else { source = url }
            guard let stamp = PDFFolder.measure(source) else { return false }
            return stamp.device == device && stamp.inode == inode
        }
    }

    struct DownloadList: Sendable {
        let folderID: UUID
        fileprivate var targets: [String: DownloadTarget] = [:]

        func stillLists(_ path: String, from previous: Self) -> Bool {
            folderID == previous.folderID && targets[path] == previous.targets[path]
        }
    }

    struct DownloadResult: Sendable {
        var accepted = Set<String>()
        var refused = Set<String>()
    }

    /// Use exactly the choice that supplied the waiting list, even if a new
    /// folder happens to contain the same names.
    func requestDownloads(relativePaths: [String], from list: DownloadList) throws -> DownloadResult {
        let folder = try folderLease()
        guard folder.id == list.folderID else { throw FolderError.superseded }
        var result = DownloadResult()
        for path in relativePaths {
            guard PDFLibraryPath.isValid(path) else { result.refused.insert(path); continue }
            let url = PDFLibraryPath.components(of: path).reduce(folder.rootURL) { $0.appendingPathComponent($1) }
            guard let target = list.targets[path], folder.stillContains(url, in: target.parent), target.matches(url) else {
                result.refused.insert(path)
                continue
            }
            do {
                try services.requestDownload(url)
                result.accepted.insert(path)
            } catch { result.refused.insert(path) }
        }
        return result
    }

    // MARK: Adding

    /// Reuse a complete scan for a fresh share only in a flat, locally
    /// available folder. A directory timestamp alone misses in-place edits.
    private struct ShareWindow {
        let id = UUID()
        var root: PDFFileStamp
        var entryCount: UInt32
        var files: [String: PDFFileStamp]
    }

    /// Every entry must be accounted for. An untracked file could become
    /// a PDF during a copy without changing the number of directory entries.
    private static func entryCount(_ directory: URL) -> UInt32? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.dirattr = attrgroup_t(ATTR_DIR_ENTRYCOUNT)
        var result = (length: UInt32(0), count: UInt32(0))
        let size = MemoryLayout.size(ofValue: result)
        guard getattrlist(directory.path, &attributes, &result, size, UInt32(FSOPT_NOFOLLOW)) == 0,
              result.length == size else { return nil }
        return result.count
    }

    func beginShare(in lease: PDFFolderLease) -> UUID? {
        guard lease === activeLease, let root = flatScanRoot,
              let count = Self.entryCount(lease.rootURL), count == verifiedFiles.count else { return nil }
        flatScanRoot = nil
        shareWindow = ShareWindow(root: root, entryCount: count, files: verifiedFiles.mapValues(\.stamp))
        return shareWindow?.id
    }

    func endShare(_ id: UUID) {
        if shareWindow?.id == id { shareWindow = nil }
    }

    /// Inside write coordination, compare just the known names and stat
    /// fields. Do not enumerate, open PDFs, request downloads or hash again.
    private func validateShare(_ id: UUID, in lease: PDFFolderLease) throws {
        guard let window = shareWindow, window.id == id,
              Self.measure(lease.rootURL, directory: true) == window.root else { throw FolderError.scanChanged }
        let fd = Darwin.open(lease.rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw FolderError.accessLost }
        defer { Darwin.close(fd) }
        for (name, expected) in window.files {
            try Task.checkCancellation()
            var info = stat()
            guard !name.contains("/"), fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, Self.stamp(info) == expected else { throw FolderError.scanChanged }
        }
        guard Self.measure(lease.rootURL, directory: true) == window.root else { throw FolderError.scanChanged }
    }

    /// A new file can wait through a whole scan between identification and copying.
    /// Keep the proof with its URL, without keeping a file or security scope open.
    struct ImportSource: Sendable {
        let url: URL
        let digest: String
        fileprivate let stamp: PDFFileStamp
    }

    func identify(_ file: URL) async throws -> ImportSource {
        let stamp = try checkedStamp(of: file)
        let digest = try await contentsHash(of: file).get()
        try Task.checkCancellation()
        guard Self.measure(file) == stamp else { throw FolderError.sourceChanged }
        return ImportSource(url: file, digest: digest, stamp: stamp)
    }

    func digest(of file: URL) async throws -> String {
        try await identify(file).digest
    }

    private func checkedStamp(of file: URL) throws -> PDFFileStamp {
        guard let stamp = Self.measure(file) else { throw FolderError.notAPDF }
        guard stamp.byteCount <= maximumPDFBytes else { throw FolderError.tooLarge(maximumPDFBytes) }
        return stamp
    }

    /// The regular file at a library path, inside the chosen folder and reached through no symbolic link.
    private func locate(_ relativePath: String) throws -> (folder: PDFFolderLease, url: URL) {
        guard PDFLibraryPath.isValid(relativePath) else { throw FolderError.outsideFolder }
        let folder = try folderLease()
        let url = PDFLibraryPath.components(of: relativePath).reduce(folder.rootURL) { $0.appendingPathComponent($1) }
        // A symbolic link along the way could lead out of the folder the user chose.
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.pathComponents.starts(with: folder.rootURL.pathComponents),
              resolved.path == url.standardizedFileURL.path else { throw FolderError.outsideFolder }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { throw FolderError.notAPDF }
        return (folder, url)
    }

    // MARK: Changes the user asks for by name

    /// An inverse is valid only for this selection and the actual file after the move.
    /// Keep the identity of the original directory without keeping a security scope alive.
    struct FileUndo: Sendable {
        let relativePath: String
        fileprivate let selection: UUID
        fileprivate let source: URL
        fileprivate let stamp: PDFFileStamp
        fileprivate let parent: DirectoryID
    }

    struct DirectoryID: Codable, Equatable, Sendable {
        let device: Int32
        let inode: UInt64

        init?(descriptor: Int32) {
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }

        init?(_ url: URL) {
            var info = stat()
            guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path,
                  lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private static func inverse(in folder: PDFFolderLease, path: String, source: URL,
                                parent: DirectoryID, original: PDFFileStamp) -> FileUndo? {
        guard let stamp = measure(source),
              stamp.device == original.device, stamp.inode == original.inode else { return nil }
        return FileUndo(relativePath: path, selection: folder.id, source: source, stamp: stamp, parent: parent)
    }

    /// A file name or library path as a volume that ignores capitals compares it, as most
    /// volumes do: two that differ only in capitals name the same file there.
    static func caseFolded(_ name: String) -> String {
        name.folding(options: [.caseInsensitive], locale: nil)
    }

    /// A dangling link occupies its name too. On older iCloud volumes a
    /// placeholder can be the only directory entry for an existing PDF.
    private static func nameTaken(at destination: URL) throws -> Bool {
        var info = stat()
        if lstat(destination.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let marker = destination.deletingLastPathComponent()
            .appendingPathComponent("." + destination.lastPathComponent + ".icloud")
        if lstat(marker.path, &info) == 0 { return true }
        guard errno == ENOENT || errno == ENAMETOOLONG else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return false
    }

    /// The library path a PDF has after its file is renamed to `name`. The file stays in
    /// its own folder and keeps its extension as written; ".pdf" typed at the end of
    /// `name` is not doubled. Throws `invalidName` for a name a file cannot have.
    static func renamedPath(of relativePath: String, to name: String) throws -> String {
        var stem = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if stem.lowercased().hasSuffix(".pdf") {
            stem = String(stem.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !stem.isEmpty, stem.unicodeScalars.first != ".", stem.utf8.count <= 240,
              !stem.unicodeScalars.contains(where: {
                  $0 == "/" || $0 == "\\" || $0 == ":" || $0 == "\0" || CharacterSet.newlines.contains($0)
              }) else { throw FolderError.invalidName }
        var components = PDFLibraryPath.components(of: relativePath)
        guard let oldName = components.popLast() else { throw FolderError.invalidName }
        components.append(stem + String(oldName.suffix(4)))
        let path = components.joined(separator: "/")
        guard PDFLibraryPath.isValid(path) else { throw FolderError.invalidName }
        return path
    }

    /// The action belongs to the selection that supplied the library. A new
    /// selection can reach this actor before the store hears about it, and
    /// the file or its parent can be replaced while coordination is pending.
    private func changeFile(_ expected: Fingerprint, folderID: UUID,
                            _ change: (PDFFolderLease, URL, DirectoryID, PDFFileStamp) throws -> FileUndo?) async throws -> FileUndo? {
        guard activeLease?.id == folderID else { throw FolderError.staleFileAction }
        // The file can change before the watcher has requested another scan.
        // Never act on the current occupant of a previously confirmed name.
        let relativePath = expected.relativePath
        let file: PDFFileLease
        do { file = try open(relativePath: relativePath, requestingDownload: false) }
        catch FolderError.notDownloaded { throw FolderError.staleFileAction }
        let folder = file.folder, url = file.url, parent = file.parent, original = file.stamp
        guard let root = folder.directoryID, folder.id == folderID,
              file.byteCount <= maximumPDFBytes, file.byteCount == expected.byteCount,
              file.modifiedAt == expected.modifiedAt,
              verifiedFiles[relativePath].map({ $0.stamp == original }) ?? true,
              try await contentMatches(file, sha256: expected.sha256),
              activeLease === folder else { throw FolderError.staleFileAction }
        let directory = url.deletingLastPathComponent()
        var result: Result<FileUndo?, Error>?
        services.coordinateWriting(folder.rootURL) {
            result = Result {
                guard DirectoryID(folder.rootURL) == root, DirectoryID(directory) == parent,
                      Self.measure(url) == original else { throw FolderError.staleFileAction }
                return try change(folder, url, parent, original)
            }
        }
        guard let result else { throw FolderError.accessLost }
        let inverse = try result.get()
        verifiedFiles[relativePath] = nil
        proofsChanged = true
        return inverse
    }

    /// Renames one PDF where it lives, because the user asked for that name. It stays in
    /// its own folder and keeps the extension as written. Nothing is ever replaced.
    func rename(_ expected: Fingerprint, to name: String, folderID: UUID, undo: FileUndo?) async throws -> FileUndo? {
        let relativePath = expected.relativePath
        let newPath = try Self.renamedPath(of: relativePath, to: name)
        guard newPath != relativePath else { return nil }
        let inverse = try await changeFile(expected, folderID: folderID) { folder, url, parent, original in
            let destination = url.deletingLastPathComponent().appendingPathComponent(PDFLibraryPath.filename(of: newPath))
            if let undo {
                guard undo.selection == folder.id, undo.relativePath == relativePath,
                      undo.source.path == url.path, undo.parent == parent, undo.stamp == original else {
                    throw FolderError.staleUndo
                }
            }
            // On most volumes a change of capitals alone names the same file.
            let sameButForCase = newPath.compare(relativePath, options: .caseInsensitive) == .orderedSame
            if !sameButForCase || Self.measure(destination) != original,
               try Self.nameTaken(at: destination) { throw FolderError.nameTaken }
            // Fails rather than replaces if the name was taken a moment ago.
            try FileManager.default.moveItem(at: url, to: destination)
            return Self.inverse(in: folder, path: newPath, source: destination, parent: parent, original: original)
        }
        verifiedFiles[newPath] = nil
        return inverse
    }

    /// Moves one PDF to the Trash, because the user asked for that. The user can put it
    /// back from there; Sheaf never removes a file outright.
    /// Offer Undo only when the system tells us where the same file went.
    @discardableResult
    func trash(_ expected: Fingerprint, folderID: UUID) async throws -> FileUndo? {
        let trash = services.trash
        return try await changeFile(expected, folderID: folderID) { folder, url, parent, original in
            guard let source = try trash(url) else { return nil }
            return Self.inverse(in: folder, path: expected.relativePath, source: source, parent: parent, original: original)
        }
    }

    /// Puts back a PDF this app moved to the Trash, at the place it was taken from,
    /// because the user chose Undo. A file that has taken its place since is never replaced.
    func putBack(_ undo: FileUndo) throws {
        let relativePath = undo.relativePath
        guard PDFLibraryPath.isValid(relativePath) else { throw FolderError.notAPDF }
        let folder = try folderLease()
        guard undo.selection == folder.id else { throw FolderError.staleUndo }
        let destination = PDFLibraryPath.components(of: relativePath).reduce(folder.rootURL) { $0.appendingPathComponent($1) }
        var result: Result<Void, Error>?
        services.coordinateWriting(folder.rootURL) {
            result = Result {
                guard try !Self.nameTaken(at: destination) else { throw FolderError.nameTaken }
                guard let root = folder.directoryID, DirectoryID(folder.rootURL) == root,
                      DirectoryID(destination.deletingLastPathComponent()) == undo.parent,
                      Self.measure(undo.source) == undo.stamp else { throw FolderError.staleUndo }
                // Fails rather than replaces if the name was taken a moment ago.
                try FileManager.default.moveItem(at: undo.source, to: destination)
            }
        }
        guard let result else { throw FolderError.accessLost }
        try result.get()
        verifiedFiles[relativePath] = nil
        proofsChanged = true
    }

    /// Copies a PDF the user shared or scanned into the top of the folder, under a
    /// name that is not in use. This is the only way Sheaf writes to the folder,
    /// and it never replaces a file. Returns the new file's library path.
    ///
    /// `heldNames` are the library's paths at the top of the folder, folded by
    /// `caseFolded(_:)`. A name a record holds is in use even when no file has it, such
    /// as that of a PDF moved to the Trash: its file can come back, and a new PDF under
    /// its name would be taken for it and get everything the user wrote about it.
    func add(from source: ImportSource, to folder: PDFFolderLease, suggestedName: String,
             heldNames: Set<String>, share: UUID? = nil) throws -> String {
        // A scan can restart in a newly chosen folder. An import cannot.
        guard activeLease === folder else { throw FolderError.destinationChanged }
        guard folder.stillAtRoot else {
            activeLease = nil
            throw FolderError.accessLost
        }
        // Hidden while it is being written, so a scan never sees half a file.
        let incoming = folder.rootURL.appendingPathComponent(".sheaf-incoming-" + UUID().uuidString + ".pdf")
        var result: Result<String, Error>?
        services.coordinateWriting(folder.rootURL) {
            result = Result {
                try Task.checkCancellation()
                guard folder.stillAtRoot else { throw FolderError.accessLost }
                if let share { try validateShare(share, in: folder) }
                guard try checkedStamp(of: source.url) == source.stamp else { throw FolderError.sourceChanged }
                try FileManager.default.copyItem(at: source.url, to: incoming)
                do {
                    // Reject a revision change even when the new bytes have the same length.
                    let staged = try checkedStamp(of: incoming)
                    guard staged.byteCount == source.stamp.byteCount, Self.measure(source.url) == source.stamp else {
                        throw FolderError.sourceChanged
                    }
                    try Task.checkCancellation()
                    var stem = Self.safeStem(suggestedName)
                    for attempt in 1...1_000 {
                        let suffix = attempt == 1 ? ".pdf" : " \(attempt).pdf"
                        // A later number can need another byte. Shorten by whole
                        // characters only, keeping as much of the first name as fits.
                        while stem.utf8.count + suffix.utf8.count > IntakeEnvelope.maximumFilenameBytes {
                            stem.removeLast()
                            stem = Self.trimmedStem(stem)
                        }
                        let name = stem + suffix
                        let destination = folder.rootURL.appendingPathComponent(name)
                        guard !heldNames.contains(Self.caseFolded(name)),
                              try !Self.nameTaken(at: destination) else { continue }
                        // Fails rather than replaces if the name was taken a moment ago.
                        guard folder.stillAtRoot else { throw FolderError.accessLost }
                        try FileManager.default.moveItem(at: incoming, to: destination)
                        if share != nil {
                            // Once published, always return the path for its receipt.
                            // A missing proof only ends the optimization.
                            if let root = Self.measure(folder.rootURL, directory: true), let file = Self.measure(destination),
                               file.device == staged.device, file.inode == staged.inode, file.byteCount == staged.byteCount,
                               file.modifiedSeconds == staged.modifiedSeconds, file.modifiedNanoseconds == staged.modifiedNanoseconds,
                               let count = Self.entryCount(folder.rootURL), count > 0, shareWindow?.entryCount == count - 1 {
                                shareWindow?.root = root
                                shareWindow?.entryCount = count
                                shareWindow?.files[name] = file
                            } else { shareWindow = nil }
                        }
                        return name
                    }
                    throw FolderError.noFreeName
                } catch {
                    // Never remove a same-named entry in an unrelated directory.
                    if folder.stillAtRoot { try? FileManager.default.removeItem(at: incoming) }
                    throw error
                }
            }
        }
        guard let result else { throw FolderError.accessLost }
        return try result.get()
    }

    private static func safeStem(_ name: String) -> String {
        var stem = name
        if stem.lowercased().hasSuffix(".pdf") { stem = String(stem.dropLast(4)) }
        let scalars = stem.unicodeScalars.filter {
            IntakeEnvelope.isAllowedInFilename($0) && !CharacterSet.newlines.contains($0)
        }.map { $0 == ":" ? "." : $0 }
        let cleaned = String(String.UnicodeScalarView(scalars))
        return trimmedStem(String(cleaned.prefix(120)))
    }

    private static func trimmedStem(_ name: String) -> String {
        let stem = name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return stem.isEmpty ? "Shared PDF" : stem
    }

    // MARK: Helpers

    /// Read fresh on every call; a URL's own resource values can be cached.
    fileprivate static func measure(_ url: URL, directory: Bool = false) -> PDFFileStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG) else { return nil }
        return stamp(info)
    }

    fileprivate static func stamp(_ info: stat) -> PDFFileStamp {
        return PDFFileStamp(device: info.st_dev, inode: info.st_ino, byteCount: info.st_size,
                            modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
                            modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                            changedSeconds: Int64(info.st_ctimespec.tv_sec),
                            changedNanoseconds: Int64(info.st_ctimespec.tv_nsec))
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The folder's name as Files and Finder show it, which is not always the last
    /// part of its path: iCloud Drive's own folder is "com~apple~CloudDocs" there,
    /// and a folder whose name ends ".localized" is shown without that ending.
    /// When the system gives no name, the last part of the path is used.
    static func shownName(of folder: URL) -> String {
        let name = (try? folder.resourceValues(forKeys: [.localizedNameKey]))?.localizedName ?? ""
        return name.isEmpty ? folder.lastPathComponent : name
    }

    /// What Settings says under a PDF the scan found but could not record. A
    /// backslash is allowed in a file or folder name but not in a library path, so
    /// that case names the cause, what to do, and what waits until then: the scan
    /// stays incomplete. Any other error keeps its own words.
    static func unrecordableMessage(for relativePath: String, error: any Error) -> String {
        guard relativePath.unicodeScalars.contains("\\") else { return error.localizedDescription }
        return "Sheaf can’t add this PDF because its name, or a folder it is in, contains a backslash (\\). " +
            "Rename it in Files or Finder. Until then Sheaf can’t tell which other PDFs were moved or removed."
    }

    static func placeholderOriginalName(_ name: String) -> String? {
        guard name.unicodeScalars.first == ".", name.lowercased().hasSuffix(".pdf.icloud") else { return nil }
        let original = String(name.unicodeScalars.dropFirst().dropLast(".icloud".count))
        return original.count > ".pdf".count ? original : nil
    }

    /// A library normally creates this directory before constructing its
    /// folder actor. A standalone folder can first create it on selection.
    private func openSupportDirectory() throws -> Int32? {
        let parent = configurationURL.deletingLastPathComponent()
        let fd = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT, supportDirectoryID == nil { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard let actual = DirectoryID(descriptor: fd), supportDirectoryID == nil || actual == supportDirectoryID else {
            Darwin.close(fd)
            throw POSIXError(.ESTALE)
        }
        supportDirectoryID = actual
        return fd
    }

    /// Never recurse into a directory that happens to occupy a JSON name.
    /// A link, even a dangling one, is removed without following its target.
    private func removeSavedEntry(_ file: URL) throws {
        guard let directory = try openSupportDirectory() else { return }
        defer { Darwin.close(directory) }
        guard unlinkat(directory, file.lastPathComponent, 0) == 0 || errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func readSavedEntry(_ file: URL, maximumBytes: Int) throws -> Data? {
        guard let directory = try openSupportDirectory() else { return nil }
        defer { Darwin.close(directory) }
        let fd = openat(directory, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        return try IntakeValidation.readData(from: handle, maximumBytes: maximumBytes)
    }

    /// Create and install the private file in the same verified directory.
    /// A rename replaces a dangling link itself and cannot overwrite a directory.
    private func writeSavedEntry(_ data: Data, to file: URL) throws {
        guard let directory = try openSupportDirectory() else { throw FolderError.invalidConfiguration }
        defer { Darwin.close(directory) }
        let temporary = "." + UUID().uuidString + ".tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var installed = false
        defer { if !installed { unlinkat(directory, temporary, 0) } }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameat(directory, temporary, directory, file.lastPathComponent) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        installed = true
    }

    private func configuration() throws -> Configuration? {
        // Only an absent entry means no choice. Unreadable data and a
        // redirected library need the usual recovery message.
        do {
            guard let data = try readSavedEntry(configurationURL, maximumBytes: Self.maximumConfigurationBytes) else { return nil }
            let configuration = try JSONDecoder().decode(Configuration.self, from: data)
            guard configuration.version == 1, !configuration.bookmark.isEmpty else { throw FolderError.invalidConfiguration }
            return configuration
        } catch { throw FolderError.invalidConfiguration }
    }

    private func persist(_ configuration: Configuration) throws {
        let data = try JSONEncoder().encode(configuration)
        guard !configuration.bookmark.isEmpty, data.count <= Self.maximumConfigurationBytes else {
            throw FolderError.invalidConfiguration
        }
        if supportDirectoryID == nil {
            try FileManager.default.createDirectory(at: configurationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try writeSavedEntry(data, to: configurationURL)
    }
}

// MARK: - Apple file services

extension PDFFolderFileServices {
    /// Security-scoped bookmarks, iCloud Drive availability, and coordinated reads.
    static let system = PDFFolderFileServices(
        makeBookmark: { url in
            #if os(macOS)
            return try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            #else
            return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            #endif
        },
        resolveBookmark: { data in
            var stale = false
            #if os(macOS)
            let url: URL
            do {
                url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            } catch {
                // The folder's access was granted to the app as it was signed then. A build
                // signed differently (a renamed development build) cannot use that grant, but
                // the bookmark still names the folder. Outside the sandbox that is enough to
                // read it; inside, the folder cannot be read and the caller reports lost access.
                // Reporting it stale has the caller save a bookmark this build can use.
                url = try URL(resolvingBookmarkData: data, options: [.withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
                stale = true
            }
            #else
            let url = try URL(resolvingBookmarkData: data, options: [.withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            #endif
            return (url, stale)
        },
        beginAccess: { $0.startAccessingSecurityScopedResource() },
        endAccess: { $0.stopAccessingSecurityScopedResource() },
        isDownloaded: { url in
            let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            guard values.isUbiquitousItem == true else { return true }
            // Sheaf reads the bytes on this device, including a downloaded local
            // revision while iCloud has a newer one pending. A later scan detects
            // the provider's replacement; reading never waits for synchronization.
            return values.ubiquitousItemDownloadingStatus == .current ||
                values.ubiquitousItemDownloadingStatus == .downloaded
        },
        requestDownload: { try FileManager.default.startDownloadingUbiquitousItem(at: $0) },
        sha256: { url in
            guard url.isFileURL, let expected = PDFFolder.measure(url) else { throw PDFFolder.FolderError.notAPDF }
            guard expected.byteCount <= DocumentLimits.maximumPDFBytes else { throw PDFFolder.FolderError.tooLargeToRead }
            var coordinationError: NSError?
            var result: Result<String, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readable in
                result = Result {
                    // The provider can change the path while coordination is
                    // pending. Check the opened file and bound even a growing read.
                    let fd = Darwin.open(readable.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    defer { try? handle.close() }
                    var info = stat()
                    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                          PDFFolder.stamp(info) == expected else { throw PDFFolder.FolderError.sourceChanged }
                    var hash = SHA256()
                    var remaining = expected.byteCount
                    while remaining > 0 {
                        try Task.checkCancellation()
                        // Each chunk is released before the next is read, whatever the file's size.
                        try autoreleasepool {
                            guard let chunk = try handle.read(upToCount: Int(min(remaining, 1_048_576))),
                                  !chunk.isEmpty else { throw PDFFolder.FolderError.sourceChanged }
                            hash.update(data: chunk)
                            remaining -= Int64(chunk.count)
                        }
                    }
                    guard fstat(fd, &info) == 0, PDFFolder.stamp(info) == expected else {
                        throw PDFFolder.FolderError.sourceChanged
                    }
                    return hash.finalize().map { String(format: "%02x", $0) }.joined()
                }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw CocoaError(.fileReadUnknown) }
            return try result.get()
        },
        coordinateWriting: { folder, change in
            var coordinationError: NSError?
            // If coordination itself fails, `change` does not run and the caller reports it.
            NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &coordinationError) { _ in
                change()
            }
        },
        trash: {
            var trashed: NSURL?
            try FileManager.default.trashItem(at: $0, resultingItemURL: &trashed)
            return trashed as URL?
        })
}
