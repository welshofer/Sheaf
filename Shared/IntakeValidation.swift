import Foundation
import Darwin
import UniformTypeIdentifiers
import SheafCore

enum IntakeValidation {
    struct Batch: Sendable {
        let envelope: IntakeEnvelope
        let byteCount: Int64
    }

    static func requireDirectory(_ url: URL) throws {
        // URLs returned from enumeration can carry cached resource values.
        // Check the current directory entry itself, without following a link.
        guard url.isFileURL else { throw ValidationError.unsafeFile }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw pathError(errno) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw ValidationError.unsafeFile }
    }

    /// Only the caller that creates a new staging directory owns its cleanup.
    static func createStagingDirectory(in inbox: URL, id: UUID) throws -> URL {
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try requireDirectory(inbox)
        let staging = inbox.appendingPathComponent("." + id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        return staging
    }

    /// Bound bytes before decoding; inspect an opened no-follow descriptor so a
    /// path substitution cannot turn this into an unbounded or special-file read.
    static func readData(_ url: URL, maximumBytes: Int) throws -> Data {
        let handle = try openWithoutFollowingLinks(url)
        defer { try? handle.close() }
        return try readData(from: handle, maximumBytes: maximumBytes)
    }

    /// The caller can open relative to an already verified directory. It
    /// owns the handle and closes it after this read.
    static func readData(from handle: FileHandle, maximumBytes: Int) throws -> Data {
        let expected = try regularFileSize(of: handle)
        guard expected <= maximumBytes else { throw ValidationError.manifestTooLarge }
        let data = try handle.read(upToCount: Int(expected)) ?? Data()
        // A short or changing read is retryable. Never decode a partial receipt
        // or quarantine a share on the strength of a truncated manifest.
        guard data.count == expected, try regularFileSize(of: handle) == expected else { throw POSIXError(.EIO) }
        return data
    }

    // Only structural problems justify quarantine. In particular a temporary
    // lack of file descriptors, an I/O error or locked files must allow retry.
    private static func pathError(_ code: Int32) -> Error {
        switch code {
        case ENOENT, ENOTDIR, ELOOP, ENXIO: ValidationError.unsafeFile
        default: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private static func openWithoutFollowingLinks(_ url: URL) throws -> FileHandle {
        guard url.isFileURL else { throw ValidationError.unsafeFile }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw pathError(errno) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func regularFileSize(of handle: FileHandle) throws -> Int64 {
        var values = stat()
        guard fstat(handle.fileDescriptor, &values) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard values.st_mode & S_IFMT == S_IFREG, values.st_size >= 0 else { throw ValidationError.unsafeFile }
        return values.st_size
    }

    static func attachmentSize(_ url: URL) throws -> Int64 {
        let type = UTType(filenameExtension: url.pathExtension.lowercased())
        let kind: DocumentKind
        if url.pathExtension.lowercased() == "gatherlink" { kind = .bookmark }
        else if type?.conforms(to: .pdf) == true { kind = .pdf }
        else if type?.conforms(to: .movie) == true { kind = .video }
        else if type?.conforms(to: .image) == true { kind = .image }
        else if type?.conforms(to: .plainText) == true || url.pathExtension.lowercased() == "md" { kind = .text }
        else { throw ValidationError.unsupportedAttachment }
        return try attachmentSize(url, as: kind)
    }

    static func attachmentSize(_ url: URL, as kind: DocumentKind) throws -> Int64 {
        let handle = try openWithoutFollowingLinks(url)
        defer { try? handle.close() }
        let bytes = try regularFileSize(of: handle)
        guard bytes <= DocumentLimits.maximumBytes(for: kind) else { throw ValidationError.attachmentTooLarge }
        return bytes
    }

    static func read(folder: URL, expectedID: UUID) throws -> Batch {
        try requireDirectory(folder)
        let data = try readData(folder.appendingPathComponent("manifest.json"), maximumBytes: IntakeEnvelope.maximumManifestBytes)
        let envelope: IntakeEnvelope
        do { envelope = try JSONDecoder().decode(IntakeEnvelope.self, from: data) }
        catch { throw ValidationError.invalidManifest }
        guard envelope.id == expectedID else { throw ValidationError.wrongIdentity }
        let filenames = try envelope.validatedFilenames()
        let actualNames = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard Set(actualNames) == Set(filenames + ["manifest.json"]) else { throw ValidationError.unlistedFiles }
        var total: Int64 = 0
        for filename in filenames {
            try Task.checkCancellation()
            let bytes = try attachmentSize(folder.appendingPathComponent(filename))
            guard bytes <= IntakeEnvelope.maximumBatchBytes - total else { throw IntakeEnvelope.IntakeError.batchTooLarge }
            total += bytes
        }
        return Batch(envelope: envelope, byteCount: total)
    }

    enum ValidationError: LocalizedError {
        case unsafeFile, manifestTooLarge, invalidManifest, wrongIdentity, unlistedFiles, unsupportedAttachment, attachmentTooLarge
        var errorDescription: String? {
            switch self {
            case .unsafeFile: "A shared path is missing, a symbolic link, or not a regular file or folder."
            case .manifestTooLarge: "The shared manifest exceeds 256 KiB."
            case .invalidManifest: "The shared manifest could not be decoded."
            case .wrongIdentity: "The shared manifest does not match its batch folder."
            case .unlistedFiles: "The shared folder has missing or unlisted attachments."
            case .unsupportedAttachment: "A shared attachment has an unsupported file type."
            case .attachmentTooLarge: DocumentLimits.sizeMessage
            }
        }
    }
}
