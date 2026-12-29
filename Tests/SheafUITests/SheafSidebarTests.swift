import XCTest
import UIKit

/// The library sidebar on iPhone and iPad: each branch header is one labelled
/// control that says how many PDFs it holds and whether it is open, and PDF
/// names wrap at accessibility text sizes instead of being cut to a few letters,
/// as does the passage a search result matched.
@MainActor final class SheafSidebarTests: SheafUITestCase {
    func testPageAfterReplacementBehindLibrary() async throws {
        let run = UUID().uuidString
        try await launchSheaf(extraArguments: ["--sheaf-smoke-replacement", run])
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let roots = try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("Library/Application Support/" + run) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Next.pdf").path) }
        let root = try XCTUnwrap(roots.first), files = root.appendingPathComponent("Synthetic PDFs")
        await openGuide()
        await tap(app.segmentedControls["reader.layout"].buttons["Contact sheet"].firstMatch, "Contact sheet")
        await tap(app.buttons["reader.contact.page.2"].firstMatch, "page 2")
        await waitForPage("2 of 2")
        func overview() async {
            await tap(app.buttons["reader.library.toggle"].firstMatch, "return to Library")
            await waitUntil("the Library branch is visible") { self.libraryBranch.isHittable }
            if window.frame.width >= 600 { await chooseBranch(libraryBranch, "the Library overview") }
        }
        await overview()
        await openGuide()
        await waitForPage("2 of 2")
        await overview()
        try Data(contentsOf: root.appendingPathComponent("Next.pdf"))
            .write(to: files.appendingPathComponent(Self.guideFilename), options: .atomic)
        // Wait for a catalog change from the same scan or a later one.
        try FileManager.default.copyItem(at: files.appendingPathComponent("Garden Notes.pdf"),
                                         to: files.appendingPathComponent("Marker.pdf"))
        await waitUntil("the library rescans the changed fixture") {
            (self.libraryBranch.value as? String)?.hasPrefix("4 PDFs,") == true
        }
        await openGuide()
        await waitForPage("1 of 2")
    }

    func testRetryPageSearch() async throws {
        try await launchSheaf(extraArguments: ["--sheaf-smoke-search-failure"])
        let search = app.searchFields.firstMatch
        await tap(search, "the library search field")
        search.typeText("zucchini")
        let retry = app.buttons["library.search.retry"].firstMatch
        await tap(retry, "Retry Search after a page search failure")
        let guide = documentRow(Self.guideFilename)
        await waitUntil("retry restores the page match") {
            !retry.exists && guide.exists && guide.label.contains("page 7")
        }
    }

    /// Choosing a branch shows its PDFs in the whole window: the sidebar closes, stays
    /// closed, and comes back with the button that opens it. An iPhone has no sidebar beside.
    func testChoosingABranchClosesTheSidebarUntilItIsAskedFor() async throws {
        try await launchSheaf()
        guard app.windows.firstMatch.frame.width >= 600 else { return }
        let library = libraryBranch
        await tap(library, "the Library branch")
        await waitUntil("the sidebar closes") { !(library.exists && library.isHittable) }
        try await Task.sleep(for: .seconds(2))
        let kept = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        kept.name = "library chosen"; kept.lifetime = .keepAlways
        add(kept)
        XCTAssertFalse(library.exists && library.isHittable, "The sidebar came back by itself")
        await showSidebar()
        XCTAssertTrue(library.isHittable, "The sidebar did not come back when asked for")
    }

    func testBranchHeadersAreSingleLabelledControls() async throws {
        try await launchSheaf()
        let matches = app.descendants(matching: .any).matching(identifier: "library.branch.library")
        XCTAssertEqual(matches.count, 1, "The Library branch should be exactly one element")
        let headers = app.buttons.matching(identifier: "library.branch.library")
        XCTAssertEqual(headers.count, 1, "The Library branch should be exactly one button")
        let header = headers.firstMatch
        XCTAssertEqual(header.label, "Library")
        XCTAssertEqual(header.value as? String, "\(Self.fixtureDocumentCount) PDFs, collapsed")

        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library.document.'"))
        XCTAssertEqual(rows.count, 0, "A collapsed tree should list no PDFs")

        await chooseBranch(header, "the Library branch")
        await waitUntil("the Library branch says it is expanded") {
            header.value as? String == "\(Self.fixtureDocumentCount) PDFs, expanded"
        }
        XCTAssertEqual(header.label, "Library")
        for filename in ["Garden Notes.pdf", "Machine Learning Notes.pdf", Self.guideFilename] {
            let row = documentRow(filename)
            await waitUntil("the expanded Library shows \(filename)") { row.exists }
        }
        await waitUntil("the expanded Library lists exactly 3 PDFs") { rows.count == 3 }
        XCTAssertEqual(matches.count, 1, "Expanding must not add a second element for the Library branch")

        await chooseBranch(header, "the Library branch")
        await waitUntil("the Library branch says it is collapsed again") {
            header.value as? String == "\(Self.fixtureDocumentCount) PDFs, collapsed"
        }
        await waitUntil("the collapsed Library lists no PDFs") { rows.count == 0 }
    }

    func testTitlesWrapAtAccessibilityTextSizes() async throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Wrapping is checked on iPad, where the sidebar is narrow enough to cut a title; on iPhone it may fit on one line.")
        }
        try await launchSheaf(extraArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        let header = libraryBranch
        await chooseBranch(header, "the Library branch")
        let title = documentRow(Self.guideFilename).staticTexts[Self.guideTitle].firstMatch
        await waitUntil("the expanded Library shows the title \(Self.guideTitle)") { title.exists }
        let headerHeight = header.frame.height
        let titleHeight = title.frame.height
        XCTAssertGreaterThan(headerHeight, 0)
        if titleHeight < headerHeight * 1.8 { attachEvidence(named: "title-did-not-wrap") }
        XCTAssertGreaterThanOrEqual(titleHeight, headerHeight * 1.8,
                                    "\"\(Self.guideTitle)\" is \(titleHeight) pt tall beside the one-line Library label's \(headerHeight) pt; it should wrap instead of being cut")
        await chooseBranch(header, "the Library branch")
    }

    /// At the largest text size a search result still shows what matched: the
    /// passage starts up to 55 characters before the matched word, so it has to
    /// wrap past two lines to reach "zucchini", and the reason line has to wrap to
    /// reach "page 7". The result is one combined element, so the passage has no
    /// frame of its own and the whole row is measured: held to two lines each, the
    /// title, reason and passage make a row of about 370 pt at this size (372 pt
    /// when this check was written), and a row that reaches the matched word is
    /// well over the 440 pt required here (576 pt on the same iPhone).
    func testSearchResultShowsItsMatchAtAccessibilityTextSizes() async throws {
        try await launchSheaf(extraArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let search = app.searchFields.firstMatch
        await tap(search, "the library search field")
        search.typeText("zucchini")
        let guide = documentRow(Self.guideFilename)
        await waitUntil("search shows the guide matched on page 7") {
            guide.exists && guide.label.contains("page 7")
        }
        XCTAssertTrue(guide.label.contains("zucchini"), "The result should carry the passage that matched: \(guide.label)")
        let rowHeight = guide.frame.height
        if rowHeight < 440 { attachEvidence(named: "search-result-cut-off") }
        XCTAssertGreaterThanOrEqual(rowHeight, 440,
                                    "The search result for \"zucchini\" is \(rowHeight) pt tall at the largest text size; its passage and its reason line should wrap until they show the matched word and \"page 7\" instead of being cut after two lines")
    }

    /// A name that cannot be used never closes the "New collection" sheet, so there
    /// is nothing that has to come back: while the field is blank or holds a taken
    /// name, Create is disabled and Return creates nothing, and a taken name shows
    /// the reason as soon as it is typed, with no alert. The fixture already has
    /// "Smoke Reading List".
    func testDuplicateCollectionNameKeepsWhatWasTyped() async throws {
        try await launchSheaf()
        let taken = "Smoke Reading List"
        let free = taken + " 2"
        let branches = collectionBranches(named: taken)
        await waitUntil("the sidebar lists the collection \(taken) once") { branches.count == 1 }

        await tap(app.buttons["New collection"].firstMatch, "the New collection button")
        let sheet = app.navigationBars["New collection"].firstMatch
        await waitUntil("the New collection sheet appears") { sheet.exists }
        let field = nameField
        let create = sheet.buttons["Create"].firstMatch
        let reason = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'already'")).firstMatch
        await waitUntil("the name is empty and Create is disabled") {
            isEmpty(field) && create.exists && !create.isEnabled
        }
        await tap(field, "the collection name field")
        field.typeText(" ")
        await waitUntil("the field holds the space that was typed") { field.value as? String == " " }
        XCTAssertFalse(create.isEnabled, "Create should be disabled while the name is only a space")
        XCTAssertFalse(reason.exists, "A blank name needs no reason")

        field.typeText(XCUIKeyboardKey.delete.rawValue + taken)
        await waitUntil("the sheet keeps \"\(taken)\" in its field and says why it cannot be used, before any button is tapped") {
            sheet.exists && field.value as? String == taken && reason.exists
        }
        XCTAssertFalse(create.isEnabled, "Create should be disabled while the name is taken, so the sheet cannot close on it")
        XCTAssertEqual(app.alerts.count, 0, "A taken name should not show an alert, generic or not")

        // A tap on the disabled Create changes nothing. Give a closing sheet, or an
        // alert, time to show if either is going to.
        create.tap()
        try await Task.sleep(for: .seconds(1))
        await waitUntil("the New collection sheet is still showing \"\(taken)\" and the reason after a tap on Create") {
            sheet.exists && field.value as? String == taken && reason.exists
        }
        XCTAssertTrue(reason.exists, "The sheet should say why the name cannot be used")
        XCTAssertFalse(create.isEnabled, "Create should still be disabled after it was tapped with a taken name")
        XCTAssertEqual(app.alerts.count, 0, "A taken name should not show an alert, generic or not")

        // Return in the field changes nothing either, and the field stays ready for typing.
        field.typeText("\n")
        try await Task.sleep(for: .seconds(1))
        await waitUntil("the New collection sheet is still showing \"\(taken)\" and the reason after Return") {
            sheet.exists && field.value as? String == taken && reason.exists
        }
        XCTAssertEqual(app.alerts.count, 0, "Return with a taken name should not show an alert, generic or not")

        // The sheet follows the name as it is typed: a free name clears the reason
        // and allows Create; the taken name brings both back.
        field.typeText(" 2")
        await waitUntil("\"\(free)\" clears the reason and allows Create") {
            field.value as? String == free && !reason.exists && create.isEnabled
        }
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 2))
        await waitUntil("\"\(taken)\" shows the reason again and disables Create") {
            field.value as? String == taken && reason.exists && !create.isEnabled
        }

        let cancel = sheet.buttons["Cancel"].firstMatch
        await waitForStablePosition(cancel, "the Cancel button")
        cancel.tap()
        await waitUntil("the New collection sheet closes") { !sheet.exists && !field.exists }
        XCTAssertEqual(app.alerts.count, 0, "Cancel should not show an alert")
        await waitUntil("the sidebar lists the collection \(taken) once, as before") { branches.count == 1 }
        XCTAssertEqual(branches.count, 1, "A taken name must not add a second collection")
        XCTAssertEqual(collectionBranches(named: free).count, 0, "Cancel must not add the collection that was being named")
    }

    /// Renaming a collection to a name that another one has keeps the "Rename
    /// collection" sheet open the same way, and a free name still creates and
    /// renames. The fixture has one collection, so this check adds a second one
    /// with Create, renames it with Return, and deletes it again.
    func testRenamingToATakenNameKeepsWhatWasTyped() async throws {
        try await launchSheaf()
        let taken = "Smoke Reading List"
        let added = "Rename Check"
        let typed = taken.uppercased()
        let renamed = typed + " 2"
        // A run that stopped half way may have left its collection behind.
        for leftover in [added, renamed] { await deleteCollectionIfListed(leftover) }
        await waitUntil("the sidebar lists the collection \(taken) once") {
            collectionBranches(named: taken).count == 1
        }

        // A free name is created by Create, and closes the sheet without an alert.
        await tap(app.buttons["New collection"].firstMatch, "the New collection button")
        let newSheet = app.navigationBars["New collection"].firstMatch
        await waitUntil("the New collection sheet appears") { newSheet.exists }
        let field = nameField
        let create = newSheet.buttons["Create"].firstMatch
        await tap(field, "the collection name field")
        field.typeText(added)
        await waitUntil("Create is allowed for the free name \"\(added)\"") {
            field.value as? String == added && create.isEnabled
        }
        await tap(create, "the Create button")
        await waitUntil("the sheet closes and the sidebar lists \(added) once") {
            !newSheet.exists && collectionBranches(named: added).count == 1
        }
        XCTAssertEqual(app.alerts.count, 0, "Creating a collection with a free name should not show an alert")

        await chooseFromMenu(ofCollection: added, "Rename")
        let sheet = app.navigationBars["Rename collection"].firstMatch
        let rename = sheet.buttons["Rename"].firstMatch
        let reason = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'already'")).firstMatch
        await waitUntil("the Rename collection sheet shows \"\(added)\" in its field") {
            sheet.exists && field.value as? String == added
        }
        XCTAssertTrue(rename.isEnabled, "Rename should be allowed for the collection's own name")
        XCTAssertFalse(reason.exists, "A collection's own name is not taken")

        // Past the end of the name, so the insertion point is after its last letter.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: added.count))
        // The field can report its placeholder before the toolbar has updated.
        await waitUntil("the name is empty and Rename is disabled") {
            isEmpty(field) && rename.exists && !rename.isEnabled
        }

        field.typeText(typed)
        await waitUntil("the sheet keeps \"\(typed)\" in its field and says that \"\(taken)\" already exists, before any button is tapped") {
            sheet.exists && field.value as? String == typed && reason.exists && reason.label.contains("\u{201C}\(taken)\u{201D}")
        }
        XCTAssertFalse(rename.isEnabled, "Rename should be disabled while the name is taken, so the sheet cannot close on it")
        XCTAssertEqual(app.alerts.count, 0, "A taken name should not show an alert, generic or not")

        // Neither a tap on the disabled Rename nor Return in the field changes anything.
        rename.tap()
        field.typeText("\n")
        try await Task.sleep(for: .seconds(1))
        await waitUntil("the Rename collection sheet is still showing \"\(typed)\" and the reason") {
            sheet.exists && field.value as? String == typed && reason.exists
        }
        XCTAssertEqual(app.alerts.count, 0, "A taken name should not show an alert, generic or not")

        // A free name clears the reason, and Return renames.
        field.typeText(" 2")
        await waitUntil("\"\(renamed)\" clears the reason and allows Rename") {
            field.value as? String == renamed && !reason.exists && rename.isEnabled
        }
        field.typeText("\n")
        await waitUntil("the sheet closes and the sidebar lists \(renamed) in place of \(added)") {
            !sheet.exists && collectionBranches(named: renamed).count == 1 && collectionBranches(named: added).count == 0
        }
        XCTAssertEqual(app.alerts.count, 0, "Renaming to a free name should not show an alert")
        XCTAssertEqual(collectionBranches(named: taken).count, 1, "The collection whose name was taken must be unchanged")
        XCTAssertEqual(collectionBranches(named: typed).count, 0, "The taken name must not have renamed the collection")

        await deleteCollectionIfListed(renamed)
        XCTAssertEqual(collectionBranches(named: renamed).count, 0, "The check's own collection should be deleted again")
    }

    /// Archive takes a collection out of the sidebar at once, and the only way
    /// back is Restore in Settings. So while a collection is archived, the
    /// Collections section says so in one line that opens Settings, and the line
    /// goes when the collection is restored. The fixture has nothing archived, so
    /// this check adds a collection, archives it, restores it, and deletes it again.
    func testArchivedCollectionSaysWhereItWent() async throws {
        try await launchSheaf()
        let name = "Archive Check"
        let lines = app.descendants(matching: .any).matching(identifier: "library.archivedCollections")
        let line = app.buttons.matching(identifier: "library.archivedCollections").firstMatch
        let settings = app.navigationBars["Settings"].firstMatch
        let done = settings.buttons["Done"].firstMatch

        // A run that stopped half way may have left its collection behind. An
        // archived one is not in the sidebar, where it could be deleted, and its
        // name would keep Create disabled: so everything archived is restored first.
        await tap(app.navigationBars.buttons["Library"].firstMatch, "the Library menu")
        await tap(app.buttons["Settings"].firstMatch, "the Settings item")
        await waitUntil("Settings opens from the Library menu") { settings.exists }
        await restoreEveryArchivedCollection()
        await tap(done, "Done in Settings")
        await waitUntil("Settings closes") { !settings.exists }
        await deleteCollectionIfListed(name)

        await tap(app.buttons["New collection"].firstMatch, "the New collection button")
        let newSheet = app.navigationBars["New collection"].firstMatch
        await waitUntil("the New collection sheet appears") { newSheet.exists }
        let field = nameField
        let create = newSheet.buttons["Create"].firstMatch
        await tap(field, "the collection name field")
        field.typeText(name)
        await waitUntil("Create is allowed for the free name \"\(name)\"") {
            field.value as? String == name && create.isEnabled
        }
        await tap(create, "the Create button")
        await waitUntil("the sheet closes and the sidebar lists \(name) once") {
            !newSheet.exists && collectionBranches(named: name).count == 1
        }
        XCTAssertEqual(lines.count, 0, "With no collection archived, the sidebar should say nothing about archived collections")

        await chooseFromMenu(ofCollection: name, "Archive")
        await waitUntil("\(name) leaves the sidebar, which then says that 1 archived collection is in Settings") {
            collectionBranches(named: name).count == 0 && line.exists && line.label.contains("1 archived collection")
        }
        XCTAssertEqual(line.label, "1 archived collection is in Settings")
        XCTAssertEqual(lines.count, 1, "The line about archived collections should be exactly one element")

        // The line opens Settings, which lists the collection with its Restore button.
        await tap(line, "the line that says 1 archived collection is in Settings")
        await waitUntil("Settings opens from the line about archived collections") { settings.exists }
        // The row that holds both the name and a Restore button. The sidebar behind
        // Settings has the name too once the collection is restored, but no Restore.
        let archived = app.cells.containing(NSPredicate(format: "label == %@", name))
            .containing(NSPredicate(format: "label == 'Restore'")).firstMatch
        let restore = archived.buttons["Restore"].firstMatch
        for _ in 0..<12 where !(restore.exists && restore.isHittable) { scrollSettingsUp() }
        await waitUntil("Settings lists \(name) under Collections with a Restore button") {
            archived.exists && restore.exists && restore.isHittable
        }
        XCTAssertEqual(restoreButtons.count, 1, "Only \(name) is archived, so Settings should offer exactly one Restore")
        await tap(restore, "Restore for \(name)")
        await waitUntil("Settings no longer lists \(name) as archived") { !archived.exists && restoreButtons.count == 0 }
        await tap(done, "Done in Settings")
        await waitUntil("Settings closes, \(name) is back in the sidebar, and the line about archived collections is gone") {
            !settings.exists && collectionBranches(named: name).count == 1 && lines.count == 0
        }

        await deleteCollectionIfListed(name)
        XCTAssertEqual(collectionBranches(named: name).count, 0, "The check's own collection should be deleted again")
    }

    /// Inside a collection, a PDF's row offers to take it out of that collection,
    /// beside Hide, so tidying a collection does not have to hide the PDF from the
    /// whole library. Under Library the row is in no one collection, so it offers
    /// Hide and nothing that removes. The fixture has the guide in "Smoke Reading
    /// List" and the tree starts collapsed, so with only that collection open the
    /// one row for the guide is the collection's. Nothing that removes or hides is
    /// tapped, so the fixture is left as it was.
    func testCollectionRowOffersRemoveFromCollection() async throws {
        try await launchSheaf()
        let name = "Smoke Reading List"
        let branches = collectionBranches(named: name)
        let collection = branches.firstMatch
        let library = libraryBranch
        let guideRows = app.buttons.matching(identifier: "library.document." + Self.guideFilename)
        let guide = documentRow(Self.guideFilename)
        let remove = app.buttons["Remove from \u{201C}\(name)\u{201D}"].firstMatch
        let removals = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove from'"))
        let hide = app.buttons["Hide in Sheaf (file stays in your folder)"].firstMatch

        await waitUntil("the sidebar lists the collection \(name) once, collapsed, with 1 PDF in it") {
            branches.count == 1 && collection.value as? String == "1 PDF, collapsed"
        }
        XCTAssertEqual(library.value as? String, "\(Self.fixtureDocumentCount) PDFs, collapsed", "The tree should start collapsed")
        XCTAssertEqual(guideRows.count, 0, "A collapsed tree should list no PDFs")

        // Inside the collection: Remove from this collection, and Hide beside it.
        await chooseBranch(collection, "the \(name) branch")
        await waitUntil("\(name) is expanded and its one row is the guide's") {
            collection.exists && collection.value as? String == "1 PDF, expanded" && guideRows.count == 1 && guide.isHittable
        }
        XCTAssertFalse(hide.exists, "Hide is offered in a row's menu, which is not open yet")
        XCTAssertEqual(removals.count, 0, "Remove from a collection is offered in a row's menu, which is not open yet")
        guide.press(forDuration: 1.2)
        await waitUntil("the menu of the guide's row inside \(name) offers Remove from \u{201C}\(name)\u{201D}") { remove.exists }
        XCTAssertTrue(hide.exists, "Hide should still be offered beside Remove from \u{201C}\(name)\u{201D}")
        XCTAssertEqual(removals.count, 1, "A row inside a collection should offer to take the PDF out of that collection only")
        await closeRowMenu(showing: hide)
        XCTAssertFalse(remove.exists, "The menu should be closed")
        await waitUntil("\(name) still holds the guide after its row's menu was opened and closed") {
            collection.exists && guideRows.count == 1
        }
        XCTAssertEqual(collection.value as? String, "1 PDF, expanded", "Opening and closing the menu must not take the guide out of \(name)")

        // Under Library: Hide, and nothing that removes from a collection.
        await chooseBranch(collection, "the \(name) branch")
        await waitUntil("\(name) is collapsed again and lists no PDFs") {
            collection.exists && collection.value as? String == "1 PDF, collapsed" && guideRows.count == 0
        }
        await chooseBranch(library, "the Library branch")
        await waitUntil("Library is expanded and its one row for the guide can be pressed") {
            library.value as? String == "\(Self.fixtureDocumentCount) PDFs, expanded" && guideRows.count == 1 && guide.isHittable
        }
        guide.press(forDuration: 1.2)
        await waitUntil("the menu of the guide's row under Library offers Hide") { hide.exists }
        // Give a Remove button time to show if one is going to.
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(hide.exists, "The menu of the guide's row under Library should still be open")
        XCTAssertEqual(removals.count, 0, "A row under Library is in no one collection, so its menu should not offer Remove from a collection")
        await closeRowMenu(showing: hide)

        // Nothing was removed or hidden: the library and the collection hold what they held.
        await waitUntil("Library still lists the guide after its row's menu was opened and closed") {
            library.exists && guideRows.count == 1
        }
        XCTAssertEqual(library.value as? String, "\(Self.fixtureDocumentCount) PDFs, expanded", "The guide should still be in the library, not hidden")
        await chooseBranch(library, "the Library branch")
        await waitUntil("Library is collapsed again and \(name) still holds 1 PDF") {
            library.value as? String == "\(Self.fixtureDocumentCount) PDFs, collapsed"
                && branches.count == 1 && collection.value as? String == "1 PDF, collapsed"
        }
    }

    /// Closes a PDF row's open menu without choosing from it: a tap near the
    /// bottom edge of the screen, away from the menu, then a wait until `item`,
    /// one of the menu's buttons, is gone.
    private func closeRowMenu(showing item: XCUIElement, file: StaticString = #filePath, line: UInt = #line) async {
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        await waitUntil("the row's menu closes", file: file, line: line) { !item.exists }
    }

    /// The Restore buttons of the archived collections that Settings lists.
    private var restoreButtons: XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "label == 'Restore'"))
    }

    /// Moves Settings up a quarter of the screen, held at the end so it does not
    /// coast: no row is carried past without having been on screen.
    private func scrollSettingsUp() {
        let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// With Settings open at its top, restores every archived collection: taps
    /// Restore for as long as one is listed, moving Settings up until the row
    /// that follows Collections is on screen and no Restore button is left.
    private func restoreEveryArchivedCollection(file: StaticString = #filePath, line: UInt = #line) async {
        let restore = restoreButtons.firstMatch
        let afterCollections = app.buttons["Export titles, notes, tags, and collections…"].firstMatch
        for _ in 0..<12 {
            while restore.exists && restore.isHittable {
                let listed = restoreButtons.count
                restore.tap()
                await waitUntil("Settings lists one archived collection fewer after Restore", file: file, line: line) {
                    restoreButtons.count < listed
                }
            }
            if !restore.exists && afterCollections.exists && afterCollections.isHittable { return }
            scrollSettingsUp()
        }
        attachEvidence(named: "settings-collections-not-reached")
        XCTFail("Settings did not show the end of its Collections section with nothing left to restore", file: file, line: line)
    }

    /// The name field of the New collection and Rename collection sheets.
    private var nameField: XCUIElement { app.textFields["collection.name"].firstMatch }

    /// An empty text field reports an empty value or its placeholder.
    private func isEmpty(_ field: XCUIElement) -> Bool {
        guard let text = field.value as? String else { return false }
        return text.isEmpty || text == field.placeholderValue
    }

    /// Add PDFs in the Library menu opens the system's file picker. Nothing is added: it is cancelled.
    func testAddPDFsOpensTheSystemFilePicker() async throws {
        try await launchSheaf()
        await tap(app.navigationBars.buttons["Library"].firstMatch, "the Library menu")
        await tap(app.buttons["library.addPDFs"].firstMatch, "Add PDFs")
        let cancel = app.buttons["Cancel"].firstMatch
        await waitUntil("the system's file picker opens") { cancel.exists }
        await tap(cancel, "Cancel in the file picker")
        await waitUntil("the file picker closes and the library is still there") { !cancel.exists && self.libraryBranch.exists }
    }

    /// The iPad sheet moves when the keyboard appears, and the toolbar moves as
    /// the sidebar closes. A control can already be hittable during either move.
    private func waitForStablePosition(_ control: XCUIElement, _ name: String,
                                       file: StaticString = #filePath, line: UInt = #line) async {
        var previous = CGRect.null
        var since = ContinuousClock.now
        await waitUntil("\(name) is ready", file: file, line: line) {
            guard control.exists, control.isHittable else { previous = .null; return false }
            let frame = control.frame
            if frame != previous {
                previous = frame
                since = .now
            }
            return !frame.isEmpty && since.duration(to: .now) >= .milliseconds(600)
        }
    }

    private func selectLayout(_ index: Int, showing target: XCUIElement,
                              file: StaticString = #filePath, line: UInt = #line) async {
        let layout = app.segmentedControls["overview.layout"].firstMatch
        let segment = layout.buttons.element(boundBy: index)
        await waitForStablePosition(segment, "the layout control", file: file, line: line)
        if !segment.isSelected {
            segment.tap()
            if !target.waitForExistence(timeout: 3), !segment.isSelected {
                // Hold inside the desired segment if the first tap missed during layout.
                await waitForStablePosition(segment, "the layout control", file: file, line: line)
                if !segment.isSelected { segment.press(forDuration: 0.2) }
            }
        }
        await waitUntil("the selected layout appears", file: file, line: line) {
            segment.isSelected && target.exists
        }
    }

    func testMissingCoversKeepTheirStatusAndRecoverOnIPad() async throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("The overview grid needs an iPad.") }
        let run = UUID().uuidString
        try await launchSheaf(extraArguments: ["-SheafMissingCovers", run, "-sheafSort", "title"])
        let grid = app.descendants(matching: .any)["covers.grid"].firstMatch
        await tap(libraryBranch, "Library")
        await selectLayout(0, showing: grid)
        await waitUntil("the library grid") { grid.exists && grid.isHittable }
        let remembered = app.buttons["covers.document.Garden Notes.pdf"].firstMatch
        let blank = app.buttons["covers.document.Machine Learning Notes.pdf"].firstMatch
        let present = app.buttons["covers.document.Reader Smoke Guide.pdf"].firstMatch
        let missing = "No longer in the folder"
        func checkStatus() async {
            await waitUntil("both missing covers have a status") {
                remembered.exists && blank.exists && remembered.value as? String == missing && blank.value as? String == missing
            }
        }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: window.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        await checkStatus()
        await waitUntil("the guide is present") { present.exists && present.value as? String != missing }
        let title = remembered.label
        let row = app.descendants(matching: .any)["overview.document.Garden Notes.pdf"].firstMatch
        await selectLayout(1, showing: row)
        XCTAssertFalse(grid.exists)
        keep("List missing covers")
        await selectLayout(0, showing: grid)
        await checkStatus()
        grid.pinch(withScale: 0.3, velocity: -2)
        await checkStatus()
        try await Task.sleep(for: .milliseconds(500))
        let small = remembered.frame.width
        keep("Small missing covers")
        grid.pinch(withScale: 3.5, velocity: 2)
        grid.pinch(withScale: 3.5, velocity: 2)
        await checkStatus()
        try await Task.sleep(for: .milliseconds(500))
        let large = remembered.frame.width
        XCTAssertGreaterThan(large, small)
        keep("Large missing covers")
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let roots = try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("Library/Application Support/" + run) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Earlier/Garden Notes.pdf").path) }
        XCTAssertEqual(roots.count, 1)
        let root = try XCTUnwrap(roots.first)
        try FileManager.default.copyItem(at: root.appendingPathComponent("Earlier/Garden Notes.pdf"),
                                         to: root.appendingPathComponent("Synthetic PDFs/Garden Notes.pdf"))
        await waitUntil("the returned PDF has no missing status") {
            remembered.exists && remembered.value as? String != missing && blank.value as? String == missing
        }
        XCTAssertEqual(remembered.label, title)
        XCTAssertEqual(remembered.frame.width, large, accuracy: 1)
        keep("Returned cover")
    }

    /// A PDF that could not be read says so wherever the library shows it. A file that is not a
    /// PDF is put in the folder, as another app could put it there, and Sheaf cannot read it. Its
    /// row in the sidebar says it could not be read. On iPad, where Library's PDFs take the
    /// reader's place, so do its cover's spoken value and the line under its title in the list,
    /// while a missing PDF still says it is no longer in the folder and a PDF in the folder keeps
    /// its path. The layout is kept between launches, so the overview is left showing covers.
    func testUnreadablePDFSaysSoInTheSidebarAndTheOverview() async throws {
        let run = UUID().uuidString
        try await launchSheaf(extraArguments: ["-SheafMissingCovers", run, "-sheafSort", "title"])
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let folders = try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("Library/Application Support/\(run)/Synthetic PDFs") }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(Self.guideFilename).path) }
        XCTAssertEqual(folders.count, 1)
        let folder = try XCTUnwrap(folders.first)
        try Data("This file is not a PDF.".utf8).write(to: folder.appendingPathComponent("Unreadable.pdf"), options: .withoutOverwriting)
        let library = libraryBranch
        await waitUntil("the library counts the new file") { (library.value as? String)?.hasPrefix("4 PDFs, ") == true }
        let unreadable = "Could not be read", missing = "No longer in the folder"
        let row = documentRow("Unreadable.pdf"), missingRow = documentRow("Garden Notes.pdf")
        await chooseBranch(library, "the Library branch")
        await waitUntil("the sidebar row says the file could not be read") { row.exists && row.label.contains(unreadable) }
        XCTAssertTrue(missingRow.label.contains(missing), "The missing PDF's row reads \"\(missingRow.label)\"")
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }

        // Choosing Library again closes the sidebar, and Library's PDFs fill the window.
        await tap(library, "Library")
        let grid = app.descendants(matching: .any)["covers.grid"].firstMatch
        await selectLayout(0, showing: grid)
        let cover = app.buttons["covers.document.Unreadable.pdf"].firstMatch
        let missingCover = app.buttons["covers.document.Garden Notes.pdf"].firstMatch
        await waitUntil("the cover says the file could not be read") { cover.exists && cover.value as? String == unreadable }
        XCTAssertEqual(missingCover.value as? String, missing)
        // The badge on the cover is drawn, not spoken: the picture shows it.
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Unreadable cover"
        shot.lifetime = .keepAlways
        add(shot)

        let line = app.descendants(matching: .any)["overview.document.Unreadable.pdf"].firstMatch
        let missingLine = app.descendants(matching: .any)["overview.document.Garden Notes.pdf"].firstMatch
        let presentLine = app.descendants(matching: .any)["overview.document." + Self.guideFilename].firstMatch
        await selectLayout(1, showing: line)
        await waitUntil("the list says why in place of the path") {
            line.exists && line.label.contains(unreadable) && !line.label.contains("Unreadable.pdf")
        }
        XCTAssertTrue(missingLine.label.contains(missing), "The missing PDF's line reads \"\(missingLine.label)\"")
        XCTAssertTrue(presentLine.label.contains(Self.guideFilename), "A PDF in the folder must keep its path: \"\(presentLine.label)\"")
        await selectLayout(0, showing: grid)
    }

    func testShowAgainExplainsThatItCannotRestoreMissingFiles() async throws {
        // Use a fresh, uniquely named fixture. Only this test moves a synthetic PDF
        // out of the watched directory, as an external file manager would.
        let run = UUID().uuidString
        try await launchSheaf(extraArguments: ["--sheaf-smoke-replacement", run])
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let urls = try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("Library/Application Support/\(run)/Synthetic PDFs/Garden Notes.pdf") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(urls.count, 1)
        let url = try XCTUnwrap(urls.first)
        let original = try Data(contentsOf: url)
        let away = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Away.pdf")
        defer { if !FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.moveItem(at: away, to: url) } }
        let garden = documentRow("Garden Notes.pdf")
        await chooseBranch(libraryBranch, "the Library branch")
        await waitUntil("the Garden row") { garden.exists && garden.isHittable }
        garden.press(forDuration: 1.2)
        await tap(app.buttons["Hide in Sheaf (file stays in your folder)"].firstMatch, "Hide")
        let hidden = app.descendants(matching: .any)["library.branch.hidden"].firstMatch
        await waitUntil("the hidden PDF") { hidden.exists && (hidden.value as? String)?.hasPrefix("1 PDF") == true }
        XCTAssertEqual(try Data(contentsOf: url), original)
        for _ in 0..<4 where !hidden.isHittable || hidden.frame.midY > window.frame.height * 0.6 { window.swipeUp() }
        await chooseBranch(hidden, "Hidden")
        for _ in 0..<4 where !garden.exists || !garden.isHittable { window.swipeUp() }
        await tap(garden, "the deliberately opened hidden PDF")
        let present = app.staticTexts["Hidden in Sheaf. The file is still in your folder."].firstMatch
        await waitUntil("the present file banner") { present.exists }
        try FileManager.default.moveItem(at: url, to: away)
        let missing = app.staticTexts["Hidden in Sheaf. The file is no longer in your folder."].firstMatch
        await waitUntil("the banner reflects the missing file") { missing.exists && !present.exists }
        await returnToLibrary()
        for _ in 0..<4 where !hidden.isHittable || hidden.frame.midY > window.frame.height * 0.6 { window.swipeUp() }
        hidden.press(forDuration: 1.2)
        await tap(app.buttons["Show 1 PDF in Sheaf Again…"].firstMatch, "Show Again")
        let warning = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'restore missing files'")).firstMatch
        await waitUntil("Show Again explains what it can restore") { warning.exists }
        await tap(app.buttons["Show Again"].firstMatch, "confirm Show Again")
        await waitUntil("Hidden holds none") { (hidden.value as? String)?.hasPrefix("0 PDFs") == true }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: away), original)
    }

    /// The Hidden branch's menu shows every hidden PDF again at once. One PDF is hidden
    /// first, so the fixture ends as it began.
    func testHiddenBranchShowsEveryHiddenPDFAgain() async throws {
        try await launchSheaf()
        let garden = documentRow("Garden Notes.pdf")
        await chooseBranch(libraryBranch, "the Library branch")
        let hidden = app.descendants(matching: .any).matching(identifier: "library.branch.hidden").firstMatch
        func hiddenCount() -> String { (hidden.value as? String) ?? "" }
        // A run that stopped halfway leaves the PDF hidden; then it is not hidden again.
        if !hiddenCount().hasPrefix("1 PDF") {
            await waitUntil("the Library lists Garden Notes") { garden.exists && garden.isHittable }
            garden.press(forDuration: 1.2)
            await tap(app.buttons["Hide in Sheaf (file stays in your folder)"].firstMatch, "Hide in the PDF's menu")
        }
        await waitUntil("Hidden counts the PDF") { hidden.exists && hiddenCount().hasPrefix("1 PDF") }
        // On a small iPhone the search field floats over the low rows: bring the branch clear of it.
        for _ in 0..<4 where !hidden.isHittable || hidden.frame.midY > window.frame.height * 0.6 { window.swipeUp() }
        hidden.press(forDuration: 1.2)
        await tap(app.buttons["Show 1 PDF in Sheaf Again…"].firstMatch, "Show again in the Hidden branch's menu")
        await tap(app.buttons["Show Again"].firstMatch, "Show Again in the confirmation")
        await waitUntil("Hidden holds none") { ((hidden.value as? String) ?? "").hasPrefix("0 PDFs") }
        for _ in 0..<4 where !(garden.exists && garden.isHittable) { window.swipeDown() }
        await waitUntil("the Library lists Garden Notes again") { garden.exists }
    }
}
