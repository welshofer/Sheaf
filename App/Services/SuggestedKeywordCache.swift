import Foundation
import SheafCore

/// Each PDF's suggested keywords, decoded once and kept until the saved keywords change.
///
/// A record keeps its suggested keywords as encoded data, and decoding them costs far more
/// than reading any other field. Search, grouping, and the system's search each need every
/// PDF's keywords, and each used to decode all of them on the main actor every time. Here a
/// PDF's keywords are decoded once and kept, already reduced to the ones strong enough to
/// show. An entry is used only while the record still has the data, the contents hash, and
/// the rejected keywords it was decoded with, so it can never show keywords the record no
/// longer has. This holds no record and writes nothing.
@MainActor
final class SuggestedKeywordCache {
    /// What a PDF's keywords are decoded from. Sendable, so it can be decoded off the main actor.
    struct Source: Sendable, Equatable {
        let id: UUID
        let data: Data
        let sha256: String
        let dismissed: [String]
    }

    private struct Entry {
        let source: Source
        /// The record's insights with only the keywords strong enough to show, or nil when
        /// the saved data is not this PDF's or cannot be read.
        let insights: DocumentInsights?
    }

    private var entries: [UUID: Entry] = [:]
    /// How many times saved keywords were decoded. Only checks read this.
    private(set) var decodeCount = 0

    /// What the record's keywords would be decoded from, or nil when it has none saved.
    func source(of record: PDFRecord) -> Source? {
        guard record.hasCurrentInsights, let data = record.insightsData else { return nil }
        return Source(id: record.id, data: data, sha256: record.sha256, dismissed: record.dismissedAutomaticTerms)
    }

    /// The record's insights with the keywords to show, decoding them now if they are not kept.
    func insights(for record: PDFRecord) -> DocumentInsights? {
        guard let source = source(of: record) else { return nil }
        if let entry = entries[source.id], entry.source == source { return entry.insights }
        let insights = Self.decode(source)
        decodeCount += 1
        entries[source.id] = Entry(source: source, insights: insights)
        return insights
    }

    /// The kept insights for exactly this source: `.some(nil)` when the data is known to be
    /// unusable, and nil when nothing is kept for it.
    func kept(for source: Source) -> DocumentInsights?? {
        guard let entry = entries[source.id], entry.source == source else { return nil }
        return .some(entry.insights)
    }

    /// Keeps what `decode` made of these sources, for the next reader.
    func keep(_ decoded: [(source: Source, insights: DocumentInsights?)]) {
        decodeCount += decoded.count
        for item in decoded { entries[item.source.id] = Entry(source: item.source, insights: item.insights) }
    }

    /// Forgets the PDFs that are no longer in the library.
    func forget(allBut ids: Set<UUID>) {
        guard entries.count > ids.count || entries.keys.contains(where: { !ids.contains($0) }) else { return }
        entries = entries.filter { ids.contains($0.key) }
    }

    /// The same value `PDFRecord.insights` gives, with its keywords reduced to those shown.
    nonisolated static func decode(_ source: Source) -> DocumentInsights? {
        guard var value = try? JSONDecoder().decode(DocumentInsights.self, from: source.data),
              value.version == DocumentInsights.currentVersion, value.originalSHA256 == source.sha256 else { return nil }
        value.keywords = AutomaticTags.select(from: value, dismissed: source.dismissed)
        return value
    }

    /// Decodes many PDFs' keywords off the main actor.
    @concurrent
    nonisolated static func decode(_ sources: [Source]) async -> [(source: Source, insights: DocumentInsights?)] {
        sources.map { ($0, decode($0)) }
    }
}
