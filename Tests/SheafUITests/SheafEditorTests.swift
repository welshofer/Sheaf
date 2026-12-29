import XCTest

/// The title, notes, tags, and collections editor. These checks type but never
/// save, and each discards what it typed, except the check of a field that changed
/// elsewhere: it saves, and then saves the fixture's tags back. The check that makes
/// a collection in the editor deletes it again. So the fixture's values are unchanged
/// when they finish and no typing is kept for the next check.
@MainActor final class SheafEditorTests: SheafUITestCase {
    /// The tags the fixture gives its guide, as the editor's Tags field shows them.
    private static let guideTags = "smoke-test, reading"

    func testEditorAsksBeforeDiscardingChanges() async throws {
        try await launchSheaf()
        await openGuide()
        await openEditorFromDetails()
        let notes = notesField
        await waitUntil("the editor shows the fixture notes") {
            notes.exists && (notes.value as? String) == Self.guideNotes
        }

        // With no changes, Cancel closes the editor at once.
        await tap(cancelButton, "Cancel in the editor")
        await waitUntil("the unchanged editor closes") { !notes.exists }
        XCTAssertFalse(discardPrompt.exists, "Cancel asked to discard changes although nothing was changed")

        // After typing, Cancel asks first, and Keep editing keeps the text.
        await openEditorFromDetails()
        await tap(notes, "the Notes field")
        let marker = " unsaved-marker"
        notes.typeText(marker)
        await waitUntil("the Notes field holds the typed text") {
            (notes.value as? String)?.contains(marker) == true
        }
        await tap(cancelButton, "Cancel in the edited editor")
        let prompt = discardPrompt
        await waitUntil("Cancel asks \"Discard these changes?\"") { prompt.exists }
        await keepEditing()
        await waitUntil("the prompt goes away") { !prompt.exists }
        XCTAssertTrue(notes.exists, "Keep editing closed the editor")
        XCTAssertTrue((notes.value as? String)?.contains(marker) == true,
                      "Keep editing lost the typed text: \(String(describing: notes.value))")

        // Swiping the edited editor down asks too, and Discard changes closes it without saving.
        swipeSheetDown()
        await waitUntil("the swipe asks \"Discard these changes?\"") { prompt.exists }
        XCTAssertTrue(notes.exists, "The swipe closed the edited editor")
        await tap(app.buttons["Discard changes"].firstMatch, "Discard changes")
        await waitUntil("the discarded editor closes") { !notes.exists }
        let savedNotes = app.staticTexts[Self.guideNotes].firstMatch
        await waitUntil("Details still shows the fixture notes") { savedNotes.exists }

        // Reopening shows the notes as they were.
        await openEditorFromDetails()
        await waitUntil("the reopened editor shows the fixture notes unchanged") {
            notes.exists && (notes.value as? String) == Self.guideNotes
        }
        // With no changes, a swipe closes the editor without asking.
        swipeSheetDown()
        await waitUntil("the swiped, unchanged editor closes") { !notes.exists }
        XCTAssertFalse(prompt.exists, "A swipe asked to discard changes although nothing was changed")
    }

    /// What is typed in the editor is kept on this device as it is typed, so it is still
    /// there when Sheaf is ended before Save and opened again. Discard changes removes it.
    func testEditorKeepsTypingWhenSheafIsEnded() async throws {
        try await launchSheaf()
        await openGuide()
        await openEditorFromDetails()
        var notes = notesField
        // The fields can be typed in once any kept typing has been read back.
        await waitUntil("the Notes field can be typed in") { notes.exists && notes.isEnabled }
        if (notes.value as? String) != Self.guideNotes {
            // A check that failed after typing left its text here as kept typing. Discard it,
            // so that one failed run does not fail the runs after it.
            await cancelAndDiscard()
            await openEditorFromDetails()
        }
        await waitUntil("the editor shows the fixture notes") {
            notes.exists && notes.isEnabled && (notes.value as? String) == Self.guideNotes
        }

        await tap(notes, "the Notes field")
        let marker = " kept-marker"
        notes.typeText(marker)
        await waitUntil("the Notes field holds the typed text") {
            (notes.value as? String)?.contains(marker) == true
        }
        // Typing is written to the device a moment after the last key. Then Sheaf is ended
        // with no Save, no Cancel, and no warning.
        try await Task.sleep(for: .seconds(1))
        app.terminate()

        // The fixture keeps its storage between launches.
        try await launchSheaf()
        await openGuide()
        await openEditorFromDetails()
        notes = notesField
        await waitUntil("the editor opened after Sheaf was ended still holds the typed text") {
            notes.exists && (notes.value as? String)?.contains(marker) == true
        }
        let recovered = app.staticTexts["Recovered your unsaved draft."].firstMatch
        await waitUntil("the editor says \"Recovered your unsaved draft.\"") { recovered.exists }

        // Discard changes removes the kept typing: the editor then opens on the fixture's
        // notes exactly, and the fixture is left as it was.
        await cancelAndDiscard()
        await openEditorFromDetails()
        await waitUntil("the editor reopened after Discard changes can be typed in") {
            notes.exists && notes.isEnabled
        }
        XCTAssertEqual(notes.value as? String, Self.guideNotes, "Discard changes left the typed text behind")
        XCTAssertFalse(recovered.exists, "The editor says typing was recovered after Discard changes removed it")
    }

    /// VoiceOver reads a text field's label as its name. Each field is named for what it
    /// holds, and its hint or example is only the placeholder, so the Tags field is not
    /// read out as if "Taxes, 2025" were this PDF's tags.
    func testEditorFieldsHaveTheirNames() async throws {
        try await launchSheaf()
        await openGuide()
        await openEditorFromDetails()
        let notes = notesField
        await waitUntil("the editor shows the fixture notes") {
            notes.exists && (notes.value as? String) == Self.guideNotes
        }

        // Both names are checked in one run, so a failure says everything that is wrong.
        continueAfterFailure = true
        XCTAssertEqual(notes.label, "Notes", "The Notes field is not named Notes")
        let tags = app.textFields.matching(NSPredicate(format: "label == %@", "Tags")).firstMatch
        if tags.exists {
            XCTAssertEqual(tags.placeholderValue, "Taxes, 2025", "The Tags field's example is not its placeholder")
        } else {
            let found = app.textFields.allElementsBoundByIndex.map {
                "label “\($0.label)”, placeholder “\($0.placeholderValue ?? "")”"
            }
            XCTFail("No text field in the editor is named Tags. Its text fields: \(found)")
        }
    }

    /// A field that was changed elsewhere after the typing began is neither saved over nor
    /// lost. Save lists it with its current value and the typed one, and "Keep my edit" and
    /// then Save saves what was typed. Closing and reopening the editor cannot do that:
    /// the typing is kept together with the values it started from, so Save finds the same
    /// change again. Here the typing is kept when Sheaf is ended, and the change elsewhere
    /// is the suggested keyword Photography, added as a tag on Details.
    func testEditorLetsMeKeepMyEditWhenAFieldChangedElsewhere() async throws {
        let typedTags = Self.guideTags + ", mine"
        let currentTags = Self.guideTags + ", Photography"
        try await launchSheaf()
        await openGuide()
        await openEditorFromDetails()
        var tags = tagsField
        // The fields can be typed in once any kept typing has been read back.
        await waitUntil("the Tags field can be typed in") { tags.exists && tags.isEnabled }
        if recoveredNotice.exists {
            // A check that failed after typing left its text here as kept typing. Discard it,
            // so that one failed run does not fail the runs after it.
            await cancelAndDiscard()
            await openEditorFromDetails()
            await waitUntil("the Tags field can be typed in after Discard changes") { tags.exists && tags.isEnabled }
        }
        if (tags.value as? String) != Self.guideTags {
            // A run of this check that failed after Add as tag, or after its first Save, left
            // other tags saved. Save the fixture's tags back.
            await setTags(Self.guideTags)
            await tap(saveButton, "Save in the editor")
            await waitUntil("the editor closes after saving the fixture's tags") { !tags.exists }
            await openEditorFromDetails()
        }
        await waitUntil("the editor shows the fixture's tags") {
            tags.exists && tags.isEnabled && (tags.value as? String) == Self.guideTags
        }
        XCTAssertFalse(recoveredNotice.exists, "The editor still shows typing kept from an earlier run")

        // Type at the end of Tags. Typing is written to the device a moment after the last
        // key. Then Sheaf is ended with no Save and no Cancel, which keeps the typing
        // together with the tags it started from.
        await setTags(typedTags)
        try await Task.sleep(for: .seconds(1))
        app.terminate()

        // The fixture keeps its storage between launches. Before the editor is opened again,
        // the tags change elsewhere: Add as tag beside the suggested keyword Photography.
        try await launchSheaf()
        await openGuide()
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        await tap(app.buttons["Details"].firstMatch, "the Details choice")
        // Suggested keywords appear only after the PDF's text has been read.
        let anyAddAsTag = app.buttons["Add as tag"].firstMatch
        await waitUntil("Details lists a suggested keyword") { anyAddAsTag.exists }
        var swipes = 0
        while addAsTagButton(for: "Photography")?.isHittable != true, swipes < 5 {
            window.swipeUp(velocity: .slow)
            swipes += 1
        }
        guard let addPhotography = addAsTagButton(for: "Photography") else {
            attachEvidence(named: "no-photography-keyword")
            return XCTFail("Details does not list the suggested keyword Photography with an Add as tag button")
        }
        XCTAssertTrue(addPhotography.isEnabled, "Photography is already one of the guide's tags")
        await tap(addPhotography, "Add as tag beside Photography")
        await waitUntil("Photography is one of the guide's tags") {
            self.addAsTagButton(for: "Photography")?.isEnabled == false
        }

        // The editor opens with the typing that was kept. Save finds that Tags changed
        // elsewhere, saves nothing, and offers both values.
        let edit = app.buttons["Edit title, notes, tags, and collections"].firstMatch
        swipes = 0
        while !(edit.exists && edit.isHittable), swipes < 5 {
            window.swipeDown(velocity: .slow)
            swipes += 1
        }
        await openEditorFromDetails()
        tags = tagsField
        await waitUntil("the editor opened after Sheaf was ended still holds the typed tags") {
            tags.exists && tags.isEnabled && (tags.value as? String) == typedTags
        }
        let save = saveButton
        await tap(save, "Save in the editor")
        let keepMyEdit = app.buttons["Keep my edit"].firstMatch
        await waitUntil("Save offers \"Keep my edit\" for the tags that changed elsewhere") { keepMyEdit.exists }
        // Everything below is checked in one run, so a failure says everything that is wrong.
        continueAfterFailure = true
        XCTAssertTrue(app.buttons["Use current"].firstMatch.exists, "Save did not offer \"Use current\"")
        XCTAssertTrue(text("Current: " + currentTags).exists, "The editor does not show the current tags, \(currentTags)")
        XCTAssertTrue(text("Your edit: " + typedTags).exists, "The editor does not show the typed tags, \(typedTags)")
        XCTAssertTrue(tags.exists, "The editor closed although its tags were not saved")
        XCTAssertEqual(tags.value as? String, typedTags, "Save changed the typed tags before a choice was made")
        XCTAssertFalse(save.isEnabled, "Save can be pressed before a choice is made")
        continueAfterFailure = false

        // Keep my edit, then Save, saves the typed tags and closes the editor.
        await tap(keepMyEdit, "Keep my edit")
        await waitUntil("the choice goes away once it is made") { !keepMyEdit.exists }
        XCTAssertEqual(tags.value as? String, typedTags, "Keep my edit changed the typed tags")
        await waitUntil("Save can be pressed after the choice") { save.exists && save.isEnabled }
        await tap(save, "Save after Keep my edit")
        await waitUntil("the editor closes after saving") { !tags.exists }

        // Reopening shows the typed tags as the saved ones, with no typing left to recover.
        await openEditorFromDetails()
        await waitUntil("the reopened editor can be typed in") { tags.exists && tags.isEnabled }
        continueAfterFailure = true
        XCTAssertEqual(tags.value as? String, typedTags, "Keep my edit and Save did not save the typed tags")
        XCTAssertFalse(recoveredNotice.exists, "The editor says typing was recovered after Save saved it")
        continueAfterFailure = false

        // Save the fixture's tags back, so later checks see them.
        await setTags(Self.guideTags)
        await tap(save, "Save in the editor")
        await waitUntil("the editor closes after saving the fixture's tags") { !tags.exists }
        await openEditorFromDetails()
        await waitUntil("the editor shows the fixture's tags again") {
            tags.exists && tags.isEnabled && (tags.value as? String) == Self.guideTags
        }
        XCTAssertFalse(recoveredNotice.exists, "Typing was left behind after the fixture's tags were saved back")
        await tap(cancelButton, "Cancel in the unchanged editor")
        await waitUntil("the unchanged editor closes") { !tags.exists }
    }

    /// The editor makes a collection without being closed first. "New collection…" opens
    /// the sheet that names one, as the sidebar's button does, and the editor, still open,
    /// then lists the collection switched on for this PDF. Only Save puts the PDF in it, so
    /// after Discard changes the collection is in the sidebar with no PDFs in it. The
    /// fixture has "Smoke Reading List" with the guide in it; this check makes "Editor
    /// Check" and deletes it again, so the fixture ends as it began.
    func testEditorMakesANewCollectionForThisPDF() async throws {
        let name = "Editor Check"
        let fixtureCollection = "Smoke Reading List"
        try await launchSheaf()
        let fixtureBranches = collectionBranches(named: fixtureCollection)
        let madeBranches = collectionBranches(named: name)
        await waitUntil("the sidebar lists the collection \(fixtureCollection) once, with 1 PDF in it") {
            fixtureBranches.count == 1 && fixtureBranches.firstMatch.value as? String == "1 PDF, collapsed"
        }
        // A run that stopped half way may have left its collection behind.
        await deleteCollectionIfListed(name)

        await openGuide()
        await openEditorFromDetails()
        let notes = notesField
        // The fields can be used once any kept typing has been read back.
        await waitUntil("the editor's fields can be used") { notes.exists && notes.isEnabled }
        if recoveredNotice.exists {
            // A check that failed before Discard changes left what it typed or switched here
            // as kept typing. Discard it, so that one failed run does not fail the runs after it.
            await cancelAndDiscard()
            await openEditorFromDetails()
            await waitUntil("the editor's fields can be used after Discard changes") { notes.exists && notes.isEnabled }
        }
        XCTAssertFalse(recoveredNotice.exists, "The editor still shows typing kept from an earlier run")

        // Collections is the form's last section, so it may start below the screen's edge.
        let editor = app.navigationBars["Edit"].firstMatch
        let fixtureSwitch = collectionSwitch(fixtureCollection)
        let madeSwitch = collectionSwitch(name)
        let newCollection = app.buttons["editor.newCollection"].firstMatch
        scrollEditor { fixtureSwitch.exists }
        await waitUntil("the editor lists \(fixtureCollection) switched on, as the fixture has it") {
            fixtureSwitch.exists && fixtureSwitch.value as? String == "1"
        }
        XCTAssertFalse(madeSwitch.exists, "The editor lists \(name) before it was made")
        scrollEditor { newCollection.exists && newCollection.isHittable }
        await tap(newCollection, "New collection… in the editor")

        // The sheet is the sidebar's: the name is typed and Create makes the collection.
        let sheet = app.navigationBars["New collection"].firstMatch
        let field = app.textFields["collection.name"].firstMatch
        let create = sheet.buttons["Create"].firstMatch
        await waitUntil("the New collection sheet opens over the editor") { sheet.exists && field.exists }
        await tap(field, "the collection name field")
        field.typeText(name)
        await waitUntil("Create is allowed for the free name \"\(name)\"") {
            field.value as? String == name && create.isEnabled
        }
        await tap(create, "the Create button")
        // The editor under the sheet was not closed by it: it is still there and Save can be pressed.
        let save = saveButton
        await waitUntil("the New collection sheet closes and the editor is still open, with Save allowed") {
            !sheet.exists && !field.exists && editor.exists && save.exists && save.isEnabled
        }
        XCTAssertEqual(app.alerts.count, 0, "Making a collection in the editor should not show an alert")

        // The editor lists the new collection, switched on for this PDF, beside the one it had.
        scrollEditor { madeSwitch.exists }
        await waitUntil("the editor, still open, lists \(name) switched on for this PDF") {
            editor.exists && madeSwitch.exists && madeSwitch.value as? String == "1"
        }
        scrollEditor { fixtureSwitch.exists }
        await waitUntil("the editor still lists \(fixtureCollection)") { fixtureSwitch.exists }
        XCTAssertEqual(fixtureSwitch.value as? String, "1", "Making \(name) changed the switch for \(fixtureCollection)")
        scrollEditor { newCollection.exists }
        XCTAssertTrue(newCollection.exists, "The editor should still offer New collection… after one was made")

        // Only Save puts this PDF in the collection. After Discard changes the collection is
        // still there, with no PDFs in it, and the guide is where the fixture put it.
        await cancelAndDiscard()
        await returnToLibrary()
        // Opening the guide expanded Library. Collapsed, the tree shows its collections as it did at launch.
        let library = libraryBranch
        await waitUntil("the Library branch is back") { library.exists }
        if (library.value as? String)?.hasSuffix(", expanded") == true { await chooseBranch(library, "the Library branch") }
        await waitUntil("the sidebar lists \(name) once with no PDFs in it, and \(fixtureCollection) still with 1 PDF") {
            madeBranches.count == 1 && madeBranches.firstMatch.value as? String == "0 PDFs, collapsed"
                && fixtureBranches.count == 1 && fixtureBranches.firstMatch.value as? String == "1 PDF, collapsed"
        }

        await deleteCollectionIfListed(name)
        XCTAssertEqual(madeBranches.count, 0, "The check's own collection should be deleted again")
        XCTAssertEqual(fixtureBranches.count, 1, "Deleting \(name) must leave \(fixtureCollection) in the sidebar")
        XCTAssertEqual(fixtureBranches.firstMatch.value as? String, "1 PDF, collapsed",
                       "Deleting \(name) must leave the guide in \(fixtureCollection)")
    }

    /// The editor's switch for one collection, named for the collection. Its value is "1" when it is on.
    private func collectionSwitch(_ name: String) -> XCUIElement {
        app.switches.matching(NSPredicate(format: "label == %@", name)).firstMatch
    }

    /// Moves the editor's form up, a few times at most, until `shown` holds. On a screen that
    /// shows the whole form at once nothing moves.
    private func scrollEditor(until shown: () -> Bool) {
        var swipes = 0
        while !shown(), swipes < 4 {
            window.swipeUp(velocity: .slow)
            swipes += 1
        }
    }

    private var tagsField: XCUIElement {
        app.textFields.matching(NSPredicate(format: "label == %@", "Tags")).firstMatch
    }
    private var saveButton: XCUIElement { app.navigationBars["Edit"].buttons["Save"].firstMatch }
    /// The editor's line that says typing kept from an earlier time is shown.
    private var recoveredNotice: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Recovered ")).firstMatch
    }
    /// Any element that reads exactly `label`.
    private func text(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// Makes the editor's Tags field read `wanted`: puts the cursor after the last
    /// character, deletes back to what the two have in common, and types the rest.
    private func setTags(_ wanted: String, file: StaticString = #filePath, line: UInt = #line) async {
        let tags = tagsField
        await waitUntil("the Tags field can be tapped", file: file, line: line) {
            tags.exists && tags.isEnabled && tags.isHittable
        }
        // An empty field gives its placeholder as its value.
        var shown = (tags.value as? String) ?? ""
        if shown == tags.placeholderValue { shown = "" }
        if shown != wanted {
            let kept = shown.commonPrefix(with: wanted)
            // A tap past the end of the text puts the cursor at its end.
            tags.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
            tags.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: shown.count - kept.count)
                          + wanted.dropFirst(kept.count))
        }
        await waitUntil("the Tags field reads \"\(wanted)\"", file: file, line: line) {
            (tags.value as? String) == wanted
        }
    }

    /// The "Add as tag" button of one suggested keyword on Details: the first one below
    /// the keyword's name. Nil while the keyword is not on screen.
    private func addAsTagButton(for keyword: String) -> XCUIElement? {
        let name = app.staticTexts[keyword].firstMatch
        guard name.exists else { return nil }
        let top = name.frame.maxY
        return app.buttons.matching(NSPredicate(format: "label == %@", "Add as tag")).allElementsBoundByIndex
            .filter { $0.frame.minY >= top }
            .min { $0.frame.minY < $1.frame.minY }
    }

    /// Drags the sheet down from its top edge, above its toolbar, so the form does not take the gesture.
    private func swipeSheetDown() {
        let window = app.windows.firstMatch
        let sheetTop = app.navigationBars["Edit"].firstMatch.frame.minY
        let start = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: window.frame.midX, dy: max(sheetTop - 10, 0)))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 500)),
                    withVelocity: .fast, thenHoldForDuration: 0)
    }

    private var notesField: XCUIElement { app.descendants(matching: .any)["editor.notes"].firstMatch }
    private var cancelButton: XCUIElement { app.navigationBars["Edit"].buttons["Cancel"].firstMatch }
    private var discardPrompt: XCUIElement { app.staticTexts["Discard these changes?"].firstMatch }

    /// Chooses Cancel and then Discard changes in an editor that holds unsaved typing, and
    /// waits for the editor to close.
    private func cancelAndDiscard(file: StaticString = #filePath, line: UInt = #line) async {
        await tap(cancelButton, "Cancel in the edited editor", file: file, line: line)
        let prompt = discardPrompt
        await waitUntil("Cancel asks \"Discard these changes?\"", file: file, line: line) { prompt.exists }
        await tap(app.buttons["Discard changes"].firstMatch, "Discard changes", file: file, line: line)
        let notes = notesField
        await waitUntil("the discarded editor closes", file: file, line: line) { !notes.exists }
    }

    /// Chooses the prompt's keep-editing answer. Where the prompt is a popover (iPhone
    /// and iPad on current iOS), its cancel button is not drawn and the answer is a tap
    /// outside it; elsewhere it is the "Keep editing" button.
    private func keepEditing(file: StaticString = #filePath, line: UInt = #line) async {
        let button = app.buttons["Keep editing"].firstMatch
        let outside = app.otherElements["PopoverDismissRegion"].firstMatch
        await waitUntil("the prompt offers a way to keep editing", file: file, line: line) {
            (button.exists && button.isHittable) || outside.exists
        }
        if button.exists && button.isHittable {
            button.tap()
        } else {
            // Above the popover, which sits over the Notes field.
            outside.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
        }
    }

    /// Shows the open PDF's Details, if they are not showing, and opens the editor from there.
    private func openEditorFromDetails(file: StaticString = #filePath, line: UInt = #line) async {
        let edit = app.buttons["Edit title, notes, tags, and collections"].firstMatch
        if !edit.exists {
            await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu", file: file, line: line)
            await tap(app.buttons["Details"].firstMatch, "the Details choice", file: file, line: line)
        }
        await tap(edit, "Edit title, notes, tags, and collections", file: file, line: line)
        let notes = notesField
        await waitUntil("the editor opens", file: file, line: line) { notes.exists }
    }
}
