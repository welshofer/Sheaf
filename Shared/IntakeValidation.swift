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
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw ValidationError.unsafeFile }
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
        guard try regularFileSize(of: handle) <= maximumBytes else { throw ValidationError.manifestTooLarge }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw ValidationError.manifestTooLarge }
        return data
    }

    private static func openWithoutFollowingLinks(_ url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == EACCES || errno == EPERM { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES) }
            throw ValidationError.unsafeFile
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func regularFileSize(of handle: FileHandle) throws -> Int64 {
        var values = stat()
        guard fstat(handle.fileDescriptor, &values) == 0,
              values.st_mode & S_IFMT == S_IFREG, values.st_size >= 0 else { throw ValidationError.unsafeFile }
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
