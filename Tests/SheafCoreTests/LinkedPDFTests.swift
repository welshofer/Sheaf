import Foundation
import Testing
@testable import SheafCore

private let linkedPhone = "00000000-0000-0000-0000-000000000011"
private let linkedMac = "00000000-0000-0000-0000-000000000012"
private let linkedFolder = UUID(uuidString: "00000000-0000-0000-0000-000000000013")!
private let linkedA = LinkedPDFRevision(sha256: String(repeating: "a", count: 64), byteCount: 12)
private let linkedB = LinkedPDFRevision(sha256: String(repeating: "b", count: 64), byteCount: 24)

private func linkedSample() throws -> LinkedPDFDocument {
    .init(identity: try .init(folderID: linkedFolder, relativePath: "Studies/Paper.pdf"), revision: linkedA,
          title: "My title", context: "My notes", tags: ["read"], folderName: "Preview Papers", device: linkedPhone)
}

@Test func linkedIdentityIsStableAcrossContentChangesAndRejectsUnsafePaths() throws {
    let identity = try LinkedPDFIdentity(folderID: linkedFolder, relativePath: "Studies/Paper.pdf")
    #expect(identity.id == (try LinkedPDFIdentity(folderID: linkedFolder, relativePath: "Studies/Paper.pdf")).id)
    #expect(identity.id != (try LinkedPDFIdentity(folderID: UUID(), relativePath: "Studies/Paper.pdf")).id)
    #expect(identity.id != (try LinkedPDFIdentity(folderID: linkedFolder, relativePath: "Studies/paper.pdf")).id)
    for path in ["/tmp/Paper.pdf", "../Paper.pdf", "A/../Paper.pdf", "A//Paper.pdf", "./Paper.pdf", "A\\Paper.pdf", "A\0.pdf", "Paper.txt"] {
        #expect(throws: (any Error).self) { try LinkedPDFIdentity(folderID: linkedFolder, relativePath: path) }
    }
    var record = try linkedSample(); let id = record.id
    try record.updateRevision(linkedB, device: linkedMac)
    #expect(record.id == id && record.revision.value == linkedB)
    #expect(record.title.value == "My title" && record.context.value == "My notes" && record.tags.value == ["read"])
}

@Test func linkedStaleRevisionsCannotRevertNewerObservationOrUserMetadata() throws {
    let old = try linkedSample()
    var fresh = old
    try fresh.updateRevision(linkedB, device: linkedMac)
    var edited = old
    edited.updateMetadata(title: "Personal title", context: "Notes", tags: ["keep"], collectionIDs: [], deletedAt: nil,
                          dismissedTerms: ["machine"], device: linkedPhone)
    let merged = try fresh.merged(with: edited)
    #expect(merged.revision.value == linkedB)
    #expect(merged.selectedRevision(locallyObserved: linkedA) == linkedB)
    #expect(merged.title.value == "Personal title" && merged.dismissedTerms.value == ["machine"])
    #expect(try merged.merged(with: old) == merged)
    #expect(try edited.merged(with: fresh) == merged)
    #expect(try SyncCoding.decode(LinkedPDFDocument.self, from: SyncCoding.encode(merged)) == merged)
}

@Test func linkedConcurrentFileRevisionsRetainBothAndRequireVerifiedChoice() throws {
    let old = try linkedSample()
    var a = old; var b = old
    let third = LinkedPDFRevision(sha256: String(repeating: "c", count: 64), byteCount: 36)
    try a.updateRevision(linkedB, device: linkedPhone)
    try b.updateRevision(third, device: linkedMac)
    let merged = try a.merged(with: b)
    #expect(merged.revision.hasConflict)
    #expect(Set(merged.revision.versions.map(\.value)) == [linkedB, third])
    #expect(merged.selectedRevision() == nil)
    #expect(merged.selectedRevision(locallyObserved: linkedB) == linkedB)
    #expect(merged.selectedRevision(locallyObserved: third) == third)
    #expect(merged.selectedRevision(locallyObserved: linkedA) == nil)
    #expect(merged.selectedRevision(locallyObserved: .init(sha256: linkedB.sha256, byteCount: 1)) == nil)
    #expect(try merged.merged(with: a) == merged)
}

@Test func linkedMetadataAdapterPreservesClocksWithoutLeakingLocationAuthority() throws {
    var source = try linkedSample()
    source.updateMetadata(title: "Manual title", context: "Manual note", tags: ["manual"], collectionIDs: [UUID()],
                          deletedAt: nil, dismissedTerms: ["suggestion"], device: linkedMac)
    let adapter = try source.managedSnapshot(captureID: UUID(), locallyVerifiedRevision: linkedB, device: linkedPhone)
    #expect(adapter.id == linkedB.sha256 && adapter.original.byteCount == linkedB.byteCount)
    #expect(adapter.title == source.title && adapter.context == source.context && adapter.tags == source.tags)
    #expect(adapter.collectionIDs == source.collectionIDs && adapter.dismissedTerms == source.dismissedTerms)
    #expect(adapter.original.filename == "Paper.pdf" && adapter.original.sourceURL == nil)
    let json = String(decoding: try SyncCoding.encode(source), as: UTF8.self)
    #expect(!json.contains("bookmark") && !json.contains("file://") && !json.contains("/Users/"))
    var future = source; future.schemaVersion = 2
    #expect(throws: SyncRecordError.unsupportedVersion) { try future.validate() }
}
