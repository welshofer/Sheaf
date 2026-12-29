import XCTest

/// The reader's menus use Sheaf's words: a PDF with a title, notes, tags, and
/// collections, not the old app's "original" and "context and organization".
/// These checks only open menus and Details, so the fixture is unchanged when they finish.
@MainActor final class SheafReaderMenuTests: SheafUITestCase {
    func testReaderMenusUseSheafWording() async throws {
        try await launchSheaf()
        await openGuide()

        // The document menu offers the PDF and its Details.
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        let pdf = app.buttons["PDF"].firstMatch
        await waitUntil("the Document view menu offers \"PDF\"") { pdf.exists }
        XCTAssertTrue(app.buttons["Details"].firstMatch.exists, "The Document view menu lost \"Details\"")
        XCTAssertFalse(app.buttons["Original"].firstMatch.exists,
                       "The Document view menu still says \"Original\"")
        // Choosing the view already showing closes the menu and changes nothing.
        await tap(pdf, "the PDF choice")
        await waitUntil("the Document view menu closes") { !pdf.exists }

        // The reader's options name the PDF and what the editor changes.
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        let share = app.buttons["Share PDF"].firstMatch
        await waitUntil("Reader options offer \"Share PDF\"") { share.exists }
        XCTAssertTrue(app.buttons["Edit title, notes, tags, and collections"].firstMatch.exists,
                      "Reader options do not offer \"Edit title, notes, tags, and collections\"")
        XCTAssertFalse(app.buttons["Share original"].firstMatch.exists, "Reader options still say \"Share original\"")
        XCTAssertFalse(app.buttons["Edit context and organization"].firstMatch.exists,
                       "Reader options still say \"Edit context and organization\"")
    }

    /// Hide must always say the file stays in the folder. Details has its own button and
    /// sentence; the reader's options take their wording from one argument, and without it
    /// they would say "Move to Trash". Both are read here, and nothing that hides is tapped.
    func testHideSaysTheFileStaysInYourFolder() async throws {
        try await launchSheaf()
        await openGuide()
        let hide = app.buttons["Hide in Sheaf (file stays in your folder)"].firstMatch

        // Details ends with Hide and, under it, what hiding does and does not do.
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        await tap(app.buttons["Details"].firstMatch, "the Details choice")
        let title = app.staticTexts["Title, " + Self.guideTitle].firstMatch
        await waitUntil("Details shows the title \(Self.guideTitle)") { title.exists }
        let sentence = app.staticTexts
            .matching(NSPredicate(format: "label CONTAINS %@", "The file stays in your folder")).firstMatch
        for _ in 0..<4 where !(hide.exists && sentence.exists) { window.swipeUp() }
        XCTAssertTrue(hide.exists, "Details does not offer \"Hide in Sheaf (file stays in your folder)\"")
        XCTAssertTrue(sentence.exists, "Details does not say \"The file stays in your folder\" under Hide")

        // Back in the PDF, Details and its button are gone, so the button found next is the menu's.
        // Tapped where it is: on iPad, once Details has been scrolled, the switch is on
        // screen but is not reported as something that can be tapped.
        let pdf = app.buttons["PDF"].firstMatch
        await waitUntil("the PDF choice is shown") { pdf.exists }
        pdf.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        await waitUntil("Details closes") { !hide.exists }
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        let share = app.buttons["Share PDF"].firstMatch
        await waitUntil("Reader options offer \"Share PDF\"") { share.exists }
        // Both are checked in one run, so a failure says what the menu offers instead.
        continueAfterFailure = true
        XCTAssertTrue(hide.exists, "Reader options do not offer \"Hide in Sheaf (file stays in your folder)\"")
        XCTAssertFalse(app.buttons["Move to Trash"].firstMatch.exists, "Reader options say \"Move to Trash\"")
    }

    /// Go to Page asks for a number and goes there. A number past the end goes to the last page.
    func testGoToPageGoesToTheTypedPage() async throws {
        try await launchSheaf()
        await openGuide()
        for (typed, shown, before) in [("7", "7 of 12", "1 of 12"), ("40", "12 of 12", "7 of 12")] {
            await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
            let item = app.buttons["reader.goToPage"].firstMatch
            // The menu item says the page being read.
            await waitUntil("the menu says the page is \(before)") { item.exists && item.label == "Go to page… (\(before))" }
            await tap(item, "Go to page")
            // An alert's field carries no identifier of its own.
            let field = app.alerts["Go to Page"].textFields.firstMatch
            await waitUntil("Go to Page asks for a number") { field.exists }
            XCTAssertFalse(app.buttons["Go"].firstMatch.isEnabled, "Go is offered before a page is typed")
            field.typeText(typed)
            await tap(app.buttons["Go"].firstMatch, "Go")
            await waitForPage(shown)
        }
    }

    /// Print in the reader's menu opens the system's print sheet. Nothing is printed: the sheet is cancelled.
    func testPrintOpensTheSystemPrintSheet() async throws {
        try await launchSheaf()
        await openGuide()
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await tap(app.buttons["reader.print"].firstMatch, "Print")
        // The sheet's own title and button, whichever this system shows.
        let sheet = app.descendants(matching: .any).matching(NSPredicate(
            format: "label IN %@", ["Print Options", "Options", "Printer", "Print"])).firstMatch
        await waitUntil("the print sheet appears") { sheet.exists }
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists { cancel.tap() }
    }
}
