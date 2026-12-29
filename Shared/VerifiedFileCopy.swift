import Foundation
import CryptoKit
import Darwin

struct FileCopyProgress: Sendable {
    let bytesCopied: Int64
    let expectedBytes: Int64
    var fraction: Double { expectedBytes == 0 ? 0 : min(1, Double(bytesCopied) / Double(expectedBytes)) }
}

/// Copies only into a new staging file. The caller owns coordination and publication.
enum VerifiedFileCopy {
    static let chunkBytes = 1_048_576
    static let reserveBytes: Int64 = 64 * 1_048_576

    struct Result: Sendable {
        let sha256: String
        let byteCount: Int64
    }

    static func availableCapacity(at directory: URL) throws -> Int64? {
        let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init)
    }

    static func copy(from source: URL, to destination: URL, maximumBytes: Int64,
                     capacity: (URL) throws -> Int64? = availableCapacity,
                     checkCancellation: () throws -> Void = { try Task.checkCancellation() },
                     progress: (FileCopyProgress) -> Void = { _ in },
                     write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) throws -> Result {
        try checkCancellation()
        guard source.isFileURL, destination.isFileURL else { throw CopyError.unsupportedFile }
        // Inspect the open descriptor as well as refusing symlinks; a replaced path
        // cannot turn the staging writer into a reader of a device or named pipe.
        let descriptor = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        var original = stat()
        guard fstat(descriptor, &original) == 0 else { throw POSIXError(.EIO) }
        guard original.st_mode & S_IFMT == S_IFREG else { throw CopyError.unsupportedFile }
        let expected = original.st_size
        guard expected >= 0, expected <= maximumBytes else { throw CopyError.tooLarge }
        if let free = try capacity(destination.deletingLastPathComponent()),
           free < expected || free - expected < reserveBytes { throw CopyError.insufficientSpace }
        try checkCancellation()
        let outputDescriptor = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard outputDescriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: outputDescriptor, closeOnDealloc: true)
        defer { try? output.close() }
        var hash = SHA256()
        var count: Int64 = 0
        var lastProgress = ContinuousClock.now
        progress(.init(bytesCopied: 0, expectedBytes: expected))
        // Don't chase a growing source beyond the size we reserved space for.
        // The final stat rejects growth even if it occurred during the last read.
        while count < expected {
            try autoreleasepool {
                try checkCancellation()
                let request = min(chunkBytes, Int(expected - count))
                guard let bytes = try input.read(upToCount: request), !bytes.isEmpty else { throw CopyError.sourceChanged }
                try write(output, bytes)
                hash.update(data: bytes)
                count += Int64(bytes.count)
                if count == Int64(bytes.count) || lastProgress.duration(to: .now) >= .milliseconds(100) {
                    progress(.init(bytesCopied: count, expectedBytes: expected))
                    lastProgress = .now
                }
            }
        }
        try checkCancellation()
        var final = stat()
        guard fstat(descriptor, &final) == 0, count == expected, final.st_size == original.st_size,
              final.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else { throw CopyError.sourceChanged }
        try output.synchronize()
        var staged = stat()
        guard fstat(outputDescriptor, &staged) == 0, staged.st_size == expected else { throw POSIXError(.EIO) }
        try checkCancellation()
        progress(.init(bytesCopied: count, expectedBytes: expected))
        try checkCancellation()
        return Result(sha256: hash.finalize().map { String(format: "%02x", $0) }.joined(), byteCount: count)
    }

    enum CopyError: LocalizedError {
        case unsupportedFile, tooLarge, insufficientSpace, sourceChanged
        var errorDescription: String? {
            switch self {
            case .unsupportedFile: "This attachment is not a regular file."
            case .tooLarge: "The file exceeds the allowed size. Nothing was saved to the library."
            case .insufficientSpace: "There isn’t enough free space to safely save this file. Free up space and try again."
            case .sourceChanged: "The source file changed while being copied. Try importing it again."
            }
        }
    }
}
