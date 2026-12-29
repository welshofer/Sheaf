import Foundation
import Testing
@testable import SheafCore

@Suite struct LibraryTreeSelectionTests {
    private let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let secondID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private let hiddenID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    private func row(_ branch: String, _ document: UUID) -> LibraryTreeRowID {
        LibraryTreeRowID(branchID: branch, documentID: document)
    }

    @Test func overlappingBranchesProduceOneBulkIDPerDocument() {
        let library = row("library", firstID)
        let collection = row("collection", firstID)
        let other = row("collection", secondID)
        #expect(library != collection)
        #expect(LibraryTreeSelection.documentIDs(in: [library, collection, other],
                                                 visibleRows: [library, collection, other]) == [firstID, secondID])
    }

    @Test func collapseRemovesHiddenOccurrencesWithoutSelectingOtherOccurrences() {
        let retained = row("expanded", firstID)
        let collapsedDuplicate = row("collapsed", firstID)
        let collapsedOnly = row("collapsed", secondID)
        let unselectedOccurrence = row("expanded", secondID)
        let visible = [retained, unselectedOccurrence]
        let selected: Set<LibraryTreeRowID> = [retained, collapsedDuplicate, collapsedOnly]
        let eligible = LibraryTreeSelection.documentIDs(in: selected, visibleRows: visible)
        #expect(eligible == [firstID])
        #expect(LibraryTreeSelection.reconcile(selected, documentIDs: eligible,
                                              visibleRows: visible) == [retained])
    }

    @Test func reconcilePreservesSelectedOccurrencesInsteadOfMovingToFirstBranch() {
        let first = row("library", firstID)
        let later = row("collection", firstID)
        let visible = [first, later]
        #expect(LibraryTreeSelection.reconcile([later], documentIDs: [firstID],
                                              visibleRows: visible) == [later])
        #expect(LibraryTreeSelection.reconcile([first, later], documentIDs: [firstID],
                                              visibleRows: visible) == [first, later])
    }

    @Test func reconcileUsesFirstVisibleOccurrenceForUnrepresentedRequestedDocuments() {
        let hidden = row("collapsed", firstID)
        let first = row("recent", firstID)
        let later = row("library", firstID)
        let second = row("library", secondID)
        let visible = [first, later, second]
        let result = LibraryTreeSelection.reconcile([hidden], documentIDs: [firstID, secondID],
                                                   visibleRows: visible)
        #expect(result == [first, second])
        #expect(LibraryTreeSelection.reconcile(result, documentIDs: [firstID, secondID],
                                              visibleRows: visible) == result)
    }

    @Test func hiddenDocumentsCannotEnterBulkSelectionOrReconciliation() {
        let visible = row("library", firstID)
        let hidden = row("collapsed", hiddenID)
        #expect(LibraryTreeSelection.documentIDs(in: [visible, hidden], visibleRows: [visible]) == [firstID])
        #expect(LibraryTreeSelection.reconcile([visible, hidden], documentIDs: [firstID, hiddenID],
                                              visibleRows: [visible]) == [visible])
        #expect(LibraryTreeSelection.documentIDs(in: [hidden], visibleRows: []) == [])
        #expect(LibraryTreeSelection.reconcile([hidden], documentIDs: [hiddenID], visibleRows: []) == [])
    }

    @Test func reconcileRemovesDeselectedDocuments() {
        let first = row("library", firstID)
        let second = row("library", secondID)
        #expect(LibraryTreeSelection.reconcile([first, second], documentIDs: [secondID],
                                              visibleRows: [first, second]) == [second])
        #expect(LibraryTreeSelection.reconcile([first, second], documentIDs: [],
                                              visibleRows: [first, second]) == [])
    }
}
