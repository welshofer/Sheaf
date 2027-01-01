import Foundation
import Darwin
import SheafCore

struct IntakeReviewItem: Identifiable, Sendable {
    enum Source: Sendable { case quarantine, unpublishedShare }
    let id: UUID
    let reason: String
    let canRetry: Bool
    var source = Source.quarantine
    /// The kept folder, so the user can save its files before discarding the batch.
    var url: URL? = nil
}

/// Invalid published batches are retained outside the active inbox, so they
/// cannot repeatedly block healthy captures. No queued originals are deleted.
actor IntakeQueue {
    let root: URL
    private var reviewRoot: URL { root.appendingPathComponent(".Review", isDirectory: true) }
    private struct Receipt: Codable {
        let originalName: String
        let reason: String
        var recordedCopies: Int? = nil
        /// Set when the user discarded the batch from Capture Recovery. The files
        /// stay in place; the entry simply stops asking for review.
        var discardedAt: Date? = nil
    }

    init(root: URL) { self.root = root }

    func folders() throws -> [URL] {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try IntakeValidation.requireDirectory(root)
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    }

    func validate(_ folder: URL) throws -> IntakeValidation.Batch {
        guard folder.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL,
              let id = UUID(uuidString: folder.lastPathComponent) else { throw IntakeValidation.ValidationError.wrongIdentity }
        try IntakeValidation.requireDirectory(root)
        return try IntakeValidation.read(folder: folder, expectedID: id)
    }

    /// A retryable failure before publication. A failure moving an unsafe batch
    /// into quarantine still propagates separately and stops the drain.
    struct BatchReadError: Error {
        let reason: String
    }

    /// Only a known problem with the batch warrants taking it out of the inbox.
    /// Cancellation and read failures leave it in place for the next activation.
    func batchForImport(_ folder: URL) throws -> IntakeValidation.Batch? {
        do {
            return try validate(folder)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            guard error is IntakeValidation.ValidationError || error is IntakeEnvelope.IntakeError else {
                throw BatchReadError(reason: error.localizedDescription)
            }
            try quarantine(folder, reason: error.localizedDescription)
            return nil
        }
    }

    struct BatchCleanupError: Error {
        let reason: String
    }

    /// The caller has committed every attachment. Directory removal stays off
    /// the main actor, including large batches delivered by file providers.
    func acknowledge(_ folder: URL) throws {
        guard folder.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL,
              UUID(uuidString: folder.lastPathComponent) != nil else { throw IntakeValidation.ValidationError.wrongIdentity }
        try IntakeValidation.requireDirectory(root)
        try IntakeValidation.requireDirectory(folder)
        do {
            try FileManager.default.removeItem(at: folder)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Keep the receipt even if only part of the batch could be removed.
            throw BatchCleanupError(reason: error.localizedDescription)
        }
        // Nothing is left to retry, so the list of its added files goes too.
        if let list = try? addedList(for: folder) { try? FileManager.default.removeItem(at: list) }
    }

    // MARK: Files already added

    /// One file of a batch that is already in the user's folder: its name in the
    /// batch, the library path it was copied to, and the SHA-256 of the PDF that
    /// was copied (for a shared image, of the PDF made from it).
    struct AddedFile: Codable, Equatable, Sendable {
        let name: String
        let path: String
        let sha256: String
        // An old receipt proves publication only. A completed attachment must
        // never add its note again, even if the user later edits or moves it.
        var noteSaved: Bool? = nil
        var originalFile: FileIdentity? = nil
        // Absent on older receipts. A pathname and digest can recur in a different folder.
        var destination: PDFFolder.DirectoryID? = nil

        struct FileIdentity: Codable, Equatable, Sendable {
            let device: Int32
            let inode: UInt64
        }
    }

    /// A batch's list of added files is hidden in the inbox root. Inside the
    /// batch folder it would fail validation, and unhidden beside it it would be
    /// taken for a batch.
    private func addedList(for folder: URL) throws -> URL {
        guard folder.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL,
              UUID(uuidString: folder.lastPathComponent) != nil else { throw IntakeValidation.ValidationError.wrongIdentity }
        try IntakeValidation.requireDirectory(root)
        return root.appendingPathComponent("." + folder.lastPathComponent + ".added.json")
    }

    private enum ProgressError: Error { case inconsistent }

    /// Only a batch with no receipt starts from scratch. Replaying even one
    /// unreadable entry could recreate a PDF the user has since removed.
    func addedFiles(for folder: URL, filenames: [String]? = nil) throws -> [AddedFile] {
        let list = try addedList(for: folder)
        var info = stat()
        guard lstat(list.path, &info) == 0 else {
            if errno == ENOENT { return [] }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let data = try IntakeValidation.readData(list, maximumBytes: 1_048_576)
        let files = try JSONDecoder().decode([AddedFile].self, from: data)
        let names = Set(files.map(\.name))
        guard !files.isEmpty, files.count <= IntakeEnvelope.maximumAttachments, names.count == files.count,
              files.allSatisfy({ PDFLibraryPath.isValid($0.path) && PDFLibraryPath.isDigest($0.sha256) }) else {
            throw ProgressError.inconsistent
        }
        if let filenames, !names.isSubset(of: filenames) { throw ProgressError.inconsistent }
        return files
    }

    /// Records that one file of this batch is in the user's folder. Call it as
    /// soon as the file is copied, before the next file is tried.
    func noteAdded(_ file: AddedFile, for folder: URL) throws {
        let list = try addedList(for: folder)
        var files = try addedFiles(for: folder).filter { $0.name != file.name }
        files.append(file)
        try JSONEncoder().encode(files).write(to: list, options: .atomic)
    }

    func quarantine(_ folder: URL, reason: String) throws {
        guard folder.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL,
              !folder.lastPathComponent.hasPrefix(".") else { throw IntakeValidation.ValidationError.wrongIdentity }
        try IntakeValidation.requireDirectory(root)
        try FileManager.default.createDirectory(at: reviewRoot, withIntermediateDirectories: true)
        try IntakeValidation.requireDirectory(reviewRoot)
        let destination = reviewRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let count = try? addedFiles(for: folder).count
        let receipt = Receipt(originalName: folder.lastPathComponent, reason: String(reason.prefix(2_000)),
                              recordedCopies: count)
        try JSONEncoder().encode(receipt).write(to: destination.appendingPathComponent("reason.json"), options: .atomic)
        // Moving a symlink preserves the link itself; inspection never follows it.
        try FileManager.default.moveItem(at: folder, to: destination.appendingPathComponent("batch"))
        // Only move the progress file once the batch is out of circulation.
        // A failed move leaves the original receipt intact and hidden.
        if let list = try? addedList(for: folder) {
            try? FileManager.default.moveItem(at: list, to: destination.appendingPathComponent("progress.json"))
        }
    }

    struct HeldShare: Identifiable, Sendable {
        let id: UUID
        let message: String
        let recordedCopies: Int?
    }

    /// Only already quarantined batches. A hidden staging directory may still
    /// belong to the extension. Never display a provider's raw error or path.
    func heldShares() throws -> [HeldShare] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        try IntakeValidation.requireDirectory(root)
        guard FileManager.default.fileExists(atPath: reviewRoot.path) else { return [] }
        try IntakeValidation.requireDirectory(reviewRoot)
        let folders = try FileManager.default.contentsOfDirectory(at: reviewRoot, includingPropertiesForKeys: nil)
        return folders.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { folder -> HeldShare? in
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            let receipt = try? readReceipt(folder)
            guard receipt?.discardedAt == nil else { return nil }
            let message: String
            switch receipt?.reason {
            case IntakeValidation.ValidationError.unlistedFiles.localizedDescription:
                message = "The files didn’t match the list of shared attachments."
            case IntakeEnvelope.IntakeError.batchTooLarge.localizedDescription,
                 IntakeValidation.ValidationError.attachmentTooLarge.localizedDescription:
                message = "The share exceeded the size limit."
            case IntakeValidation.ValidationError.unsafeFile.localizedDescription:
                message = "An attachment was missing or couldn’t be opened safely."
            default:
                message = "Sheaf couldn’t verify this share."
            }
            return HeldShare(id: id, message: message, recordedCopies: receipt?.recordedCopies)
        }
    }

    func reviewItems() throws -> [IntakeReviewItem] {
        var items = try unpublishedShares()
        guard FileManager.default.fileExists(atPath: reviewRoot.path) else { return items }
        try IntakeValidation.requireDirectory(reviewRoot)
        let quarantined: [IntakeReviewItem] = try FileManager.default.contentsOfDirectory(at: reviewRoot, includingPropertiesForKeys: nil).compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            do {
                let receipt = try readReceipt(folder)
                guard receipt.discardedAt == nil else { return nil }
                return IntakeReviewItem(id: id, reason: receipt.reason, canRetry: receipt.recordedCopies == 0 && UUID(uuidString: receipt.originalName) != nil, url: folder)
            } catch {
                return IntakeReviewItem(id: id, reason: "The review record could not be read. Its files have been kept.", canRetry: false, url: folder)
            }
        }
        items.append(contentsOf: quarantined)
        return items.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private func unpublishedShares() throws -> [IntakeReviewItem] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        try IntakeValidation.requireDirectory(root)
        var items: [IntakeReviewItem] = []
        for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            guard folder.lastPathComponent.hasPrefix("."), let id = UUID(uuidString: String(folder.lastPathComponent.dropFirst())) else { continue }
            do {
                try IntakeValidation.requireDirectory(folder)
                let receipt = folder.appendingPathComponent(".status.json")
                if FileManager.default.fileExists(atPath: receipt.path) {
                    let status = try JSONDecoder().decode(ShareCaptureStatus.self, from: IntakeValidation.readData(receipt, maximumBytes: 16_384))
                    guard status.id == id, (1...IntakeEnvelope.maximumAttachments).contains(status.expectedAttachments),
                          (0...status.expectedAttachments).contains(status.completedAttachments) else { throw IntakeValidation.ValidationError.invalidManifest }
                    // An extension may be active alongside Gather on iPad. Never adopt or
                    // move its staging area; stale receipts only surface a review notice.
                    if status.phase == .saving && status.updatedAt.timeIntervalSinceNow > -15 * 60 { continue }
                    let reason = "Sharing stopped after copying \(status.completedAttachments) of \(status.expectedAttachments) attachments. This batch was not added to Gather. " + (status.message ?? "The share session ended before publication.")
                    items.append(.init(id: id, reason: reason, canRetry: false, source: .unpublishedShare, url: folder))
                } else {
                    _ = try IntakeValidation.read(folder: folder, expectedID: id)
                    items.append(.init(id: id, reason: "All attachments were copied, but the share session ended before publication.", canRetry: true, source: .unpublishedShare, url: folder))
                }
            } catch {
                items.append(.init(id: id, reason: "An unpublished share could not be verified. Its files have been kept for review.", canRetry: false, source: .unpublishedShare, url: folder))
            }
        }
        return items
    }

    private func readReceipt(_ folder: URL) throws -> Receipt {
        try IntakeValidation.requireDirectory(folder)
        return try JSONDecoder().decode(Receipt.self, from: IntakeValidation.readData(folder.appendingPathComponent("reason.json"), maximumBytes: 16_384))
    }

    func retry(_ item: IntakeReviewItem) throws {
        try IntakeValidation.requireDirectory(root)
        if item.source == .unpublishedShare {
            let folder = root.appendingPathComponent("." + item.id.uuidString)
            _ = try IntakeValidation.read(folder: folder, expectedID: item.id)
            try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent(item.id.uuidString))
            return
        }
        try IntakeValidation.requireDirectory(reviewRoot)
        let folder = reviewRoot.appendingPathComponent(item.id.uuidString)
        let receipt = try readReceipt(folder)
        guard receipt.recordedCopies == 0 else { throw ProgressError.inconsistent }
        guard let batchID = UUID(uuidString: receipt.originalName) else { throw IntakeValidation.ValidationError.wrongIdentity }
        let batch = folder.appendingPathComponent("batch")
        _ = try IntakeValidation.read(folder: batch, expectedID: batchID)
        try FileManager.default.moveItem(at: batch, to: root.appendingPathComponent(batchID.uuidString))
        try FileManager.default.removeItem(at: folder)
    }

    /// The user gave up on a share that never published. Its dot-prefixed staging
    /// folder leaves the inbox for `reviewRoot/<uuid>/batch` with the same receipt
    /// shape `quarantine` writes, marked discarded so it stops asking for review.
    /// No attachment is deleted.
    func discardUnpublishedShare(_ item: IntakeReviewItem) throws {
        guard item.source == .unpublishedShare else { throw IntakeValidation.ValidationError.wrongIdentity }
        try IntakeValidation.requireDirectory(root)
        let folder = root.appendingPathComponent("." + item.id.uuidString, isDirectory: true)
        try IntakeValidation.requireDirectory(folder)
        // An extension may still be writing on iPad. Never move a live staging area.
        let status = folder.appendingPathComponent(".status.json")
        if FileManager.default.fileExists(atPath: status.path),
           let receipt = try? JSONDecoder().decode(ShareCaptureStatus.self, from: IntakeValidation.readData(status, maximumBytes: 16_384)),
           receipt.phase == .saving, receipt.updatedAt.timeIntervalSinceNow > -15 * 60 {
            throw IntakeValidation.ValidationError.wrongIdentity
        }
        try FileManager.default.createDirectory(at: reviewRoot, withIntermediateDirectories: true)
        try IntakeValidation.requireDirectory(reviewRoot)
        let destination = reviewRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let receipt = Receipt(originalName: folder.lastPathComponent, reason: String(item.reason.prefix(2_000)), discardedAt: .now)
        try JSONEncoder().encode(receipt).write(to: destination.appendingPathComponent("reason.json"), options: .atomic)
        try FileManager.default.moveItem(at: folder, to: destination.appendingPathComponent("batch"))
    }

    /// Discard any review item. Quarantined batches already live in the review
    /// area, so only their receipt changes; unpublished shares move there first.
    func discard(_ item: IntakeReviewItem) throws {
        if item.source == .unpublishedShare { return try discardUnpublishedShare(item) }
        try IntakeValidation.requireDirectory(root)
        try IntakeValidation.requireDirectory(reviewRoot)
        let folder = reviewRoot.appendingPathComponent(item.id.uuidString, isDirectory: true)
        var receipt: Receipt
        do { receipt = try readReceipt(folder) }
        catch {
            try IntakeValidation.requireDirectory(folder)
            receipt = Receipt(originalName: "", reason: String(item.reason.prefix(2_000)))
        }
        receipt.discardedAt = .now
        try JSONEncoder().encode(receipt).write(to: folder.appendingPathComponent("reason.json"), options: .atomic)
    }

    // MARK: Kept scans

    /// Keeps a copy of one PDF, such as a scan the folder could not take, as a
    /// one-file batch named "0-<name>.pdf", so it is added to the folder when
    /// shared items are next added. The batch is built the way the share
    /// extension builds one: copied into a hidden staging folder with its
    /// manifest, checked, and published by one rename. Nothing is published if
    /// any step fails or the task is cancelled. The file itself is left as it is.
    /// Returns the published batch folder.
    @discardableResult
    func enqueue(file: URL, name: String) throws -> URL {
        try Task.checkCancellation()
        // This is the scanner's own finished PDF. Keep the system's fast
        // same-volume copy, but never ask it to copy a tree or an oversized file.
        let expected = try IntakeValidation.attachmentSize(file, as: .pdf)
        let id = UUID()
        let staging = try IntakeValidation.createStagingDirectory(in: root, id: id)
        let final = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let filename = IntakeEnvelope.attachmentFilename(index: 0, stem: Self.keptStem(name), pathExtension: "pdf")
        do {
            try Task.checkCancellation()
            try FileManager.default.copyItem(at: file, to: staging.appendingPathComponent(filename))
            let envelope = IntakeEnvelope(id: id, context: "", filenames: [filename])
            try JSONEncoder().encode(envelope).write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
            let staged = try IntakeValidation.read(folder: staging, expectedID: id)
            guard staged.byteCount == expected else { throw VerifiedFileCopy.CopyError.sourceChanged }
            // One rename publishes the complete batch; dot-prefixed folders are never drained.
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: staging, to: final)
            return final
        } catch {
            // Only this unpublished copy is removed; the file it came from stays.
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// The stem of a kept scan's batch file name: no path separators, and no control
    /// or format characters but the joiners the manifest accepts. The manifest's own
    /// rule, `IntakeEnvelope.attachmentFilename`, adds its "0-" prefix and ".pdf"
    /// extension and cuts it to fit.
    private static func keptStem(_ name: String) -> String {
        var stem = name.lowercased().hasSuffix(".pdf") ? String(name.dropLast(4)) : name
        stem = String(String.UnicodeScalarView(stem.unicodeScalars.filter(IntakeEnvelope.isAllowedInFilename)))
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? "Scan" : stem
    }
}
