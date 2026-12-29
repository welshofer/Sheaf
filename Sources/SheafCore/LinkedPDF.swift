import Foundation
import CryptoKit

/// The folder is a logical, synced pairing identity. Permissions and absolute URLs
/// belong to each device. The exact relative path is never case-folded or resolved.
public struct LinkedPDFIdentity: Codable, Equatable, Hashable, Sendable {
    public let folderID: UUID
    public let relativePath: String

    public init(folderID: UUID, relativePath: String) throws {
        self.folderID = folderID; self.relativePath = relativePath
        try validate()
    }

    public var id: String {
        let input = "Gather.LinkedPDF.v1\0" + folderID.uuidString + "\0" + relativePath
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func validate() throws {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !relativePath.isEmpty, relativePath.utf8.count <= 4_096,
              !relativePath.contains("\\"), !relativePath.contains("\0"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              relativePath.lowercased().hasSuffix(".pdf") else { throw SyncRecordError.invalidRecord }
    }
}

/// A content revision is not the linked document's identity. An external edit
/// replaces this value while retaining personal metadata on the same document.
public struct LinkedPDFRevision: Codable, Equatable, Hashable, Sendable {
    public let sha256: String
    public let byteCount: Int64
    public init(sha256: String, byteCount: Int64) { self.sha256 = sha256; self.byteCount = byteCount }
    public func validate() throws {
        guard SyncDocument.isDigest(sha256), (0...DocumentLimits.maximumBytes(for: .pdf)).contains(byteCount) else {
            throw SyncRecordError.invalidRecord
        }
    }
}

/// Independent from SyncDocument: managed captures retain their immutable
/// content identity and older clients never see these records in Records/.
public struct LinkedPDFDocument: Codable, Equatable, Sendable, Identifiable {
    public var schemaVersion = 1
    public let identity: LinkedPDFIdentity
    public var id: String { identity.id }
    public var capturedAt: Date
    public var folderName: String
    public var revision: SyncField<LinkedPDFRevision>
    public var title: SyncField<String>
    public var context: SyncField<String>
    public var tags: SyncField<[String]>
    public var collectionIDs: SyncField<[UUID]>
    public var deletedAt: SyncField<Date?>
    public var dismissedTerms: SyncField<[String]>

    public init(identity: LinkedPDFIdentity, revision: LinkedPDFRevision, title: String,
                context: String = "", tags: [String] = [], collectionIDs: [UUID] = [],
                deletedAt: Date? = nil, capturedAt: Date = .now, folderName: String = "Linked PDFs", device: String) {
        self.identity = identity; self.capturedAt = capturedAt; self.folderName = folderName
        let clock = SyncClock().advanced(by: device)
        self.revision = .init(revision, clock: clock)
        self.title = .init(title, clock: clock); self.context = .init(context, clock: clock)
        self.tags = .init(tags, clock: clock); self.collectionIDs = .init(collectionIDs, clock: clock)
        self.deletedAt = .init(deletedAt, clock: clock); dismissedTerms = .init([], clock: clock)
    }

    public var clock: SyncClock {
        [revision.clock, title.clock, context.clock, tags.clock, collectionIDs.clock, deletedAt.clock, dismissedTerms.clock]
            .reduce(SyncClock()) { $0.merged(with: $1) }
    }

    public mutating func updateMetadata(title: String, context: String, tags: [String], collectionIDs: [UUID],
                                        deletedAt: Date?, dismissedTerms: [String] = [], device: String) {
        let next = clock.advanced(by: device)
        if self.title.value != title { self.title.assign(title, clock: next) }
        if self.context.value != context { self.context.assign(context, clock: next) }
        if self.tags.value != tags { self.tags.assign(tags, clock: next) }
        if self.collectionIDs.value != collectionIDs { self.collectionIDs.assign(collectionIDs, clock: next) }
        if self.deletedAt.value != deletedAt { self.deletedAt.assign(deletedAt, clock: next) }
        if self.dismissedTerms.value != dismissedTerms { self.dismissedTerms.assign(dismissedTerms, clock: next) }
    }

    /// Call only after observing an actual local file change, not merely because
    /// a synced record reports different bytes. Conflicts require a fresh read.
    public mutating func updateRevision(_ observed: LinkedPDFRevision, device: String) throws {
        try observed.validate()
        guard revision.hasConflict || revision.value != observed else { return }
        revision.assign(observed, clock: clock.advanced(by: device))
    }

    /// A causally newer revision selects its own derived text even while this
    /// device's file provider still has older bytes. Concurrent revisions require
    /// a verified local observation matching one of the retained candidates.
    public func selectedRevision(locallyObserved: LinkedPDFRevision? = nil) -> LinkedPDFRevision? {
        guard revision.hasConflict else { return revision.value }
        guard let locallyObserved, revision.versions.contains(where: { $0.value == locallyObserved }) else { return nil }
        return locallyObserved
    }

    public func merged(with other: Self) throws -> Self {
        try validate(); try other.validate()
        guard identity == other.identity else { throw SyncRecordError.invalidRecord }
        var result = self
        result.capturedAt = min(capturedAt, other.capturedAt)
        // A display hint, not a filesystem locator or an authorization grant.
        result.folderName = min(folderName, other.folderName)
        result.revision = try revision.merged(with: other.revision)
        result.title = try title.merged(with: other.title); result.context = try context.merged(with: other.context)
        result.tags = try tags.merged(with: other.tags); result.collectionIDs = try collectionIDs.merged(with: other.collectionIDs)
        result.deletedAt = try deletedAt.merged(with: other.deletedAt)
        result.dismissedTerms = try dismissedTerms.merged(with: other.dismissedTerms)
        try result.validate()
        return result
    }

    public func validate() throws {
        guard schemaVersion == 1 else { throw SyncRecordError.unsupportedVersion }
        try identity.validate(); try revision.validate()
        for version in revision.versions { try version.value.validate() }
        try title.validate(); try context.validate(); try tags.validate(); try collectionIDs.validate()
        try deletedAt.validate(); try dismissedTerms.validate()
        guard capturedAt.timeIntervalSince1970.isFinite,
              SyncLimits.isSafePathComponent(folderName), folderName.utf8.count <= 1_024,
              title.versions.allSatisfy({ $0.value.utf8.count <= 4_096 }),
              context.versions.allSatisfy({ $0.value.utf8.count <= 128 * 1_024 }),
              tags.versions.allSatisfy({ SyncLimits.validTerms($0.value) }),
              dismissedTerms.versions.allSatisfy({ SyncLimits.validTerms($0.value) }),
              collectionIDs.versions.allSatisfy({ $0.value.count <= 1_000 && Set($0.value).count == $0.value.count }) else {
            throw SyncRecordError.invalidRecord
        }
    }

    /// Adapts personal fields for existing local edit/Undo/export helpers only.
    /// This value must never be sent to the managed-original sync transport.
    public func managedSnapshot(captureID: UUID, locallyVerifiedRevision: LinkedPDFRevision,
                                device: String) throws -> SyncDocument {
        try validate(); try locallyVerifiedRevision.validate()
        let original = SyncOriginal(captureID: captureID,
            filename: String(identity.relativePath.split(separator: "/").last!),
            byteCount: locallyVerifiedRevision.byteCount, kind: .pdf, sourceURL: nil,
            captureSource: "Linked folder", capturedAt: capturedAt)
        var record = SyncDocument(id: locallyVerifiedRevision.sha256, original: original,
            title: title.value, context: context.value, tags: tags.value, collectionIDs: collectionIDs.value,
            deletedAt: deletedAt.value, capturedDates: [capturedAt], importKeys: [], device: device)
        record.title = title; record.context = context; record.tags = tags
        record.collectionIDs = collectionIDs; record.deletedAt = deletedAt
        record.dismissedTerms = dismissedTerms; record.schemaVersion = 4
        try record.validate()
        return record
    }
}
