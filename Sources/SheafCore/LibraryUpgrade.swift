import Foundation

/// An upgraded library is a different sync destination. A version marker inside
/// v1 cannot prevent an already-running old client from uploading into v1.
public struct LibraryIdentity: Codable, Equatable, Hashable, Sendable {
    public let version: Int
    public let id: UUID

    public init(id: UUID = UUID()) { version = 2; self.id = id }
    public func validate() throws {
        guard version == 2 else { throw SyncRecordError.unsupportedVersion }
    }
    public var cloudPath: String { "Documents/Gather Library/v2/" + id.uuidString }
}

/// The content digest is still the deduplication key; the incarnation owns the
/// files that one permanent-deletion operation can retire. Reimport must never
/// reuse a retired incarnation's paths.
public struct ItemIncarnation: Codable, Equatable, Hashable, Sendable {
    public let originalSHA256: String
    public let generation: String
    public let followsRetirements: [String]

    public static func initial(originalSHA256: String) -> Self {
        .init(originalSHA256: originalSHA256, generation: "initial", followsRetirements: [])
    }

    public init(originalSHA256: String, generation: String, followsRetirements: [String]) {
        self.originalSHA256 = originalSHA256; self.generation = generation
        self.followsRetirements = followsRetirements.sorted()
    }

    public func validate() throws {
        guard SyncDocument.isDigest(originalSHA256),
              generation == "initial" || UUID(uuidString: generation)?.uuidString == generation,
              followsRetirements.count <= 1_000,
              Set(followsRetirements).count == followsRetirements.count,
              !followsRetirements.contains(generation),
              followsRetirements.allSatisfy({ $0 == "initial" || UUID(uuidString: $0)?.uuidString == $0 }),
              (generation == "initial") == followsRetirements.isEmpty else { throw SyncRecordError.invalidRecord }
    }

    public var relativePath: String { "Items/" + originalSHA256 + "/" + generation }
}

/// Monotonic, minimal retirement history. No title, context, tags, or text.
/// A stale capture cannot create a new generation; only a deliberate reimport
/// following observed retirement history may do that.
public struct ItemRetirement: Codable, Equatable, Hashable, Sendable {
    public let version: Int
    public let library: LibraryIdentity
    public let incarnation: ItemIncarnation
    public let requestID: UUID

    public init(library: LibraryIdentity, incarnation: ItemIncarnation, requestID: UUID) {
        version = 2; self.library = library; self.incarnation = incarnation; self.requestID = requestID
    }

    public func validate() throws {
        guard version == 2 else { throw SyncRecordError.unsupportedVersion }
        try library.validate(); try incarnation.validate()
    }
}

/// Checkpoint ancestry, rather than wall clocks, orders complete library views.
public struct LibraryCheckpointNode: Equatable, Sendable {
    public let id: String
    public let parents: [String]
    public let live: [ItemIncarnation]
    public let retirements: [ItemRetirement]
    public init(id: String, parents: [String], live: [ItemIncarnation], retirements: [ItemRetirement]) {
        self.id = id; self.parents = parents; self.live = live; self.retirements = retirements
    }
}

public enum LibraryCheckpointHistory {
    public enum Failure: Error { case invalid, missingParent, conflictingRetirement }

    public static func validate(live: [ItemIncarnation], retirements: [ItemRetirement], library: LibraryIdentity) throws {
        try library.validate()
        guard live.count <= 100_000, retirements.count <= 100_000,
              Set(live.map(\.originalSHA256)).count == live.count else { throw Failure.invalid }
        var retired: [ItemIncarnation: ItemRetirement] = [:]
        var requests: Set<UUID> = []
        var generations: [String: Set<String>] = [:]
        for marker in retirements {
            try marker.validate()
            guard marker.library == library, requests.insert(marker.requestID).inserted else { throw Failure.invalid }
            guard retired.updateValue(marker, forKey: marker.incarnation) == nil else { throw Failure.conflictingRetirement }
            generations[marker.incarnation.originalSHA256, default: []].insert(marker.incarnation.generation)
        }
        for item in live {
            try item.validate()
            guard retired[item] == nil,
                  Set(item.followsRetirements) == generations[item.originalSHA256, default: []] else { throw Failure.invalid }
        }
        // Retired generations form one exhaustive chain. Cycles and competing
        // reimports must be reconciled explicitly, never ordered by timestamps.
        for chain in Dictionary(grouping: retirements, by: { $0.incarnation.originalSHA256 }).values {
            var preceding: Set<String> = []
            for marker in chain.sorted(by: { $0.incarnation.followsRetirements.count < $1.incarnation.followsRetirements.count }) {
                guard Set(marker.incarnation.followsRetirements) == preceding,
                      preceding.insert(marker.incarnation.generation).inserted else { throw Failure.invalid }
            }
        }
    }

    public static func heads(_ nodes: [LibraryCheckpointNode], library: LibraryIdentity) throws -> [String] {
        guard nodes.count <= 256, Set(nodes.map(\.id)).count == nodes.count else { throw Failure.invalid }
        let indexed = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var referenced: Set<String> = []
        var pending = Set(indexed.keys)
        var visited: Set<String> = []
        for node in nodes {
            guard SyncDocument.isDigest(node.id), node.parents.count <= 256,
                  Set(node.parents).count == node.parents.count, !node.parents.contains(node.id),
                  node.parents.allSatisfy(SyncDocument.isDigest) else { throw Failure.invalid }
            try validate(live: node.live, retirements: node.retirements, library: library)
            let retired = Set(node.retirements), retiredItems = Set(node.retirements.map(\.incarnation)), live = Set(node.live)
            for parentID in node.parents {
                guard let parent = indexed[parentID] else { throw Failure.missingParent }
                guard Set(parent.retirements).isSubset(of: retired),
                      Set(parent.live).isSubset(of: live.union(retiredItems)) else { throw Failure.invalid }
                referenced.insert(parentID)
            }
        }
        while !pending.isEmpty {
            let ready = pending.filter { Set(indexed[$0]!.parents).isSubset(of: visited) }
            guard !ready.isEmpty else { throw Failure.invalid }
            visited.formUnion(ready); pending.subtract(ready)
        }
        return Set(indexed.keys).subtracting(referenced).sorted()
    }
}
