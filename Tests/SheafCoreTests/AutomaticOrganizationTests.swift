import Foundation
import Testing
@testable import SheafCore

private let digest = String(repeating: "a", count: 64)
private let otherDigest = String(repeating: "b", count: 64)
private func evidence(_ term: String, score: Double = 9) -> KeywordEvidence {
    .init(term: term, label: term.capitalized, score: score, pageNumber: 1, snippet: term, source: "text")
}

@Test func automaticTagsAreBoundedGroundedAndRespectDismissals() {
    let insights = DocumentInsights(originalSHA256: digest,
        keywords: [evidence("leica"), evidence("function"), evidence("photography", score: 2), evidence("machine learning")], sampledPages: 1, totalPages: 1)
    #expect(AutomaticTags.select(from: insights, dismissed: ["LEICA"]).map(\.term) == ["machine learning"])
    #expect(insights.keywords.count == 4) // Filtering does not mutate the derived evidence.
}

@Test func automaticTagsAreSearchableWithoutBecomingPersonalTags() {
    var document = SearchDocument(id: UUID(), title: "Camera guide", context: "", tags: [], kind: .pdf, pages: [], capturedAt: .now)
    document.automaticTags = ["Leica", "machine learning"]
    #expect(SearchEngine.search("#leica", in: [document]).first?.reason == "Matched automatic tags")
    #expect(SearchEngine.search("#\"machine learning\" type:pdf", in: [document]).count == 1)
    #expect(SearchEngine.search("machine learning", in: [document]).count == 1)
    #expect(document.tags.isEmpty)
    document.automaticTags = []
    #expect(SearchEngine.search("#leica", in: [document]).isEmpty)
}

@Test func explicitMembershipWinsAndMergesKeepExclusions() throws {
    var rules = SmartCollectionRules(terms: ["Leica"])
    #expect(rules.contains(digest: digest, terms: ["LEICA"]))
    rules.setMembership(false, digest: digest)
    #expect(!rules.contains(digest: digest, terms: ["leica"]))
    rules.setMembership(true, digest: otherDigest)
    #expect(rules.contains(digest: otherDigest, terms: []))
    let merged = rules.merging(.init(terms: ["Photography"], included: [digest]))
    #expect(!merged.contains(digest: digest, terms: ["photography"]))
    #expect(merged.terms == ["leica", "photography"])
    rules.setMembership(nil, digest: digest)
    #expect(rules.contains(digest: digest, terms: ["leica"]))
    try merged.validate()
    #expect(throws: SyncRecordError.self) { try SmartCollectionRules(terms: ["a"], included: ["not-a-hash"]).validate() }
}

private func syncDocument(device: String) -> SyncDocument {
    SyncDocument(id: digest, original: .init(captureID: UUID(), filename: "Fixture.pdf", byteCount: 20, kind: .pdf,
        sourceURL: nil, captureSource: "Test", capturedAt: .now), title: "Guide", context: "", tags: ["Mine"],
        collectionIDs: [], deletedAt: nil, capturedDates: [.now], importKeys: [], device: device)
}

@Test func tagDismissalConflictsSurviveUntilExplicitlyResolved() throws {
    let a = UUID().uuidString, b = UUID().uuidString
    let base = syncDocument(device: a)
    #expect(try SyncCoding.decode(SyncDocument.self, from: SyncCoding.encode(base)).dismissedTerms == nil)
    var left = base, right = base
    left.updateDismissedTerms(["leica"], device: a)
    right.updateDismissedTerms(["photography"], device: b)
    var merged = try left.merged(with: right)
    #expect(merged.schemaVersion == 4)
    #expect(merged.dismissedTerms?.hasConflict == true)
    #expect(merged.tags.value == ["Mine"])
    let conflict = try #require(merged.conflicts.first { $0.id == "dismissedTags" })
    let choice = try #require(conflict.choices.first { $0.label == "leica" })
    try merged.resolve(field: "dismissedTags", choice: choice.id, device: a)
    merged = try merged.merged(with: right)
    #expect(merged.dismissedTerms?.value == ["leica"])
    #expect(merged.conflicts.isEmpty)
    merged.updateDismissedTerms([], device: b)
    #expect(try merged.merged(with: left).dismissedTerms?.value == [])
}

@Test func savedCollectionRulesSyncWithIndependentRenamesAndConflicts() throws {
    let a = UUID().uuidString, b = UUID().uuidString
    let base = SyncCollection(id: UUID(), name: "Leica", createdAt: .now, device: a)
    var left = base, right = base
    left.update(name: "My cameras", rules: nil, device: a)
    right.update(name: "Leica", rules: .init(terms: ["leica"], excluded: [digest]), device: b)
    var merged = try left.merged(with: right)
    #expect(merged.name.value == "My cameras")
    #expect(merged.rules?.value?.excluded == [digest])
    #expect(merged.conflicts.isEmpty)
    #expect(merged.schemaVersion == 2)
    left = merged; right = merged
    left.update(name: "My cameras", rules: .init(terms: ["leica"], included: [digest]), device: a)
    right.update(name: "My cameras", rules: .init(terms: ["photography"], excluded: [digest]), device: b)
    merged = try left.merged(with: right)
    let conflict = try #require(merged.conflicts.first { $0.id == "rules" })
    try merged.resolve(field: "rules", choice: conflict.choices[0].id, device: a)
    #expect(try merged.merged(with: right).conflicts.isEmpty)
    try merged.validate()
    #expect(try SyncCoding.decode(SyncCollection.self, from: SyncCoding.encode(merged)) == merged)
}


@Test func manualCollectionArchiveMergesWithoutLosingNamesRulesOrHistory() throws {
    let a = UUID().uuidString, b = UUID().uuidString
    let original = SyncCollection(id: UUID(), name: "Personal shelf", createdAt: .now, device: a)
    var archived = original, renamed = original
    archived.setArchived(true, device: a)
    renamed.update(name: "Renamed offline", rules: nil, device: b)
    var merged = try archived.merged(with: renamed)
    #expect(merged.schemaVersion == 3 && merged.archived?.value == true)
    #expect(merged.rules == nil && merged.name.value == "Renamed offline")
    #expect(try renamed.merged(with: archived) == merged)
    #expect(try SyncCoding.decode(SyncCollection.self, from: SyncCoding.encode(merged)) == merged)
    var restored = merged
    restored.setArchived(false, device: b)
    #expect(try restored.merged(with: archived).archived?.value == false)
    #expect(restored.schemaVersion == 3)
    var otherDecision = merged
    otherDecision.setArchived(true, device: a)
    merged = try restored.merged(with: otherDecision)
    #expect(merged.archived?.hasConflict == true)
    let conflict = try #require(merged.conflicts.first { $0.id == "archived" })
    let visible = try #require(conflict.choices.first { $0.label == "Visible" })
    try merged.resolve(field: "archived", choice: visible.id, device: a)
    merged = try merged.merged(with: otherDecision)
    #expect(merged.archived?.value == false && merged.conflicts.isEmpty)
    merged.update(name: "Saved smart shelf", rules: .init(terms: ["leica"]), device: b)
    #expect(merged.schemaVersion == 3 && merged.archived?.value == false)
    try merged.validate()

    var leftName = original, rightName = original
    leftName.update(name: "Left name", rules: nil, device: a)
    rightName.update(name: "Right name", rules: nil, device: b)
    var nameConflict = try leftName.merged(with: rightName)
    let history = nameConflict.name
    nameConflict.setArchived(true, device: a)
    #expect(nameConflict.name == history && nameConflict.name.hasConflict)
}

@Test func archivedCollectionFormatStopsOldClientsInsteadOfDroppingItsState() throws {
    let device = UUID().uuidString
    let base = SyncCollection(id: UUID(), name: "Manual shelf", createdAt: .now, device: device)
    let old = try SyncCoding.decode(LegacyCollectionV2.self, from: SyncCoding.encode(base))
    try old.validate()
    #expect(try SyncCoding.decode(SyncCollection.self, from: SyncCoding.encode(old)) == base)
    var archived = base
    archived.setArchived(true, device: device)
    let decodedByOld = try SyncCoding.decode(LegacyCollectionV2.self, from: SyncCoding.encode(archived))
    #expect(throws: SyncRecordError.unsupportedVersion) { try decodedByOld.validate() }
    #expect(throws: SyncRecordError.unsupportedVersion) { _ = try old.merged(with: decodedByOld) }
    // This is the real old decoder's lossy behavior if the schema guard were omitted.
    let lost = try SyncCoding.decode(SyncCollection.self, from: SyncCoding.encode(decodedByOld))
    #expect(lost.archived == nil)
    var restored = archived
    restored.setArchived(false, device: device)
    #expect(throws: SyncRecordError.unsupportedVersion) {
        try SyncCoding.decode(LegacyCollectionV2.self, from: SyncCoding.encode(restored)).validate()
    }
    var invalid = archived
    invalid.schemaVersion = 2
    #expect(throws: SyncRecordError.invalidRecord) { try invalid.validate() }
}

// Frozen collection decoder/validator/merger from a537795, before archive registers.
private struct LegacyCollectionV2: Codable, Equatable, Sendable, Identifiable {
    public var schemaVersion = 1
    public var id: UUID
    public var name: SyncField<String>
    public var createdAt: Date
    public var rules: SyncField<SmartCollectionRules?>?
    public var clock: SyncClock { name.clock.merged(with: rules?.clock ?? SyncClock()) }

    public init(id: UUID, name: String, createdAt: Date, device: String) {
        self.id = id; self.name = .init(name, clock: SyncClock().advanced(by: device)); self.createdAt = createdAt
    }
    public mutating func update(name: String, rules: SmartCollectionRules?, device: String) {
        let next = clock.advanced(by: device)
        if self.name.value != name { self.name.assign(name, clock: next) }
        if (self.rules?.value ?? nil) != rules {
            self.rules = .init(rules, clock: next); schemaVersion = 2
        }
    }
    public func validate() throws {
        guard (1...2).contains(schemaVersion) else { throw SyncRecordError.unsupportedVersion }
        try name.validate()
        if let rules {
            guard schemaVersion == 2 else { throw SyncRecordError.invalidRecord }
            try rules.validate()
            for version in rules.versions { try version.value?.validate() }
        }
    }
    public func merged(with other: Self) throws -> Self {
        try validate(); try other.validate()
        guard id == other.id else { throw SyncRecordError.invalidRecord }
        var result = self
        result.schemaVersion = max(schemaVersion, other.schemaVersion)
        result.name = try name.merged(with: other.name)
        if let left = rules, let right = other.rules { result.rules = try left.merged(with: right) }
        else { result.rules = rules ?? other.rules }
        result.createdAt = min(createdAt, other.createdAt)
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
        return result
    }
    public mutating func resolve(field: String, choice: String, device: String) throws {
        let next = clock.advanced(by: device)
        if field == "name", let value = name.versions.first(where: { $0.id == choice }) {
            name.assign(value.value, clock: next)
        } else if field == "rules", let value = rules?.versions.first(where: { $0.id == choice }) {
            rules = .init(value.value, clock: next)
        } else { throw SyncRecordError.invalidRecord }
    }
}

@Test func linkedMembershipUsesSourceIdentityInsteadOfContentRevision() throws {
    let folder = UUID()
    let first = try LinkedPDFIdentity(folderID: folder, relativePath: "One.pdf")
    let second = try LinkedPDFIdentity(folderID: folder, relativePath: "Two.pdf")
    let anotherFolder = try LinkedPDFIdentity(folderID: UUID(), relativePath: "One.pdf")
    var rules = SmartCollectionRules(terms: ["topic"])
    rules.setMembership(true, identity: .linked(first))
    rules.setMembership(false, identity: .linked(second))
    #expect(rules.contains(identity: .linked(first), legacyDigest: otherDigest, terms: []))
    #expect(!rules.contains(identity: .linked(second), legacyDigest: digest, terms: ["topic"]))
    #expect(!rules.contains(identity: .linked(anotherFolder), legacyDigest: digest, terms: []))
    #expect(!rules.contains(digest: digest, terms: []))
    rules.setMembership(true, identity: .managed(digest: digest))
    #expect(rules.contains(digest: digest, terms: []))
    #expect(!rules.contains(identity: .linked(second), legacyDigest: digest, terms: ["topic"]))
    try rules.validate()
    #expect(try SyncCoding.decode(SmartCollectionRules.self, from: SyncCoding.encode(rules)) == rules)
}

@Test func legacyMembershipMigrationPreservesManagedDecisionsAndIndependentResets() throws {
    let first = try LinkedPDFIdentity(folderID: UUID(), relativePath: "One.pdf")
    let second = try LinkedPDFIdentity(folderID: first.folderID, relativePath: "Two.pdf")
    var aliases = CollectionMembershipAliases()
    aliases.preserve(first, digest: digest); aliases.preserve(second, digest: digest)
    aliases.preserve(first, digest: digest)
    var rules = SmartCollectionRules(terms: ["topic"], included: [digest])
    #expect(rules.contains(identity: .linked(first), legacyDigest: otherDigest, aliases: aliases, terms: []))
    rules.setMembership(nil, identity: .linked(first))
    #expect(!rules.contains(identity: .linked(first), legacyDigest: digest, aliases: aliases, terms: []))
    #expect(rules.contains(identity: .linked(second), legacyDigest: digest, aliases: aliases, terms: []))
    #expect(rules.contains(digest: digest, terms: []))
    #expect(rules.contains(identity: .linked(first), legacyDigest: otherDigest, aliases: aliases, terms: ["topic"]))
    let excluded = SmartCollectionRules(terms: ["topic"], excluded: [digest])
    #expect(!excluded.contains(identity: .linked(first), legacyDigest: otherDigest, aliases: aliases, terms: ["topic"]))
    let merged = rules.merging(excluded)
    #expect(!merged.contains(identity: .linked(second), legacyDigest: otherDigest, aliases: aliases, terms: ["topic"]))
    try aliases.validate(); try merged.validate()
}

@Test func collectionIdentityMigrationDoesNotResolveConcurrentRules() throws {
    let a = UUID().uuidString, b = UUID().uuidString
    let identity = try LinkedPDFIdentity(folderID: UUID(), relativePath: "One.pdf")
    let base = SyncCollection(id: UUID(), name: "Shelf", createdAt: .now, device: a)
    var left = base, right = base
    left.update(name: "Shelf", rules: .init(terms: ["topic"], included: [digest]), device: a)
    right.update(name: "Shelf", rules: .init(terms: ["topic"], excluded: [digest]), device: b)
    var merged = try left.merged(with: right)
    let priorRules = merged.rules
    var aliases = CollectionMembershipAliases(); aliases.preserve(identity, digest: digest)
    merged.preserveMembershipAliases(aliases)
    #expect(merged.rules == priorRules && merged.rules?.hasConflict == true)
    #expect(try merged.merged(with: left) == merged)
    #expect(try right.merged(with: merged) == merged)
    #expect(merged.schemaVersion == 4)
    let conflict = try #require(merged.conflicts.first { $0.id == "rules" })
    let choice = try #require(merged.rules?.versions.first { $0.value?.excluded == [digest] })
    #expect(conflict.choices.contains { $0.id == choice.id })
    try merged.resolve(field: "rules", choice: choice.id, device: a)
    #expect(merged.rules?.hasConflict == false && merged.membershipAliases == aliases)
    #expect(merged.rules?.value?.contains(identity: .linked(identity), legacyDigest: otherDigest,
        aliases: aliases, terms: ["topic"]) == false)
    try merged.validate()
    #expect(try SyncCoding.decode(SyncCollection.self, from: SyncCoding.encode(merged)) == merged)
}

@Test func versionedMembershipRequiresCollectionSchemaFourIncludingConflictAlternatives() throws {
    let a = UUID().uuidString, b = UUID().uuidString
    var old = SyncCollection(id: UUID(), name: "Shelf", createdAt: .now, device: a)
    old.update(name: "Shelf", rules: .init(terms: ["topic"], included: [digest]), device: a)
    old.setArchived(false, device: a)
    let oldData = try SyncCoding.encode(old)
    try SyncCoding.decode(LegacyCollectionV3.self, from: oldData).validate()
    #expect(try SyncCoding.decode(SyncCollection.self, from: oldData) == old)
    var rules = try #require(old.rules?.value)
    let identity = try LinkedPDFIdentity(folderID: UUID(), relativePath: "One.pdf")
    rules.setMembership(nil, identity: .linked(identity))
    var current = old
    current.update(name: "Shelf", rules: rules, device: a)
    current.setArchived(true, device: a)
    #expect(current.schemaVersion == 4)
    #expect(throws: SyncRecordError.unsupportedVersion) {
        try SyncCoding.decode(LegacyCollectionV3.self, from: SyncCoding.encode(current)).validate()
    }
    let oldReencoded = try SyncCoding.encode(SyncCoding.decode(LegacyCollectionV3.self, from: SyncCoding.encode(current)))
    let lossy = try SyncCoding.decode(SyncCollection.self, from: oldReencoded)
    #expect(lossy.rules?.value?.automatic == nil && current.rules?.value?.automatic?.isEmpty == false)
    var other = old
    other.update(name: "Shelf", rules: .init(terms: ["other"]), device: b)
    var conflicted = try current.merged(with: other)
    #expect(conflicted.rules?.hasConflict == true)
    conflicted.schemaVersion = 3
    #expect(throws: SyncRecordError.invalidRecord) { try conflicted.validate() }
    var aliases = CollectionMembershipAliases(); aliases.preserve(identity, digest: digest)
    var migrated = old; migrated.preserveMembershipAliases(aliases)
    #expect(migrated.schemaVersion == 4 && migrated.rules == old.rules)
    migrated.schemaVersion = 3
    #expect(throws: SyncRecordError.invalidRecord) { try migrated.validate() }
    for key in ["v2:linked:" + digest, "v1:linked:bad", "v1:other:" + digest] {
        #expect(throws: SyncRecordError.invalidRecord) { try SmartCollectionRules(terms: ["topic"], included: [key]).validate() }
    }
}

// Frozen pre-identity collection shape. Its version gate must stop a lossy re-encode.
private struct LegacyCollectionV3: Codable {
    struct Rules: Codable, Equatable, Sendable {
        var terms: [String]; var included: [String]; var excluded: [String]
        var pinned: Bool; var archived: Bool
    }
    var schemaVersion: Int
    var id: UUID
    var name: SyncField<String>
    var createdAt: Date
    var rules: SyncField<Rules?>?
    var archived: SyncField<Bool>?
    func validate() throws {
        guard (1...3).contains(schemaVersion) else { throw SyncRecordError.unsupportedVersion }
    }
}

@Test func mergingVersionedAndLegacyMembershipStillGivesExclusionsPriority() throws {
    let identity = try LinkedPDFIdentity(folderID: UUID(), relativePath: "Source.pdf")
    var aliases = CollectionMembershipAliases(); aliases.preserve(identity, digest: digest)
    var included = SmartCollectionRules(terms: ["topic"])
    included.setMembership(true, identity: .linked(identity))
    included.setMembership(true, identity: .managed(digest: digest))
    let excluded = SmartCollectionRules(terms: ["topic"], excluded: [digest])
    let merged = included.merging(excluded, otherAliases: aliases)
    #expect(!merged.contains(identity: .linked(identity), legacyDigest: otherDigest, aliases: aliases, terms: ["topic"]))
    #expect(!merged.contains(digest: digest, terms: ["topic"]))
    #expect(merged == excluded.merging(included, aliases: aliases))
    try merged.validate()
}

@Test func recoveryAliasesRetainIndependentLinkedChoicesAndRejectAmbiguousMappings() throws {
    let first = try LinkedPDFIdentity(folderID: UUID(), relativePath: "First.pdf")
    let second = try LinkedPDFIdentity(folderID: first.folderID, relativePath: "Second.pdf")
    let firstCapture = UUID(), secondCapture = UUID()
    var aliases = CollectionMembershipAliases()
    aliases.preserveRecovery(captureID: firstCapture, identity: first)
    aliases.preserveRecovery(captureID: secondCapture, identity: second)
    try aliases.validate()
    var rules = SmartCollectionRules(terms: ["topic"])
    rules.setMembership(true, identity: .linked(first)); rules.setMembership(false, identity: .linked(second))
    #expect(rules.contains(identity: aliases.identity(for: .managed(digest: digest), captureID: firstCapture), legacyDigest: digest, terms: []))
    #expect(!rules.contains(identity: aliases.identity(for: .managed(digest: digest), captureID: secondCapture), legacyDigest: digest, terms: ["topic"]))
    #expect(aliases.identity(for: .managed(digest: digest), captureID: UUID()) == .managed(digest: digest))
    #expect(try SyncCoding.decode(CollectionMembershipAliases.self, from: SyncCoding.encode(aliases)) == aliases)
    let device = UUID().uuidString
    var left = SyncCollection(id: UUID(), name: "Recovered", createdAt: .now, device: device)
    left.update(name: left.name.value, rules: rules, device: device)
    left.preserveMembershipAliases(aliases)
    var right = left
    var ambiguous = CollectionMembershipAliases(); ambiguous.preserveRecovery(captureID: firstCapture, identity: second)
    right.membershipAliases = ambiguous
    try right.validate()
    #expect(throws: SyncRecordError.invalidRecord) { _ = try left.merged(with: right) }
    var empty = left; empty.membershipAliases = .init()
    #expect(throws: SyncRecordError.invalidRecord) { try empty.validate() }
}

@Test func recoveredMembershipSurvivesLocalIDsAndOriginalProvenanceChanges() throws {
    let first = try LinkedPDFIdentity(folderID: UUID(), relativePath: "First.pdf")
    let second = try LinkedPDFIdentity(folderID: first.folderID, relativePath: "Second.pdf")
    let token = CollectionMembershipIdentity.recoveryKey(for: first)
    var aliases = CollectionMembershipAliases()
    let capture = UUID()
    aliases.preserveRecovery(captureID: capture, identity: second)
    #expect(aliases.identity(for: .managed(digest: digest), captureID: UUID(), importKeys: [token]) == .linked(first))
    #expect(aliases.identity(for: .managed(digest: digest), captureID: capture, importKeys: [token]) == .linked(second))
    #expect(aliases.identity(for: .linked(second), captureID: UUID(), importKeys: [token]) == .linked(second))
    #expect(CollectionMembershipIdentity.recoveredIDs(in: ["gather:collection-recovery:v1:../fake"]).isEmpty)
    let original = SyncOriginal(captureID: UUID(), filename: "First.pdf", byteCount: 12, kind: .pdf,
        sourceURL: nil, captureSource: "Backup", capturedAt: Date(timeIntervalSince1970: 20))
    let recovered = SyncDocument(id: digest, original: original, title: "First", context: "", tags: [],
        collectionIDs: [], deletedAt: nil, capturedDates: [original.capturedAt], importKeys: [token], device: UUID().uuidString)
    let earlierOriginal = SyncOriginal(captureID: UUID(), filename: "Earlier.pdf", byteCount: 12, kind: .pdf,
        sourceURL: nil, captureSource: "File import", capturedAt: Date(timeIntervalSince1970: 10))
    let earlier = SyncDocument(id: digest, original: earlierOriginal, title: "Earlier", context: "", tags: [],
        collectionIDs: [], deletedAt: nil, capturedDates: [earlierOriginal.capturedAt], importKeys: [], device: UUID().uuidString)
    let merged = try recovered.merged(with: earlier)
    #expect(merged.original.captureID == earlierOriginal.captureID)
    #expect(merged.importKeys == [token])
    #expect(aliases.identity(for: .managed(digest: digest), captureID: UUID(), importKeys: merged.importKeys) == .linked(first))
    var different = recovered
    different.importKeys = [CollectionMembershipIdentity.recoveryKey(for: second)]
    #expect(throws: SyncRecordError.conflictingRecoveredIdentities) { _ = try recovered.merged(with: different) }
    different.importKeys.append(token)
    #expect(throws: SyncRecordError.conflictingRecoveredIdentities) { try different.validate() }
}


@Test func recoveredMembershipRespectsPerCollectionManagedChoicesAndCausalConflicts() throws {
    let linked = try LinkedPDFIdentity(folderID: UUID(), relativePath: "Recovered.pdf")
    let managed = CollectionMembershipIdentity.managed(digest: digest)
    let capture = UUID()
    let keys = [CollectionMembershipIdentity.recoveryKey(for: linked)]
    let aliases = CollectionMembershipAliases()
    for choice in [true as Bool?, false as Bool?, nil as Bool?] {
        var rules = SmartCollectionRules(terms: ["topic"], excluded: [digest])
        rules.setMembership(choice == false, identity: .linked(linked))
        rules.setMembership(choice, identity: managed)
        let identity = rules.membershipIdentity(for: managed, captureID: capture, importKeys: keys, aliases: aliases)
        #expect(identity == managed)
        #expect(rules.contains(identity: identity, legacyDigest: digest, terms: ["topic"]) == (choice != false))
        #expect(rules.contains(identity: identity, legacyDigest: digest, terms: []) == (choice == true))
        #expect(rules.membershipIdentity(for: .linked(linked), captureID: capture, importKeys: keys, aliases: aliases) == .linked(linked))
    }
    var linkedRules = SmartCollectionRules(terms: ["absent"])
    linkedRules.setMembership(true, identity: .linked(linked))
    #expect(linkedRules.membershipIdentity(for: managed, captureID: capture, importKeys: keys, aliases: aliases) == .linked(linked))
    // An unsaved Automatic edit must already use the managed choice in the editor.
    var draft = linkedRules
    draft.setMembership(nil, identity: managed)
    #expect(draft.membershipIdentity(for: managed, captureID: capture, importKeys: keys, aliases: aliases) == managed)
    let a = UUID().uuidString, b = UUID().uuidString
    let base = SyncCollection(id: UUID(), name: "Recovered", createdAt: .now, device: a)
    var left = base, right = base
    left.update(name: base.name.value, rules: linkedRules, device: a)
    right.update(name: base.name.value, rules: draft, device: b)
    let forward = try left.merged(with: right)
    let reverse = try right.merged(with: left)
    #expect(forward == reverse)
    #expect(forward.rules?.hasConflict == true)
    let before = try SyncCoding.encode(forward)
    let selected = try #require(forward.rules?.value)
    _ = selected.membershipIdentity(for: managed, captureID: capture, importKeys: keys, aliases: aliases)
    #expect(try SyncCoding.encode(forward) == before)
    #expect(forward.rules?.versions.count == 2)
}
