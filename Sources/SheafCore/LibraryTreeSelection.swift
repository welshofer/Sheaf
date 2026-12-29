import Foundation

/// A document occurrence, since one document can appear in several tree branches.
public struct LibraryTreeRowID: Hashable, Sendable {
    public let branchID: String
    public let documentID: UUID

    public init(branchID: String, documentID: UUID) {
        self.branchID = branchID
        self.documentID = documentID
    }
}

public enum LibraryTreeSelection {
    /// Bulk actions operate on visible selected occurrences, once per document.
    public static func documentIDs(in rows: Set<LibraryTreeRowID>,
                                   visibleRows: [LibraryTreeRowID]) -> Set<UUID> {
        Set(rows.intersection(Set(visibleRows)).map(\.documentID))
    }

    /// Keep selected visible occurrences, using display order to choose an
    /// occurrence for each remaining requested document. Hidden documents stay absent.
    public static func reconcile(_ selectedRows: Set<LibraryTreeRowID>,
                                 documentIDs: Set<UUID>,
                                 visibleRows: [LibraryTreeRowID]) -> Set<LibraryTreeRowID> {
        var result = Set(selectedRows.intersection(Set(visibleRows)).filter {
            documentIDs.contains($0.documentID)
        })
        var represented = Set(result.map(\.documentID))
        for row in visibleRows where documentIDs.contains(row.documentID) {
            if represented.insert(row.documentID).inserted { result.insert(row) }
        }
        return result
    }
}
