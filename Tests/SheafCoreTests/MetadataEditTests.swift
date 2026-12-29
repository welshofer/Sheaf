import Foundation
import Testing
@testable import SheafCore

@Test func metadataEditsPreserveUntouchedLiveFields() {
    let base = MetadataEdit(title: "Title", context: "Context", tags: ["kept"], collectionIDs: [])
    var mine = base; mine.title = "My title"
    var live = base; live.context = "Another window"; live.collectionIDs = [UUID()]
    let result = MetadataEdit.reconcile(baseline: base, edited: mine, current: live)
    #expect(result.conflicts.isEmpty)
    #expect(result.value.title == mine.title)
    #expect(result.value.context == live.context)
    #expect(result.value.collectionIDs == live.collectionIDs)
}

@Test func metadataConflictsRequireResolutionAgainstCurrentValue() {
    let base = MetadataEdit(title: "Title", context: "Context", tags: [], collectionIDs: [])
    var mine = base; mine.context = "My writing"
    var live = base; live.context = "Synced writing"
    let conflict = MetadataEdit.reconcile(baseline: base, edited: mine, current: live)
    #expect(conflict.conflicts == [.context])
    #expect(conflict.value.context == live.context)
    #expect(MetadataEdit.reconcile(baseline: live, edited: mine, current: live).value.context == mine.context)
    var later = live; later.context = "A newer synced edit"
    #expect(MetadataEdit.reconcile(baseline: live, edited: mine, current: later).conflicts == [.context])
    #expect(MetadataEdit.reconcile(baseline: base, edited: mine, current: mine).conflicts.isEmpty)
}

@Test func fieldDisplayNamesUseEditorLabels() {
    #expect(MetadataEdit.Field.title.displayName == "Title")
    #expect(MetadataEdit.Field.context.displayName == "Notes")
    #expect(MetadataEdit.Field.tags.displayName == "Tags")
    #expect(MetadataEdit.Field.collections.displayName == "Collections")
}
