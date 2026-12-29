import Foundation
import Testing
@testable import SheafCore

private func chunkFixture() -> ChunkedIndex {
    let metadata = DerivedIndex(originalSHA256: String(repeating: "a", count: 64), originalByteCount: 42,
        kind: .pdf, pages: [], requiresReview: false, notice: nil, createdMilliseconds: 1_000)
    let legacy = DerivedIndexReference(index: metadata, contentSHA256: String(repeating: "b", count: 64))
    return .init(legacyFilename: legacy.filename, metadata: metadata, insights: nil,
        pages: [.init(number: 1, byteCount: 3, sha256: String(repeating: "c", count: 64),
                      parts: [.init(sha256: String(repeating: "d", count: 64), byteCount: 3)])])
}

@Test func chunkManifestRejectsUnsafeLengthsPathsAndProvenance() throws {
    let valid = chunkFixture()
    try valid.validate()
    var corrupt = valid; corrupt.schemaVersion = 2
    #expect(throws: SyncRecordError.self) { try corrupt.validate() }
    corrupt = valid; corrupt.pages[0].parts[0].sha256 = "../outside"
    #expect(throws: SyncRecordError.self) { try corrupt.validate() }
    corrupt = valid; corrupt.pages[0].parts[0].byteCount = -1
    #expect(throws: SyncRecordError.self) { try corrupt.validate() }
    corrupt = valid; corrupt.pages[0].byteCount = Int.max
    #expect(throws: SyncRecordError.self) { try corrupt.validate() }
    corrupt = valid; corrupt.pages[0].parts[0].byteCount = ChunkedIndex.maximumChunkBytes + 1
    #expect(throws: SyncRecordError.self) { try corrupt.validate() }
    corrupt = valid; corrupt.pages[0].number = 2
    #expect(throws: SyncRecordError.self) { try corrupt.validate() }
    corrupt = valid; corrupt.metadata.originalSHA256 = String(repeating: "e", count: 64)
    #expect(throws: SyncRecordError.self) { try corrupt.validate() }
    corrupt = valid; corrupt.pages[0].parts = []
    #expect(throws: SyncRecordError.self) { try corrupt.validate() }
    corrupt = valid; corrupt.pages.append(.init(number: 2, byteCount: 2, sha256: String(repeating: "c", count: 64),
        parts: [.init(sha256: String(repeating: "d", count: 64), byteCount: 2)]))
    #expect(throws: SyncRecordError.self) { try corrupt.validate() }
}

@Test func additiveChunkNameDoesNotChangeLegacyOrdering() throws {
    let manifest = chunkFixture()
    let legacy = try #require(DerivedIndexReference(filename: manifest.legacyFilename))
    let reference = ChunkedIndexReference(legacy: legacy, contentSHA256: String(repeating: "f", count: 64))
    #expect(reference.filename.utf8.count <= 255)
    #expect(ChunkedIndexReference(filename: reference.filename)?.legacy == legacy)
    #expect(DerivedIndexReference(filename: reference.filename) == nil)
    #expect(ChunkedIndexReference(filename: "../" + reference.filename) == nil)
    #expect(ChunkedIndexReference(filename: reference.filename + ".extra") == nil)
}
