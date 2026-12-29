import Foundation

/// Reserved additive import keys survive older clients' sync and backup encoders.
/// These are immutable capture facts, never replacements for personal metadata.
public struct CaptureProvenance: Codable, Equatable, Sendable, Identifiable {
    public var version = 1
    public let id: String
    public let timestamp: Date
    public let filename: String?
    public let source: String?
    public let sourceURL: String?
    public let context: String?
    public static let namespace = "gather:capture-provenance:"
    private static let prefix = namespace + "v1:"
    public static let maximumEntries = 4_096
    public static let maximumKeyBytes = 2 * 1_024 * 1_024

    public init(id: String, timestamp: Date, filename: String?, source: String?, sourceURL: String?, context: String?) {
        self.id = id; self.timestamp = timestamp; self.filename = filename
        self.source = source; self.sourceURL = sourceURL; self.context = context
    }

    public var isLegacy: Bool { id.hasPrefix("legacy-date:") }
    private static func legacyID(_ date: Date) -> String {
        "legacy-date:" + String(date.timeIntervalSinceReferenceDate.bitPattern, radix: 16)
    }

    public func validate() throws {
        guard version == 1 else { throw SyncRecordError.unsupportedVersion }
        guard !id.isEmpty, id.utf8.count <= 1_024, timestamp.timeIntervalSinceReferenceDate.isFinite else {
            throw SyncRecordError.invalidRecord
        }
        if isLegacy {
            guard id == Self.legacyID(timestamp), filename == nil, source == nil, sourceURL == nil, context == nil else {
                throw SyncRecordError.invalidRecord
            }
        } else {
            guard let filename, SyncDocument.isSafeFilename(filename), filename.utf8.count <= 1_024,
                  let source, source.utf8.count <= 16_384, let context, context.utf8.count <= 131_072,
                  (sourceURL?.utf8.count ?? 0) <= 16_384 else { throw CaptureHistoryError.limit }
        }
    }

    public func importKey() throws -> String {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return Self.prefix + (try encoder.encode(self)).base64EncodedString()
    }

    public static func recorded(in keys: [String]) throws -> [Self] {
        let encoded = keys.filter { $0.hasPrefix(namespace) }
        guard encoded.count <= maximumEntries,
              encoded.reduce(0, { $0 + $1.utf8.count }) <= maximumKeyBytes else { throw CaptureHistoryError.limit }
        var records: [String: Self] = [:]
        for key in encoded {
            guard key.hasPrefix(prefix) else { throw SyncRecordError.unsupportedVersion }
            guard key.utf8.count <= 256 * 1_024,
                  let data = Data(base64Encoded: String(key.dropFirst(prefix.count))) else { throw SyncRecordError.invalidRecord }
            let record = try JSONDecoder().decode(Self.self, from: data)
            try record.validate()
            if let existing = records[record.id], existing != record { throw CaptureHistoryError.conflictingReceipt }
            records[record.id] = record
        }
        return records.values.sorted { $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp }
    }

    /// Old timestamps disclose only their date; current context/source must never
    /// be retroactively presented as provenance for those earlier captures.
    public static func history(keys: [String], dates: [Date]) throws -> [Self] {
        var records = try recorded(in: keys)
        let knownDates = Set(records.filter { !$0.isLegacy }.map(\.timestamp))
        records.removeAll { $0.isLegacy && knownDates.contains($0.timestamp) }
        let represented = Set(records.map(\.timestamp))
        for date in Set(dates).subtracting(represented) {
            let legacy = Self(id: legacyID(date), timestamp: date, filename: nil, source: nil, sourceURL: nil, context: nil)
            try legacy.validate(); records.append(legacy)
        }
        return records.sorted { $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp }
    }

    public static func adding(_ capture: Self, to keys: [String], legacyDates: [Date]) throws -> [String] {
        let receipt = try capture.importKey()
        let records = try history(keys: keys + [receipt], dates: legacyDates)
        let result = Array(Set(keys.filter { !$0.hasPrefix(namespace) } + (try records.map { try $0.importKey() }))).sorted()
        _ = try recorded(in: result)
        return result
    }
}

public enum CaptureHistoryError: LocalizedError {
    case limit, conflictingReceipt
    public var errorDescription: String? {
        switch self {
        case .limit: "This capture history exceeds its supported record or text limit. The original and recovery receipt are preserved."
        case .conflictingReceipt: "Two capture records disagree about the same receipt. Both source records are preserved for review."
        }
    }
}
