import Foundation
import Testing
@testable import SheafCore

struct LibraryUpgradeTests {
    @Test func generationsKeepReimportOutsideAnOldPurgePath() throws {
        let digest = String(repeating: "a", count: 64)
        let first = ItemIncarnation.initial(originalSHA256: digest)
        let reimport = ItemIncarnation(originalSHA256: digest, generation: UUID().uuidString, followsRetirements: ["initial"])
        try first.validate(); try reimport.validate()
        #expect(first.relativePath != reimport.relativePath)
        #expect(!reimport.relativePath.hasPrefix(first.relativePath + "/"))
        let staleReplay = ItemIncarnation(originalSHA256: digest, generation: UUID().uuidString, followsRetirements: [])
        #expect(throws: SyncRecordError.self) { try staleReplay.validate() }
        let pathTraversal = ItemIncarnation(originalSHA256: digest, generation: "../initial", followsRetirements: ["initial"])
        #expect(throws: SyncRecordError.self) { try pathTraversal.validate() }
    }

    @Test func retirementRetainsOnlyIdentityAndCannotCrossLibraries() throws {
        let first = LibraryIdentity(), second = LibraryIdentity()
        let marker = ItemRetirement(library: first, incarnation: .initial(originalSHA256: String(repeating: "b", count: 64)), requestID: UUID())
        try marker.validate()
        let bytes = try SyncCoding.encode(marker)
        #expect(try SyncCoding.decode(ItemRetirement.self, from: bytes) == marker)
        #expect(first.cloudPath != second.cloudPath)
        #expect(!first.cloudPath.hasPrefix("Documents/Gather Library/v1/"))
    }

    @Test func checkpointsKeepRetirementsAndRequireCompleteAncestry() throws {
        let library = LibraryIdentity(), a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        let item = ItemIncarnation.initial(originalSHA256: a)
        let marker = ItemRetirement(library: library, incarnation: item, requestID: UUID())
        let first = LibraryCheckpointNode(id: a, parents: [], live: [item], retirements: [])
        let second = LibraryCheckpointNode(id: b, parents: [a], live: [], retirements: [marker])
        #expect(try LibraryCheckpointHistory.heads([first, second], library: library) == [b])
        #expect(throws: LibraryCheckpointHistory.Failure.self) { try LibraryCheckpointHistory.heads([second], library: library) }
        let dropped = LibraryCheckpointNode(id: b, parents: [a], live: [], retirements: [])
        #expect(throws: LibraryCheckpointHistory.Failure.self) { try LibraryCheckpointHistory.heads([first, dropped], library: library) }
        let replay = LibraryCheckpointNode(id: b, parents: [a], live: [item], retirements: [marker])
        #expect(throws: LibraryCheckpointHistory.Failure.self) { try LibraryCheckpointHistory.heads([first, replay], library: library) }
    }

    @Test func competingCheckpointsNeedAnExplicitMerge() throws {
        let library = LibraryIdentity()
        let ids = ["a", "b", "c", "d"].map { String(repeating: $0, count: 64) }
        let root = LibraryCheckpointNode(id: ids[0], parents: [], live: [], retirements: [])
        let left = LibraryCheckpointNode(id: ids[1], parents: [ids[0]], live: [], retirements: [])
        let right = LibraryCheckpointNode(id: ids[2], parents: [ids[0]], live: [], retirements: [])
        #expect(try LibraryCheckpointHistory.heads([root, left, right], library: library) == [ids[1], ids[2]])
        let merge = LibraryCheckpointNode(id: ids[3], parents: [ids[1], ids[2]], live: [], retirements: [])
        #expect(try LibraryCheckpointHistory.heads([root, left, right, merge], library: library) == [ids[3]])
    }

    @Test func reimportsRequireExhaustiveAcyclicRetirementHistory() throws {
        let library = LibraryIdentity(), digest = String(repeating: "c", count: 64)
        let initial = ItemIncarnation.initial(originalSHA256: digest)
        let second = ItemIncarnation(originalSHA256: digest, generation: UUID().uuidString, followsRetirements: ["initial"])
        let markers = [initial, second].map { ItemRetirement(library: library, incarnation: $0, requestID: UUID()) }
        let third = ItemIncarnation(originalSHA256: digest, generation: UUID().uuidString, followsRetirements: ["initial", second.generation])
        try LibraryCheckpointHistory.validate(live: [third], retirements: markers, library: library)
        #expect(throws: LibraryCheckpointHistory.Failure.self) { try LibraryCheckpointHistory.validate(live: [second], retirements: markers, library: library) }
        let stale = ItemIncarnation(originalSHA256: digest, generation: UUID().uuidString, followsRetirements: ["initial"])
        #expect(throws: LibraryCheckpointHistory.Failure.self) { try LibraryCheckpointHistory.validate(live: [stale], retirements: markers, library: library) }
        let other = ItemRetirement(library: library, incarnation: initial, requestID: UUID())
        #expect(throws: LibraryCheckpointHistory.Failure.self) { try LibraryCheckpointHistory.validate(live: [], retirements: markers + [other], library: library) }
        let x = UUID().uuidString, y = UUID().uuidString
        let cyclic = [ItemIncarnation(originalSHA256: digest, generation: x, followsRetirements: [y]),
                      ItemIncarnation(originalSHA256: digest, generation: y, followsRetirements: [x])]
            .map { ItemRetirement(library: library, incarnation: $0, requestID: UUID()) }
        #expect(throws: LibraryCheckpointHistory.Failure.self) { try LibraryCheckpointHistory.validate(live: [], retirements: cyclic, library: library) }
    }
}
