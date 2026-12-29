import Foundation
import Testing
@testable import SheafCore

private func capture(_ id: String, date: Double = 1, context: String = "Supplied context") -> CaptureProvenance {
    CaptureProvenance(id: id, timestamp: Date(timeIntervalSince1970: date), filename: id + ".pdf",
                      source: "Synthetic import", sourceURL: "https://example.org/" + id, context: context)
}

private func provenanceRecord(_ keys: [String]) -> SyncDocument {
    SyncDocument(id: String(repeating: "a", count: 64), original: .init(captureID: UUID(), filename: "original.pdf",
        byteCount: 12, kind: .pdf, sourceURL: nil, captureSource: "File import", capturedAt: Date(timeIntervalSince1970: 0)),
        title: "Personal title", context: "Current personal context", tags: [], collectionIDs: [], deletedAt: nil,
        capturedDates: [Date(timeIntervalSince1970: 0)], importKeys: keys, device: UUID().uuidString)
}

@Test func captureHistoryPreservesReceiptFactsAndUnknownLegacyDates() throws {
    let old = Date(timeIntervalSince1970: 0), entry = capture("receipt")
    let keys = try CaptureProvenance.adding(entry, to: ["existing-intake-key"], legacyDates: [old])
    let history = try CaptureProvenance.history(keys: keys, dates: [old, entry.timestamp])
    #expect(history.count == 2 && history.last == entry)
    #expect(history[0].isLegacy && history[0].context == nil && history[0].source == nil && history[0].filename == nil)
    #expect(try CaptureProvenance.adding(entry, to: keys, legacyDates: [old]) == keys)
    #expect(keys.contains("existing-intake-key"))
    let record = provenanceRecord(keys)
    let decoded = try SyncCoding.decode(SyncDocument.self, from: SyncCoding.encode(record))
    #expect(try CaptureProvenance.history(keys: decoded.importKeys, dates: decoded.capturedDates) == history)
}

@Test func captureHistoryMergeIsAdditiveAndRejectsConflictingReceipts() throws {
    let base = provenanceRecord([])
    var a = base, b = base
    a.importKeys = [try capture("a").importKey()]
    b.importKeys = [try capture("b", date: 2).importKey()]
    let combined = try a.merged(with: b)
    #expect(try combined == b.merged(with: a))
    #expect(try combined.merged(with: base).importKeys == combined.importKeys)
    #expect(try combined.merged(with: combined) == combined)
    #expect(try CaptureProvenance.recorded(in: combined.importKeys).count == 2)
    var contradiction = a
    contradiction.importKeys = [try capture("a", context: "Different receipt facts").importKey()]
    #expect(throws: CaptureHistoryError.self) { try a.merged(with: contradiction) }
    // Both inputs fit independently; their union must still enforce the budget.
    let payload = String(repeating: "x", count: 100_000)
    a.importKeys = try (0..<10).map { try capture("left\($0)", context: payload).importKey() }
    b.importKeys = try (0..<10).map { try capture("right\($0)", context: payload).importKey() }
    try a.validate(); try b.validate()
    #expect(throws: CaptureHistoryError.self) { try a.merged(with: b) }
}

@Test func captureHistoryRejectsInvalidAndFutureRecords() throws {
    let invalid = CaptureProvenance(id: "invalid", timestamp: Date(timeIntervalSince1970: .infinity),
                                   filename: "item.pdf", source: "fixture", sourceURL: nil, context: "")
    #expect(throws: (any Error).self) { try invalid.importKey() }
    #expect(throws: (any Error).self) { try CaptureProvenance.recorded(in: [CaptureProvenance.namespace + "v2:anything"]) }
    #expect(throws: (any Error).self) { try CaptureProvenance.recorded(in: [CaptureProvenance.namespace + "v1:invalid"]) }
}
