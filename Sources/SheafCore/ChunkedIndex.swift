import Foundation

/// An additive transport: old clients continue reading the accompanying .gatherindex.
/// Page bytes may span several bounded chunks, including through a UTF-8 scalar.
public struct ChunkedIndex: Codable, Sendable {
    public static let maximumManifestBytes = 4 * 1_024 * 1_024
    public static let maximumChunkBytes = 256 * 1_024
    public var schemaVersion = 1
    public var legacyFilename: String
    public var metadata: DerivedIndex
    public var insights: DocumentInsights?
    public var pages: [Page]

    public struct Part: Codable, Sendable {
        public var sha256: String
        public var byteCount: Int
        public init(sha256: String, byteCount: Int) { self.sha256 = sha256; self.byteCount = byteCount }
    }
    public struct Page: Codable, Sendable {
        public var number: Int
        public var byteCount: Int
        public var sha256: String
        public var parts: [Part]
        public init(number: Int, byteCount: Int, sha256: String, parts: [Part]) {
            self.number = number; self.byteCount = byteCount; self.sha256 = sha256; self.parts = parts
        }
    }
    public init(legacyFilename: String, metadata: DerivedIndex, insights: DocumentInsights?, pages: [Page]) {
        self.legacyFilename = legacyFilename; self.metadata = metadata; self.insights = insights; self.pages = pages
    }
    public func validate() throws {
        guard schemaVersion == 1 else { throw SyncRecordError.unsupportedVersion }
        try metadata.validate()
        guard metadata.pages.isEmpty, metadata.insights == nil,
              let reference = DerivedIndexReference(filename: legacyFilename),
              reference == DerivedIndexReference(index: metadata, contentSHA256: reference.contentSHA256) else {
            throw SyncRecordError.invalidRecord
        }
        var total = 0
        var chunkSizes: [String: Int] = [:]
        for (offset, page) in pages.enumerated() {
            guard page.number == offset + 1, page.byteCount >= 0,
                  page.byteCount <= DerivedIndex.maximumTextBytes - total,
                  SyncDocument.isDigest(page.sha256) else { throw SyncRecordError.invalidRecord }
            total += page.byteCount
            var bytes = 0
            for part in page.parts {
                guard SyncDocument.isDigest(part.sha256), part.byteCount > 0,
                      part.byteCount <= Self.maximumChunkBytes, part.byteCount <= page.byteCount - bytes,
                      chunkSizes[part.sha256] == nil || chunkSizes[part.sha256] == part.byteCount else { throw SyncRecordError.invalidRecord }
                bytes += part.byteCount; chunkSizes[part.sha256] = part.byteCount
            }
            guard bytes == page.byteCount else { throw SyncRecordError.invalidRecord }
        }
    }
}

public struct ChunkedIndexReference: Sendable {
    public let legacy: DerivedIndexReference
    public let contentSHA256: String
    public init(legacy: DerivedIndexReference, contentSHA256: String) {
        self.legacy = legacy; self.contentSHA256 = contentSHA256
    }
    public init?(filename: String) {
        let parts = filename.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[1] == "gatherindex", parts[3] == "gatherpages",
              let legacy = DerivedIndexReference(filename: String(parts[0]) + ".gatherindex"),
              SyncDocument.isDigest(String(parts[2])) else { return nil }
        self.legacy = legacy; contentSHA256 = String(parts[2])
    }
    public var filename: String { legacy.filename + "." + contentSHA256 + ".gatherpages" }
}
