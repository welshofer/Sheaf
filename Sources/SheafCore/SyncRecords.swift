import Foundation

/// Vector clocks describe causality without trusting devices' wall clocks.
public struct SyncClock: Codable, Equatable, Sendable {
    public private(set) var counters: [String: Int] = [:]
    public init() {}
    public var key: String { counters.keys.sorted().map { "\($0):\(counters[$0]!)" }.joined(separator: ",") }
    public func merged(with other: Self) -> Self {
        var result = self
        for (device, count) in other.counters { result.counters[device] = max(count, result.counters[device, default: 0]) }
        return result
    }
    public func advanced(by device: String) -> Self {
        var result = self
        result.counters[device, default: 0] += 1
        return result
    }
    public func dominates(_ other: Self) -> Bool {
        self != other && other.counters.allSatisfy { counters[$0.key, default: 0] >= $0.value }
    }
    public var isValid: Bool {
        !counters.isEmpty && counters.count <= 1_000 && counters.allSatisfy {
            UUID(uuidString: $0.key) != nil && (1...1_000_000_000).contains($0.value)
        }
    }
}

public struct SyncVersion<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable, Identifiable {
    public let value: Value
    public let clock: SyncClock
    public var id: String { clock.key }
    public init(value: Value, clock: SyncClock) { self.value = value; self.clock = clock }
}

/// Concurrent values survive until a user chooses one or writes a replacement.
public struct SyncField<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public private(set) var versions: [SyncVersion<Value>]
    public init(_ value: Value, clock: SyncClock) { versions = [.init(value: value, clock: clock)] }
    public var value: Value { versions[0].value }
    public var hasConflict: Bool { versions.dropFirst().contains { $0.value != value } }
    public var clock: SyncClock { versions.reduce(SyncClock()) { $0.merged(with: $1.clock) } }
    public mutating func assign(_ value: Value, clock: SyncClock) { self = .init(value, clock: clock) }
    public func merged(with other: Self) throws -> Self {
        var candidates = versions
        for version in other.versions {
            if let same = candidates.first(where: { $0.clock == version.clock }) {
                guard same.value == version.value else { throw SyncRecordError.invalidRecord }
            } else { candidates.append(version) }
        }
        var result = self
        result.versions = candidates.filter { candidate in
            !candidates.contains { $0.clock.dominates(candidate.clock) }
        }.sorted { $0.id < $1.id }
        return result
    }
    public func validate() throws {
        guard !versions.isEmpty, versions.count <= 1_000,
              versions.allSatisfy({ $0.clock.isValid }), Set(versions.map(\.id)).count == versions.count else {
            throw SyncRecordError.invalidRecord
        }
    }
}

public struct SyncOriginal: Codable, Equatable, Sendable {
    public var captureID: UUID
    public var filename: String
    public var byteCount: Int64
    public var kind: DocumentKind
    public var sourceURL: String?
    public var captureSource: String
    public var capturedAt: Date

    public init(captureID: UUID, filename: String, byteCount: Int64, kind: DocumentKind,
                sourceURL: String?, captureSource: String, capturedAt: Date) {
        self.captureID = captureID; self.filename = filename; self.byteCount = byteCount
        self.kind = kind; self.sourceURL = sourceURL; self.captureSource = captureSource; self.capturedAt = capturedAt
    }
}

public struct SyncConflictChoice: Identifiable, Sendable {
    public let id: String
    public let label: String
}

public struct SyncConflict: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let choices: [SyncConflictChoice]
}

public struct SyncDocument: Codable, Equatable, Sendable, Identifiable {
    public var schemaVersion = 1
    /// Identical originals share one logical record, including independent offline captures.
    public let id: String
    public var original: SyncOriginal
    public var title: SyncField<String>
    public var context: SyncField<String>
    public var tags: SyncField<[String]>
    public var collectionIDs: SyncField<[UUID]>
    public var deletedAt: SyncField<Date?>
    public var capturedDates: [Date]
    public var importKeys: [String]
    public var dismissedTerms: SyncField<[String]>?
    public var incarnation: ItemIncarnation?

    public var clock: SyncClock {
        [title.clock, context.clock, tags.clock, collectionIDs.clock, deletedAt.clock, dismissedTerms?.clock ?? SyncClock()]
            .reduce(SyncClock()) { $0.merged(with: $1) }
    }

    public init(id: String, original: SyncOriginal, title: String, context: String, tags: [String],
                collectionIDs: [UUID], deletedAt: Date?, capturedDates: [Date], importKeys: [String], device: String) {
        self.id = id; self.original = original
        // Older clients reject schema 2 with an explicit update-required message.
        // Keep ordinary records compatible with the original sync client.
        schemaVersion = original.kind == .video ? 3 : (original.byteCount > DocumentLimits.legacyMaximumBytes ? 2 : 1)
        let clock = SyncClock().advanced(by: device)
        self.title = .init(title, clock: clock); self.context = .init(context, clock: clock)
        self.tags = .init(tags, clock: clock)
        self.collectionIDs = .init(collectionIDs.sorted { $0.uuidString < $1.uuidString }, clock: clock)
        self.deletedAt = .init(deletedAt, clock: clock)
        self.capturedDates = Array(Set(capturedDates)).sorted(); self.importKeys = Array(Set(importKeys)).sorted()
    }

    public mutating func update(title: String, context: String, tags: [String], collectionIDs: [UUID],
                                deletedAt: Date?, capturedDates: [Date], importKeys: [String], device: String) {
        let next = clock.advanced(by: device)
        if self.title.value != title { self.title.assign(title, clock: next) }
        if self.context.value != context { self.context.assign(context, clock: next) }
        if self.tags.value != tags { self.tags.assign(tags, clock: next) }
        let collections = collectionIDs.sorted { $0.uuidString < $1.uuidString }
        if self.collectionIDs.value != collections { self.collectionIDs.assign(collections, clock: next) }
        if self.deletedAt.value != deletedAt { self.deletedAt.assign(deletedAt, clock: next) }
        self.capturedDates = Array(Set(self.capturedDates + capturedDates)).sorted()
        self.importKeys = Array(Set(self.importKeys + importKeys)).sorted()
    }

    public mutating func updateDismissedTerms(_ terms: [String], device: String) {
        let value = Array(Set(terms.map(AutomaticTags.normalize))).sorted()
        guard value != (dismissedTerms?.value ?? []) else { return }
        dismissedTerms = .init(value, clock: clock.advanced(by: device))
        schemaVersion = max(4, schemaVersion)
    }

    public func merged(with other: Self) throws -> Self {
        try validate(); try other.validate()
        guard id == other.id, original.byteCount == other.original.byteCount,
              incarnation == other.incarnation else { throw SyncRecordError.invalidRecord }
        try Self.validateRecoveryIdentity(importKeys + other.importKeys)
        var result = self
        result.schemaVersion = max(schemaVersion, other.schemaVersion)
        // Original naming/provenance uses the earliest capture; user fields merge separately.
        if other.original.capturedAt < original.capturedAt ||
            (other.original.capturedAt == original.capturedAt && other.original.captureID.uuidString < original.captureID.uuidString) {
            result.original = other.original
        }
        result.title = try title.merged(with: other.title)
        result.context = try context.merged(with: other.context)
        result.tags = try tags.merged(with: other.tags)
        result.collectionIDs = try collectionIDs.merged(with: other.collectionIDs)
        result.deletedAt = try deletedAt.merged(with: other.deletedAt)
        if let left = dismissedTerms, let right = other.dismissedTerms {
            result.dismissedTerms = try left.merged(with: right)
        } else { result.dismissedTerms = dismissedTerms ?? other.dismissedTerms }
        result.capturedDates = Array(Set(capturedDates + other.capturedDates)).sorted()
        result.importKeys = Array(Set(importKeys + other.importKeys)).sorted()
        _ = try CaptureProvenance.recorded(in: result.importKeys)
        return result
    }

    private static func validateRecoveryIdentity(_ keys: [String]) throws {
        guard CollectionMembershipIdentity.recoveredIDs(in: keys).count <= 1 else {
            throw SyncRecordError.conflictingRecoveredIdentities
        }
    }

    public func validate() throws {
        try Self.validateRecoveryIdentity(importKeys)
        _ = try CaptureProvenance.recorded(in: importKeys)
        guard (1...5).contains(schemaVersion) else { throw SyncRecordError.unsupportedVersion }
        if let incarnation {
            try incarnation.validate()
            guard schemaVersion == 5, incarnation.originalSHA256 == id else { throw SyncRecordError.invalidRecord }
        } else if schemaVersion == 5 { throw SyncRecordError.invalidRecord }
        guard original.kind != .video || schemaVersion >= 3 else { throw SyncRecordError.invalidRecord }
        let maximumBytes = schemaVersion == 1 ? DocumentLimits.legacyMaximumBytes : DocumentLimits.maximumBytes(for: original.kind)
        guard Self.isDigest(id), (0...maximumBytes).contains(original.byteCount),
              Self.isSafeFilename(original.filename), !capturedDates.isEmpty else { throw SyncRecordError.invalidRecord }
        if let dismissedTerms {
            guard schemaVersion >= 4 else { throw SyncRecordError.invalidRecord }
            try dismissedTerms.validate()
            guard dismissedTerms.versions.allSatisfy({ SyncLimits.validTerms($0.value) && $0.value.allSatisfy({ $0.utf8.count <= 160 }) }) else { throw SyncRecordError.invalidRecord }
        }
        try title.validate(); try context.validate(); try tags.validate(); try collectionIDs.validate(); try deletedAt.validate()
    }

    /// Bounds for records arriving from iCloud or another device, checked after
    /// `validate()`. They are deliberately not part of `validate()`: a library
    /// built from local Mac imports must keep opening even when one legacy record
    /// exceeds them, while a peer or tampered file must not inflate memory or UI.
    public func validateIncomingBounds() throws {
        guard original.filename.utf8.count <= 255,
              title.versions.allSatisfy({ $0.value.utf8.count <= SyncLimits.maximumTitleBytes }),
              context.versions.allSatisfy({ $0.value.utf8.count <= SyncLimits.maximumContextBytes }),
              tags.versions.allSatisfy({ SyncLimits.validTerms($0.value) }),
              collectionIDs.versions.allSatisfy({ $0.value.count <= SyncLimits.maximumCollectionIDs && Set($0.value).count == $0.value.count }),
              capturedDates.count <= SyncLimits.maximumCapturedDates,
              importKeys.count <= CaptureProvenance.maximumEntries else { throw SyncRecordError.invalidRecord }
    }

    public static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    /// Dotfiles and format characters are legitimate Mac imports; separators,
    /// controls and bidirectional overrides are not. Length is bounded for
    /// incoming records by `validateIncomingBounds()`.
    public static func isSafeFilename(_ value: String) -> Bool {
        SyncLimits.isSafePathComponent(value)
    }

    public var conflicts: [SyncConflict] {
        var result: [SyncConflict] = []
        func add<T>(_ field: SyncField<T>, _ id: String, _ label: String, describe: (T) -> String) {
            if field.hasConflict {
                result.append(.init(id: id, title: label, choices: field.versions.map { .init(id: $0.id, label: describe($0.value)) }))
            }
        }
        if let dismissedTerms { add(dismissedTerms, "dismissedTags", "Dismissed automatic tags") { $0.isEmpty ? "None dismissed" : $0.joined(separator: ", ") } }
        add(title, "title", "Title") { $0 }
        add(context, "context", "Context") { $0.isEmpty ? "No context" : $0 }
        add(tags, "tags", "Tags") { $0.isEmpty ? "No tags" : $0.joined(separator: ", ") }
        add(collectionIDs, "collections", "Collections") { $0.isEmpty ? "No collections" : $0.map(\.uuidString).joined(separator: ", ") }
        add(deletedAt, "trash", "Trash or restore") { $0 == nil ? "Keep in library" : "Keep in Trash" }
        return result
    }

    public mutating func resolve(field: String, choice: String, device: String) throws {
        let next = clock.advanced(by: device)
        func chosen<T>(_ field: SyncField<T>) throws -> T {
            guard let version = field.versions.first(where: { $0.id == choice }) else { throw SyncRecordError.invalidRecord }
            return version.value
        }
        switch field {
        case "dismissedTags":
            guard let field = dismissedTerms else { throw SyncRecordError.invalidRecord }
            dismissedTerms = .init(try chosen(field), clock: next)
        case "title": title.assign(try chosen(title), clock: next)
        case "context": context.assign(try chosen(context), clock: next)
        case "tags": tags.assign(try chosen(tags), clock: next)
        case "collections": collectionIDs.assign(try chosen(collectionIDs), clock: next)
        case "trash": deletedAt.assign(try chosen(deletedAt), clock: next)
        default: throw SyncRecordError.invalidRecord
        }
    }
}

public struct SyncCollection: Codable, Equatable, Sendable, Identifiable {
    public static let maximumSchemaVersion = 4
    public var schemaVersion = 1
    public var id: UUID
    public var name: SyncField<String>
    public var createdAt: Date
    public var rules: SyncField<SmartCollectionRules?>?
    public var membershipAliases: CollectionMembershipAliases?
    /// Absent means the older client has no archive decision; it never means restore.
    public var archived: SyncField<Bool>?
    public var clock: SyncClock {
        name.clock.merged(with: rules?.clock ?? SyncClock()).merged(with: archived?.clock ?? SyncClock())
    }

    public init(id: UUID, name: String, createdAt: Date, device: String) {
        self.id = id; self.name = .init(name, clock: SyncClock().advanced(by: device)); self.createdAt = createdAt
    }
    public mutating func update(name: String, rules: SmartCollectionRules?, archived: Bool? = nil, device: String) {
        let next = clock.advanced(by: device)
        if self.name.value != name { self.name.assign(name, clock: next) }
        if (self.rules?.value ?? nil) != rules {
            self.rules = .init(rules, clock: next); schemaVersion = max(schemaVersion, rules?.usesVersionedMembership == true ? 4 : 2)
        }
        if let archived, self.archived?.value != archived { setArchived(archived, device: device) }
    }
    public mutating func preserveMembershipAliases(_ aliases: CollectionMembershipAliases) {
        guard !aliases.isEmpty else { return }
        membershipAliases = membershipAliases?.merged(with: aliases) ?? aliases
        schemaVersion = max(schemaVersion, 4)
    }
    public mutating func setArchived(_ value: Bool, device: String) {
        archived = .init(value, clock: clock.advanced(by: device))
        schemaVersion = max(schemaVersion, 3)
    }
    public func validate() throws {
        guard (1...Self.maximumSchemaVersion).contains(schemaVersion) else { throw SyncRecordError.unsupportedVersion }
        try name.validate()
        if let membershipAliases {
            guard schemaVersion >= 4, !membershipAliases.isEmpty else { throw SyncRecordError.invalidRecord }
            try membershipAliases.validate()
        }
        if let rules {
            guard schemaVersion >= 2 else { throw SyncRecordError.invalidRecord }
            try rules.validate()
            for version in rules.versions {
                try version.value?.validate()
                guard schemaVersion >= 4 || version.value?.usesVersionedMembership != true else { throw SyncRecordError.invalidRecord }
            }
        }
        if let archived {
            guard schemaVersion >= 3 else { throw SyncRecordError.invalidRecord }
            try archived.validate()
        }
    }
    public func merged(with other: Self) throws -> Self {
        try validate(); try other.validate()
        guard id == other.id else { throw SyncRecordError.invalidRecord }
        var result = self
        result.schemaVersion = max(schemaVersion, other.schemaVersion)
        result.name = try name.merged(with: other.name)
        if let aliases = other.membershipAliases { result.preserveMembershipAliases(aliases) }
        if let left = rules, let right = other.rules { result.rules = try left.merged(with: right) }
        else { result.rules = rules ?? other.rules }
        if let left = archived, let right = other.archived { result.archived = try left.merged(with: right) }
        else { result.archived = archived ?? other.archived }
        result.createdAt = min(createdAt, other.createdAt)
        try result.validate()
        return result
    }
    public var conflicts: [SyncConflict] {
        var result: [SyncConflict] = []
        if name.hasConflict {
            result.append(.init(id: "name", title: "Collection name", choices: name.versions.map { .init(id: $0.id, label: $0.value) }))
        }
        if let rules, rules.hasConflict {
            result.append(.init(id: "rules", title: "Collection rules", choices: rules.versions.map { version in
                let value = version.value
                let label = value.map { "Topics: " + $0.terms.joined(separator: ", ") + "; \($0.included.count) included, \($0.excluded.count) excluded; " + ($0.archived ? "archived" : ($0.pinned ? "pinned" : "unpinned")) } ?? "Manual collection"
                return .init(id: version.id, label: label)
            }))
        }
        if let archived, archived.hasConflict {
            result.append(.init(id: "archived", title: "Collection visibility", choices: archived.versions.map {
                .init(id: $0.id, label: $0.value ? "Archived" : "Visible")
            }))
        }
        return result
    }
    public mutating func resolve(field: String, choice: String, device: String) throws {
        let next = clock.advanced(by: device)
        if field == "name", let value = name.versions.first(where: { $0.id == choice }) {
            name.assign(value.value, clock: next)
        } else if field == "rules", let value = rules?.versions.first(where: { $0.id == choice }) {
            rules = .init(value.value, clock: next)
        } else if field == "archived", let value = archived?.versions.first(where: { $0.id == choice }) {
            archived = .init(value.value, clock: next)
        } else { throw SyncRecordError.invalidRecord }
    }
}

public enum SyncRecordError: LocalizedError {
    case invalidRecord, unsupportedVersion, conflictingRecoveredIdentities
    public var errorDescription: String? {
        switch self {
        case .invalidRecord: "A sync record is damaged or inconsistent. Its contents have been left untouched."
        case .unsupportedVersion: "This library was updated by a newer version of Gather. Update Gather to sync it."
        case .conflictingRecoveredIdentities: "Recovered copies have identical bytes but independent collection choices. Sync is paused to preserve those choices. All originals and metadata are kept."
        }
    }
}

public enum SyncCoding {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}
