import Foundation

/// Machine labels are searchable immediately; approval copies a label into the user's tags.
public enum AutomaticTags {
    public static func normalize(_ value: String) -> String {
        let normalized = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: SearchEngine.posixLocale)
            .lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return ["ml": "machine learning", "ai": "artificial intelligence", "llm": "large language models",
                "llms": "large language models", "large language model": "large language models"][normalized] ?? normalized
    }

    public static func select(from insights: DocumentInsights?, dismissed: [String] = []) -> [KeywordEvidence] {
        let excluded = Set(dismissed.map(normalize))
        let weak: Set<String> = ["function", "agent", "long term", "international conference", "column space", "result", "method"]
        return Array((insights?.keywords ?? []).filter {
            $0.score >= 4.5 && !excluded.contains(normalize($0.term)) && !weak.contains($0.term)
        }.prefix(12))
    }
}

/// Versioned keys keep content-addressed captures separate from linked source identities.
public enum CollectionMembershipIdentity: Equatable, Sendable {
    case managed(digest: String)
    case linked(id: String)

    public static func linked(_ identity: LinkedPDFIdentity) -> Self { .linked(id: identity.id) }

    public var key: String {
        switch self {
        case .managed(let digest): "v1:managed:" + digest
        case .linked(let id): "v1:linked:" + id
        }
    }

    /// Recovery provenance travels in the existing additive capture-history keys.
    /// It identifies a membership decision, never a file path or folder permission.
    public static func recoveryKey(for identity: LinkedPDFIdentity) -> String {
        "gather:collection-recovery:v1:" + identity.id
    }

    public static func recoveredIDs(in importKeys: [String]) -> Set<String> {
        let prefix = "gather:collection-recovery:v1:"
        return Set(importKeys.compactMap { key in
            guard key.hasPrefix(prefix) else { return nil }
            let id = String(key.dropFirst(prefix.count))
            return SyncDocument.isDigest(id) ? id : nil
        })
    }

    static func isValidKey(_ key: String) -> Bool {
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0] == "v1" && ["managed", "linked"].contains(parts[1]) &&
            SyncDocument.isDigest(String(parts[2]))
    }
}

/// Monotonic identity bindings upgrade digest-only decisions without rewriting
/// their causal registers or resolving concurrent user choices.
public struct CollectionMembershipAliases: Codable, Equatable, Sendable {
    public private(set) var linked: [String: [String]] = [:]
    /// Explicit backups turn linked originals into independent managed rows.
    /// Their stable capture UUID retains membership, without any folder authority.
    public private(set) var recovered: [String: [String]]?
    public init() {}
    public var isEmpty: Bool { linked.isEmpty && (recovered?.isEmpty ?? true) }

    public func identity(for original: CollectionMembershipIdentity, captureID: UUID,
                         importKeys: [String] = []) -> CollectionMembershipIdentity {
        guard case .managed = original else { return original }
        // Existing backups can contain separate same-byte rows. Their exact
        // row binding takes precedence over transport provenance.
        if let ids = recovered?[captureID.uuidString], ids.count == 1 { return .linked(id: ids[0]) }
        let ids = CollectionMembershipIdentity.recoveredIDs(in: importKeys)
        guard ids.count == 1, let id = ids.first else { return original }
        return .linked(id: id)
    }
    public mutating func preserveRecovery(captureID: UUID, identity: LinkedPDFIdentity) {
        var bindings = recovered ?? [:]
        bindings[captureID.uuidString] = Array(Set((bindings[captureID.uuidString] ?? []) + [identity.id])).sorted()
        recovered = bindings
    }

    public mutating func preserve(_ identity: LinkedPDFIdentity, digest: String) {
        let key = CollectionMembershipIdentity.linked(identity).key
        linked[key] = Array(Set((linked[key] ?? []) + [digest])).sorted()
    }
    public func merged(with other: Self) -> Self {
        var result = self
        for (key, digests) in other.linked { result.linked[key] = Array(Set((result.linked[key] ?? []) + digests)).sorted() }
        if let recovered = other.recovered {
            var bindings = result.recovered ?? [:]
            for (key, ids) in recovered { bindings[key] = Array(Set((bindings[key] ?? []) + ids)).sorted() }
            result.recovered = bindings
        }
        return result
    }
    public func validate() throws {
        guard (recovered?.count ?? 0) <= 100_000,
              (recovered ?? [:]).allSatisfy({ key, ids in
                  UUID(uuidString: key)?.uuidString == key && ids.count == 1 && ids.allSatisfy(SyncDocument.isDigest)
              }),
              linked.count <= 100_000, linked.values.reduce(0, { $0 + $1.count }) <= 100_000,
              linked.allSatisfy({ key, digests in
                  key.hasPrefix("v1:linked:") && CollectionMembershipIdentity.isValidKey(key) &&
                  !digests.isEmpty && digests == Array(Set(digests)).sorted() && digests.allSatisfy(SyncDocument.isDigest)
              }) else { throw SyncRecordError.invalidRecord }
    }
}

public struct SmartCollectionRules: Codable, Equatable, Sendable {
    public var terms: [String]
    /// Bare digests are legacy choices. New choices use CollectionMembershipIdentity keys.
    public var included: [String]
    public var excluded: [String]
    /// An explicit reset must suppress legacy digest fallback for this identity alone.
    public var automatic: [String]?
    public var pinned: Bool
    public var archived: Bool

    public init(terms: [String], included: [String] = [], excluded: [String] = [], pinned: Bool = true, archived: Bool = false) {
        self.terms = Array(Set(terms.map(AutomaticTags.normalize))).sorted()
        self.included = Array(Set(included)).sorted(); self.excluded = Array(Set(excluded)).sorted()
        self.pinned = pinned; self.archived = archived
    }

    public var usesVersionedMembership: Bool {
        automatic != nil || (included + excluded).contains { !SyncDocument.isDigest($0) }
    }

    /// Recovery supplies the linked decision only when this collection has no
    /// explicit choice for the managed capture it is being restored into.
    /// Automatic is an explicit choice too; it must not reveal a linked override.
    public func membershipIdentity(for original: CollectionMembershipIdentity, captureID: UUID,
                                   importKeys: [String], aliases: CollectionMembershipAliases) -> CollectionMembershipIdentity {
        if case .managed = original,
           included.contains(original.key) || excluded.contains(original.key) || automatic?.contains(original.key) == true {
            return original
        }
        return aliases.identity(for: original, captureID: captureID, importKeys: importKeys)
    }

    public func membership(for identity: CollectionMembershipIdentity, legacyDigest: String, aliases: CollectionMembershipAliases = .init()) -> Bool? {
        let key = identity.key
        if excluded.contains(key) { return false }
        if included.contains(key) { return true }
        if automatic?.contains(key) == true { return nil }
        let digests = aliases.linked[key] ?? [legacyDigest]
        if digests.contains(where: excluded.contains) { return false }
        if digests.contains(where: included.contains) { return true }
        return nil
    }

    public func contains(identity: CollectionMembershipIdentity, legacyDigest: String, aliases: CollectionMembershipAliases = .init(), terms: [String]) -> Bool {
        guard !archived else { return false }
        return membership(for: identity, legacyDigest: legacyDigest, aliases: aliases) ??
            !Set(self.terms).isDisjoint(with: terms.map(AutomaticTags.normalize))
    }

    public func contains(digest: String, terms: [String]) -> Bool {
        contains(identity: .managed(digest: digest), legacyDigest: digest, terms: terms)
    }

    public mutating func setMembership(_ included: Bool?, identity: CollectionMembershipIdentity) {
        let key = identity.key
        self.included.removeAll { $0 == key }; excluded.removeAll { $0 == key }
        automatic?.removeAll { $0 == key }
        if included == true { self.included.append(key); self.included.sort() }
        else if included == false { excluded.append(key); excluded.sort() }
        else { automatic = Array(Set((automatic ?? []) + [key])).sorted() }
    }

    /// Retained for reading/writing the digest-only collection format.
    public mutating func setMembership(_ included: Bool?, digest: String) {
        self.included.removeAll { $0 == digest }; excluded.removeAll { $0 == digest }
        if included == true { self.included.append(digest); self.included.sort() }
        if included == false { excluded.append(digest); excluded.sort() }
    }

    public func merging(_ other: Self, aliases: CollectionMembershipAliases = .init(), otherAliases: CollectionMembershipAliases = .init()) -> Self {
        let left = materializingLegacyChoices(aliases: aliases), right = other.materializingLegacyChoices(aliases: otherAliases)
        var result = Self(terms: terms + other.terms, included: left.included + right.included,
             excluded: left.excluded + right.excluded, pinned: pinned || other.pinned)
        if automatic != nil || other.automatic != nil {
            result.automatic = Array(Set((automatic ?? []) + (other.automatic ?? []))).sorted()
        }
        return result
    }

    private func materializingLegacyChoices(aliases: CollectionMembershipAliases) -> Self {
        var result = self
        var candidates = aliases.linked
        for digest in (included + excluded).filter(SyncDocument.isDigest) {
            candidates[CollectionMembershipIdentity.managed(digest: digest).key] = [digest]
        }
        for (key, digests) in candidates {
            guard !included.contains(key), !excluded.contains(key), automatic?.contains(key) != true else { continue }
            if digests.contains(where: excluded.contains) { result.excluded.append(key) }
            else if digests.contains(where: included.contains) { result.included.append(key) }
        }
        return result
    }

    public func validate() throws {
        guard !terms.isEmpty, terms.count <= 200, terms.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 160 }),
              included.count <= 100_000, excluded.count <= 100_000, (automatic?.count ?? 0) <= 100_000,
              (included + excluded).allSatisfy({ SyncDocument.isDigest($0) || CollectionMembershipIdentity.isValidKey($0) }),
              (automatic ?? []).allSatisfy(CollectionMembershipIdentity.isValidKey) else { throw SyncRecordError.invalidRecord }
    }
}
