import Foundation
import Testing
@testable import SheafCore

private let phone = "00000000-0000-0000-0000-000000000001"
private let mac = "00000000-0000-0000-0000-000000000002"
private let tablet = "00000000-0000-0000-0000-000000000003"

private func sample() -> SyncDocument {
    SyncDocument(id: String(repeating: "a", count: 64), original: .init(
        captureID: UUID(uuidString: phone)!, filename: "receipt.pdf", byteCount: 42, kind: .pdf,
        sourceURL: nil, captureSource: "File import", capturedAt: Date(timeIntervalSince1970: 1)),
        title: "Receipt", context: "", tags: [], collectionIDs: [], deletedAt: nil,
        capturedDates: [Date(timeIntervalSince1970: 1)], importKeys: [], device: phone)
}

@Test func mergesIndependentOfflineEditsWithoutLosingEither() throws {
    let original = sample()
    var a = original; var b = original
    a.update(title: "Camera receipt", context: "", tags: [], collectionIDs: [], deletedAt: nil,
             capturedDates: a.capturedDates, importKeys: [], device: phone)
    b.update(title: "Receipt", context: "For our trip", tags: ["travel"], collectionIDs: [], deletedAt: nil,
             capturedDates: b.capturedDates, importKeys: [], device: mac)
    let merged = try a.merged(with: b)
    #expect(merged.title.value == "Camera receipt")
    #expect(merged.context.value == "For our trip")
    #expect(merged.tags.value == ["travel"])
    #expect(merged.conflicts.isEmpty)
    #expect(try merged == b.merged(with: a))
}

@Test func retainsConcurrentTitlesUntilAnExplicitResolution() throws {
    var a = sample(); var b = a
    a.title.assign("Phone title", clock: a.clock.advanced(by: phone))
    b.title.assign("Mac title", clock: b.clock.advanced(by: mac))
    var merged = try a.merged(with: b)
    #expect(merged.conflicts.count == 1)
    #expect(Set(merged.title.versions.map(\.value)) == ["Phone title", "Mac title"])
    let selected = try #require(merged.title.versions.first { $0.value == "Mac title" })
    try merged.resolve(field: "title", choice: selected.id, device: tablet)
    #expect(merged.title.value == "Mac title")
    #expect(merged.conflicts.isEmpty)
    #expect(try merged.merged(with: a) == merged)
    #expect(try merged.merged(with: b) == merged)
}

@Test func syncMergeIsAssociativeAndIdempotent() throws {
    var a = sample(); var b = a; var c = a
    a.context.assign("Phone context", clock: a.clock.advanced(by: phone))
    b.context.assign("Mac context", clock: b.clock.advanced(by: mac))
    c.context.assign("Tablet context", clock: c.clock.advanced(by: tablet))
    let left = try a.merged(with: b).merged(with: c)
    let right = try a.merged(with: b.merged(with: c))
    #expect(left == right)
    #expect(try left.merged(with: left) == left)
    #expect(try SyncCoding.encode(left) == SyncCoding.encode(right))
}

@Test func trashTombstoneSurvivesStaleReplicasAndRestoreWinsCausally() throws {
    let old = sample()
    var trashed = old
    trashed.deletedAt.assign(Date(timeIntervalSince1970: 2), clock: trashed.clock.advanced(by: mac))
    #expect(try trashed.merged(with: old).deletedAt.value != nil)
    var restored = trashed
    restored.deletedAt.assign(nil, clock: restored.clock.advanced(by: phone))
    #expect(try restored.merged(with: trashed).deletedAt.value == nil)
}

@Test func concurrentTrashAndRestoreRequiresReview() throws {
    var a = sample()
    a.deletedAt.assign(Date(timeIntervalSince1970: 2), clock: a.clock.advanced(by: mac))
    var b = a
    a.deletedAt.assign(Date(timeIntervalSince1970: 3), clock: a.clock.advanced(by: mac))
    b.deletedAt.assign(nil, clock: b.clock.advanced(by: phone))
    #expect(try a.merged(with: b).deletedAt.hasConflict)
}

@Test func independentCapturesShareAnOriginalAndPreserveHistory() throws {
    let a = sample()
    var b = SyncDocument(id: a.id, original: .init(captureID: UUID(uuidString: mac)!, filename: "copy.pdf",
        byteCount: 42, kind: .pdf, sourceURL: nil, captureSource: "Share extension", capturedAt: Date(timeIntervalSince1970: 2)),
        title: "Copy", context: "", tags: [], collectionIDs: [], deletedAt: nil,
        capturedDates: [Date(timeIntervalSince1970: 2)], importKeys: ["intake-key"], device: mac)
    b = try a.merged(with: b)
    #expect(b.original == a.original)
    #expect(b.capturedDates.count == 2)
    #expect(b.importKeys == ["intake-key"])
    #expect(b.title.hasConflict)
}

@Test func syncRecordsRoundTripAcrossDevices() throws {
    let record = sample()
    let decoded = try SyncCoding.decode(SyncDocument.self, from: SyncCoding.encode(record))
    try decoded.validate()
    #expect(decoded == record)
}

@Test(arguments: ["../private.pdf", "/private.pdf", "folder/file.pdf", "folder\\file.pdf", "..", "",
                  "receipt\u{202E}fdp.pdf", "receipt\u{1}.pdf"])
func rejectsUnsafeSyncFilenames(_ filename: String) {
    #expect(!SyncDocument.isSafeFilename(filename))
    var record = sample(); record.original.filename = filename
    #expect(throws: SyncRecordError.self) { try record.validate() }
}

@Test func rejectsFutureSchemaAndInconsistentOriginals() throws {
    var future = sample(); future.schemaVersion = 99
    #expect(throws: SyncRecordError.self) { try future.validate() }
    var wrong = sample(); wrong.original.byteCount = 50
    #expect(throws: SyncRecordError.self) { try sample().merged(with: wrong) }
    let bad = Data("{\"versions\":[]}".utf8)
    let empty = try SyncCoding.decode(SyncField<String>.self, from: bad)
    #expect(throws: SyncRecordError.self) { try empty.validate() }
}

@Test func collectionMergesKeepStableIdentity() throws {
    let collection = SyncCollection(id: UUID(), name: "Travel", createdAt: .now, device: phone)
    var changed = collection
    changed.name.assign("Trips", clock: collection.name.clock.advanced(by: mac))
    #expect(try collection.merged(with: changed).name.value == "Trips")
    #expect(try collection.merged(with: changed).id == collection.id)
}

@Test func largePDFsUseAnExplicitCompatibleSyncVersion() throws {
    let small = sample()
    #expect(small.schemaVersion == 1)
    var original = small.original
    original.byteCount = DocumentLimits.legacyMaximumBytes + 1
    let large = SyncDocument(id: small.id, original: original, title: small.title.value,
                             context: "", tags: [], collectionIDs: [], deletedAt: nil,
                             capturedDates: small.capturedDates, importKeys: [], device: phone)
    #expect(large.schemaVersion == 2)
    try large.validate()
    let decoded = try SyncCoding.decode(SyncDocument.self, from: SyncCoding.encode(large))
    try decoded.validate()
    #expect(decoded == large)
    var mislabeled = large
    mislabeled.schemaVersion = 1
    #expect(throws: SyncRecordError.self) { try mislabeled.validate() }
}

@Test func syncSizeLimitsMatchImportLimitsForEveryKind() throws {
    for kind in DocumentKind.allCases {
        var record = sample()
        record.schemaVersion = kind == .video ? 3 : 2
        record.original.kind = kind
        record.original.byteCount = DocumentLimits.maximumBytes(for: kind)
        try record.validate()
        record.original.byteCount += 1
        #expect(throws: SyncRecordError.self) { try record.validate() }
        record.original.byteCount = -1
        #expect(throws: SyncRecordError.self) { try record.validate() }
    }
}

@Test func captureClientOnlyProcessesLightweightContent() {
    #expect(!IndexingRole.captureClient.canExtract(kind: .pdf, byteCount: 42))
    #expect(!IndexingRole.captureClient.canExtract(kind: .image, byteCount: 42))
    #expect(!IndexingRole.captureClient.canExtract(kind: .text, byteCount: 1_048_577))
    #expect(IndexingRole.captureClient.canExtract(kind: .text, byteCount: 1_048_576))
    #expect(IndexingRole.captureClient.canExtract(kind: .bookmark, byteCount: 100))
    #expect(IndexingRole.worker.canExtract(kind: .pdf, byteCount: DocumentLimits.maximumPDFBytes))
}

private func sampleIndex() -> DerivedIndex {
    DerivedIndex(originalSHA256: String(repeating: "a", count: 64), originalByteCount: 42,
        kind: .pdf, pages: [.init(number: 1, text: "Page evidence")], requiresReview: false,
        notice: nil, createdMilliseconds: 1_000)
}

@Test func derivedIndexesRetainPageEvidenceAndValidateProvenance() throws {
    let artifact = sampleIndex()
    let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
    let decoded = try PropertyListDecoder().decode(DerivedIndex.self, from: encoder.encode(artifact))
    try decoded.validate()
    #expect(decoded.pages == artifact.pages)
    #expect(decoded.originalSHA256 == artifact.originalSHA256)
    var invalid = artifact; invalid.pages[0].number = 2
    #expect(throws: SyncRecordError.self) { try invalid.validate() }
    invalid = artifact; invalid.extractorVersion += 1
    #expect(throws: SyncRecordError.self) { try invalid.validate() }
    invalid = artifact; invalid.originalSHA256 = "../file"
    #expect(throws: SyncRecordError.self) { try invalid.validate() }
    invalid = artifact; invalid.originalByteCount = -1
    #expect(throws: SyncRecordError.self) { try invalid.validate() }
}

@Test func completeIndexesBeatPartialAndOlderResults() throws {
    let old = sampleIndex()
    let oldReference = DerivedIndexReference(index: old, contentSHA256: String(repeating: "b", count: 64))
    var new = old; new.createdMilliseconds += 1
    let newReference = DerivedIndexReference(index: new, contentSHA256: String(repeating: "c", count: 64))
    #expect(newReference.supersedes(oldReference))
    #expect(!oldReference.supersedes(newReference))
    #expect(!newReference.supersedes(newReference))
    new.requiresReview = true
    let partial = DerivedIndexReference(index: new, contentSHA256: String(repeating: "d", count: 64))
    #expect(oldReference.supersedes(partial))
    #expect(!partial.supersedes(oldReference))
    #expect(try #require(DerivedIndexReference(filename: newReference.filename)) == newReference)
    #expect(DerivedIndexReference(filename: "../" + newReference.filename) == nil)
}

@Test func videosUseTheirOwnSyncSchemaAndSearchType() throws {
    var original = sample().original; original.kind = .video; original.filename = "clip.mov"
    original.byteCount = 200 * 1_024 * 1_024
    let record = SyncDocument(id: sample().id, original: original, title: "Garden", context: "",
        tags: [], collectionIDs: [], deletedAt: nil, capturedDates: [.now], importKeys: [], device: phone)
    try record.validate()
    #expect(record.schemaVersion == 3)
    let document = SearchDocument(id: UUID(), title: "Garden", context: "", tags: [], kind: .video,
                                  pages: [], capturedAt: .now)
    #expect(SearchEngine.search("type:video garden", in: [document]).count == 1)
}


@Test func syncDocumentsBoundPersonalFieldsLikeLinkedPDFRecords() throws {
    func rejects(_ mutate: (inout SyncDocument) -> Void) {
        var record = sample(); mutate(&record)
        #expect(throws: SyncRecordError.self) { try record.validate(); try record.validateIncomingBounds() }
    }
    rejects { $0.title.assign(String(repeating: "t", count: 4_097), clock: $0.clock.advanced(by: phone)) }
    rejects { $0.context.assign(String(repeating: "c", count: 128 * 1_024 + 1), clock: $0.clock.advanced(by: phone)) }
    rejects { $0.tags.assign((0...1_000).map { "tag\($0)" }, clock: $0.clock.advanced(by: phone)) }
    rejects { $0.tags.assign([""], clock: $0.clock.advanced(by: phone)) }
    rejects { $0.tags.assign([String(repeating: "t", count: 1_025)], clock: $0.clock.advanced(by: phone)) }
    rejects { let id = UUID(); $0.collectionIDs.assign([id, id], clock: $0.clock.advanced(by: phone)) }
    rejects { $0.collectionIDs.assign((0...1_000).map { _ in UUID() }, clock: $0.clock.advanced(by: phone)) }
    rejects { $0.capturedDates = (0...1_000).map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    rejects { $0.importKeys = (0...CaptureProvenance.maximumEntries).map { "capture-file:\($0)" } }
    rejects { $0.updateDismissedTerms((0...1_000).map { "term\($0)" }, device: phone) }
    var accepted = sample()
    accepted.update(title: String(repeating: "t", count: 4_096), context: String(repeating: "c", count: 128 * 1_024),
                    tags: ["travel"], collectionIDs: (0..<1_000).map { _ in UUID() }, deletedAt: nil,
                    capturedDates: (0..<1_000).map { Date(timeIntervalSince1970: TimeInterval($0)) },
                    importKeys: (0..<CaptureProvenance.maximumEntries).map { "capture-file:\($0)" }, device: phone)
    try accepted.validate()
    try accepted.validateIncomingBounds()
}

@Test func legacyLocalRecordsStayValidWhileIncomingBoundsStillApply() throws {
    // A Mac import can carry a dotfile or an over-long provider name; opening the
    // library must not reject it, but a peer record with the same name is bounded.
    var long = sample(); long.original.filename = String(repeating: "a", count: 300) + ".pdf"
    try long.validate()
    #expect(throws: SyncRecordError.self) { try long.validateIncomingBounds() }
    var dotfile = sample(); dotfile.original.filename = ".hidden.pdf"
    try dotfile.validate(); try dotfile.validateIncomingBounds()
    #expect(SyncDocument.isSafeFilename("family\u{200D}photo.pdf"))
}

@Test func syncFilenamesFollowIntakeRulesWhileLinkedFolderNamesStayRelaxed() throws {
    #expect(SyncDocument.isSafeFilename("receipt.pdf"))
    #expect(SyncDocument.isSafeFilename(String(repeating: "a", count: 252) + ".pdf"))
    #expect(!SyncDocument.isSafeFilename("report\u{202E}fdp.pdf"))
    let identity = try LinkedPDFIdentity(folderID: UUID(), relativePath: "Papers/report.pdf")
    let revision = LinkedPDFRevision(sha256: String(repeating: "b", count: 64), byteCount: 42)
    try LinkedPDFDocument(identity: identity, revision: revision, title: "Report", folderName: ".Papers", device: phone).validate()
    #expect(throws: SyncRecordError.self) {
        try LinkedPDFDocument(identity: identity, revision: revision, title: "Report", folderName: "Pa\u{202E}pers", device: phone).validate()
    }
}
