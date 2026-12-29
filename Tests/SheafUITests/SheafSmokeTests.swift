import XCTest

/// The shipping Sheaf path on its synthetic fixture: tree, reader, Find, Details, search.
@MainActor final class SheafSmokeTests: SheafUITestCase {
    func testRetryUnsavedScan() async throws {
        try await launchSheaf(extraArguments: ["-SheafPassageFixture", UUID().uuidString, "--sheaf-smoke-scan-recovery"])
        await tap(app.buttons["Scan"].firstMatch, "scan two synthetic pages")
        await tap(app.buttons["Discard Scan…"].firstMatch, "ask about discarding")
        await tap(app.alerts.buttons["Cancel"].firstMatch, "keep both pages")
        await tap(app.buttons["Retry Save"].firstMatch, "retry the same scan")
        await waitForPage("1 of 2")
    }

    func testDiscardUnsavedScan() async throws {
        try await launchSheaf(extraArguments: ["-SheafPassageFixture", UUID().uuidString, "--sheaf-smoke-scan-recovery"])
        await tap(app.buttons["Scan"].firstMatch, "scan two synthetic pages")
        await tap(app.buttons["Discard Scan…"].firstMatch, "ask about discarding")
        await tap(app.alerts.buttons["Discard Scan"].firstMatch, "confirm discard")
        await waitUntil("the scan closed without a new PDF") {
            self.libraryBranch.isHittable && (self.libraryBranch.value as? String)?.hasPrefix("3 PDFs,") == true
        }
    }

    func testLibraryTreeListsTheThreeFixturePDFs() async throws {
        try await launchSheaf()
        XCTAssertEqual(libraryBranch.label, "Library")
        XCTAssertEqual(libraryBranch.value as? String, "3 PDFs, collapsed")
        await chooseBranch(libraryBranch, "the Library branch")
        for filename in ["Garden Notes.pdf", "Machine Learning Notes.pdf", Self.guideFilename] {
            let row = documentRow(filename)
            await waitUntil("the tree shows \(filename)") { row.exists }
        }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library.document.'"))
        await waitUntil("the expanded Library lists exactly 3 PDFs") { rows.count == 3 }
    }

    func testDocumentRequestChecksVisibilityAtDelivery() async throws {
        try await launchSheaf(extraArguments: ["--sheaf-smoke-library-stand-ins"])
        await openGuide()
        await waitForPage("1 of 12")
        await tap(app.buttons["smoke.standIn.hiddenRequest"].firstMatch, "request Garden Notes during Hide")
        await waitForPageAndRequireItStays("1 of 12")
        await tap(app.buttons["smoke.standIn.visibleRequest"].firstMatch, "request Garden Notes after Show Again")
        await waitForPage("1 of 1")
    }

    func testOpeningTheGuideShowsPageOneOfTwelve() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
    }

    func testPartialTextQualifiesFindAnswers() async throws {
        try await launchSheaf(extraArguments: ["--sheaf-smoke-partial"])
        await openGuide()
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        field.typeText("zucchini\n")
        let reason = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'extracted-text limit'")).firstMatch
        await waitUntil("Find explains why page seven was not searched") {
            reason.exists && self.app.staticTexts["No matches in the searchable text."].firstMatch.exists
        }
        await tap(field, "the Find field")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "zucchini".count) + "retrieval\n")
        let qualified = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Match 1 of ' AND label ENDSWITH ' in searchable text'")).firstMatch
        await waitUntil("Find qualifies the count and keeps the first page") {
            qualified.exists && self.app.staticTexts["Page 1"].firstMatch.exists && reason.exists
        }
    }

    func testFindInThePDFLandsOnTheMatchingPage() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        field.typeText("zucchini\n")
        await waitForPage("7 of 12")
        let match = app.staticTexts["Page 7"].firstMatch
        await waitUntil("Find lists its match on page 7") { match.exists }
        // A query with no match must not leave the earlier match's excerpt beside its answer.
        await tap(field, "the Find field")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "zucchini".count) + "qqqzzzvvv\n")
        let none = app.staticTexts["No matches in this PDF."].firstMatch
        await waitUntil("Find says the new query has no match") { none.exists }
        XCTAssertFalse(match.exists, "The earlier match stayed on screen beside \"No matches in this PDF.\"")
        XCTAssertFalse(app.buttons["find.showPageText"].firstMatch.exists)
        await tap(app.buttons["Done"].firstMatch, "Done in Find")
        await waitForPage("7 of 12")
    }

    /// Start on the second match so that resetting to the first page or losing the cursor is visible.
    func testShowPageTextComparesCopiesAndResumesFind() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        field.typeText("retrieval\n")
        let next = app.buttons["find.next"].firstMatch
        await waitUntil("the first match is counted") { self.app.staticTexts["Match 1 of 12"].firstMatch.exists }
        await tap(next, "Next")
        let place = app.staticTexts["Match 2 of 12"].firstMatch
        await waitUntil("the second match is counted") { place.exists }
        await waitForPage("2 of 12")
        // The guide's title precedes the bounded excerpt. We need the whole saved page.
        await showPageText(2, containing: [Self.guideTitle, "Page 2 of 12", "retrieval"])
        await compareOriginal(2)
        let copy = app.buttons["find.pageText.copy"].firstMatch
        await tap(copy, "Copy Passage")
        await waitUntil("the copy is confirmed") { copy.exists && copy.label == "Copied" }
        await tap(app.buttons["find.pageText.back"].firstMatch, "Back to Find")
        await waitUntil("Find keeps its query and position") { place.exists && field.value as? String == "retrieval" }
        await tap(next, "Next after comparing the page")
        await waitUntil("Find continues to the third match") { self.app.staticTexts["Match 3 of 12"].firstMatch.exists }
        await showPageText(3, containing: ["Page 3 of 12", "retrieval"])
        let body = app.textViews["find.pageText.body"].firstMatch
        // Select a word on the first line of the extracted page, away from the match.
        body.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 24, dy: 18)).doubleTap()
        await waitUntil("arbitrary selection is available to copy") { copy.label == "Copy Selection" }
        await tap(copy, "Copy Selection")
        await waitUntil("the selection is copied") { copy.label == "Copied" }
        await tap(app.buttons["find.pageText.done"].firstMatch, "Done in Page Text")
        await waitForPageAndRequireItStays("3 of 12")
    }

    func testSavePassageAndContinueReading() async throws {
        let arguments = ["-SheafPassageFixture", UUID().uuidString]
        try await launchSheaf(extraArguments: arguments)
        XCTAssertFalse(app.buttons["library.passages"].exists)
        XCTAssertFalse(app.buttons["library.branch.continueReading"].exists)
        await openGuide()
        await waitForPage("1 of 12")
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        field.typeText("zucchini\n")
        await waitForPage("7 of 12")
        await showPageText(7, containing: ["zucchini"])
        let copy = app.buttons["find.pageText.copySource"].firstMatch
        await tap(copy, "Copy with Source")
        await waitUntil("Copy with Source confirms the copy") { copy.label == "Copied" }
        let save = app.buttons["find.pageText.save"].firstMatch
        await tap(save, "Save Passage")
        let note = app.descendants(matching: .any)["find.savePassage.note"].firstMatch
        await tap(note, "Passage note")
        note.typeText("Harvest plan")
        attachEvidence(named: "Save a passage")
        await tap(app.buttons["find.savePassage.confirm"].firstMatch, "Save with a note")
        await waitUntil("Save confirms the passage") { save.exists && save.label == "Saved" }
        await tap(app.buttons["find.pageText.done"].firstMatch, "Done in Page Text")
        await waitForPageAndRequireItStays("7 of 12")

        app.terminate()
        try await launchSheaf(extraArguments: arguments)
        await tap(app.buttons["library.passages"].firstMatch, "Saved Passages")
        let original = app.buttons["passages.open"].firstMatch
        await waitUntil("the quote and note survived relaunch") {
            original.exists && original.label.contains("7") && self.app.staticTexts["Harvest plan"].firstMatch.exists
                && self.app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'zucchini'")).firstMatch.exists
        }
        let actions = app.descendants(matching: .any)["passages.actions"].firstMatch
        await waitUntil("all saved passage controls are reachable") {
            original.isHittable && self.app.buttons["passages.copy"].firstMatch.isHittable && actions.isHittable
        }
        attachEvidence(named: "Saved passages")
        await tap(app.buttons["passages.copy"].firstMatch, "Copy saved passage with source")
        await waitUntil("the saved passage was copied") { self.app.buttons["passages.copy"].firstMatch.label == "Copied" }
        await tap(original, "Open the saved page")
        await waitForPageAndRequireItStays("7 of 12")

        app.terminate()
        try await launchSheaf(extraArguments: arguments)
        await tap(app.buttons["library.branch.continueReading"].firstMatch, "Continue Reading")
        let resume = app.buttons["reading.document." + Self.guideFilename].firstMatch
        await waitUntil("Continue Reading shows the page") {
            resume.exists && (resume.value as? String) == "Page 7 of 12"
        }
        attachEvidence(named: "Continue Reading")
        await tap(resume, "Resume the guide")
        await waitForPageAndRequireItStays("7 of 12")
    }

    /// The scan has no embedded text. Its image and its OCR must lead to the same reference on page 7.
    func testShowPageTextOnScannedPage() async throws {
        let isolated = ["-SheafPassageFixture", UUID().uuidString]
        try await launchSheaf(extraArguments: isolated + ["--sheaf-smoke-scan"])
        await openGuide()
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        field.typeText("orchard\n")
        await waitForPage("7 of 12")
        await showPageText(7, containing: ["Orchard", "4826"])
        await compareOriginal(7)
        let reading = app.buttons["find.returnToReading"].firstMatch
        await waitUntil("the starting page is offered") { reading.exists && reading.label.contains("1") }
        await tap(reading, "Return to the page before Find")
        await waitForPageAndRequireItStays("1 of 12")
        app.terminate()
        try await launchSheaf(extraArguments: isolated)
        XCTAssertFalse(app.buttons["library.branch.continueReading"].exists,
                       "Returning to the first page recorded the temporary OCR match as progress")
    }

    private func showPageText(_ page: Int, containing words: [String]) async {
        let heading = app.staticTexts["Page \(page)"].firstMatch
        await waitUntil("the match on page \(page) appears") { heading.exists }
        let show = app.buttons["find.showPageText"].firstMatch
        // The action can be below the visible part of Find's short sheet on iPad.
        if !show.exists || !show.isHittable { heading.swipeUp() }
        await tap(show, "Show Page Text")
        let body = app.descendants(matching: .any)["find.pageText.body"].firstMatch
        await waitUntil("the extracted text for page \(page) is present") {
            guard body.exists, let value = body.value as? String else { return false }
            let text = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return words.allSatisfy { text.localizedCaseInsensitiveContains($0) }
        }
        attachEvidence(named: "Extracted page \(page)")
    }

    private func compareOriginal(_ page: Int) async {
        let body = app.descendants(matching: .any)["find.pageText.body"].firstMatch
        let before = body.value as? String
        await tap(app.buttons["find.pageText.original"].firstMatch, "Original")
        let preview = app.descendants(matching: .any)["find.pageText.preview"].firstMatch
        await waitUntil("the original page \(page) is shown") { preview.exists && preview.label.contains(" \(page)") }
        attachEvidence(named: "Original page \(page)")
        await tap(app.buttons["find.pageText.extracted"].firstMatch, "Extracted text")
        await waitUntil("the same page text returns") { body.exists && body.value as? String == before }
    }

    func testFindForgetsMatchesWhenSameLengthPDFChanges() async throws {
        let run = UUID().uuidString
        try await launchSheaf(extraArguments: ["--sheaf-smoke-replacement", run])
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let roots = try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("Library/Application Support/" + run) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Next.pdf").path) }
        XCTAssertEqual(roots.count, 1)
        let root = try XCTUnwrap(roots.first)
        let guide = root.appendingPathComponent("Synthetic PDFs/" + Self.guideFilename)
        let initialBytes = try Data(contentsOf: guide)
        let replacement = try Data(contentsOf: root.appendingPathComponent("Next.pdf"))
        await openGuide()
        await waitForPage("1 of 2")
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let ready = app.staticTexts["smoke.readyDigest"].firstMatch
        await waitUntil("the first guide has been read") { ready.exists }
        let original = ready.label
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        field.typeText("indigo\n")
        await waitUntil("all eight matches are counted") { self.app.staticTexts["Match 1 of 8"].firstMatch.exists }
        await tap(field, "the Find field")
        field.typeText("\n")
        let second = app.staticTexts["Match 2 of 8"].firstMatch
        await waitUntil("the same PDF advances normally") { second.exists }
        await tap(field, "the Find field")
        field.typeText("\n")
        let release = app.buttons["smoke.releaseCount"].firstMatch
        await waitUntil("the third count is waiting") { release.exists }
        // Model an outside editor only inside this launch's unique synthetic folder.
        try replacement.write(to: guide, options: .atomic)
        await waitUntil("the replacement has been read", timeout: Self.workTimeout) {
            ready.exists && ready.label != original
        }
        XCTAssertFalse(second.exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'orchard'")).firstMatch.exists)
        XCTAssertFalse(app.buttons["find.showPageText"].firstMatch.exists)
        XCTAssertEqual(field.value as? String, "indigo")
        await tap(field, "the preserved query")
        field.typeText("\n")
        await waitUntil("the new count and excerpt are from the replacement") {
            self.app.staticTexts["Match 1 of 1"].firstMatch.exists &&
            self.app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'meadow'")).firstMatch.exists
        }
        // Find can settle at its medium height with the keyboard still above
        // the delayed-count control. Expand the sheet without resubmitting.
        if !release.isHittable { app.navigationBars["Find"].firstMatch.swipeUp() }
        await tap(release, "deliver the older count last")
        await waitUntil("the late count is released") { !release.exists }
        XCTAssertTrue(app.staticTexts["Match 1 of 1"].firstMatch.exists)
        await showPageText(1, containing: ["indigo", "meadow"])
        let body = app.descendants(matching: .any)["find.pageText.body"].firstMatch
        let text = try XCTUnwrap(body.value as? String)
        XCTAssertFalse(text.localizedCaseInsensitiveContains("orchard"))
        // Change the synthetic file once more, this time while the comparison is open.
        try initialBytes.write(to: guide, options: .atomic)
        await waitUntil("the stale page and its copy command disappear") {
            ready.exists && ready.label == original && !body.exists && !self.app.buttons["find.pageText.copy"].exists
        }
        XCTAssertEqual(field.value as? String, "indigo")
    }

    func testReturnInFindMovesToTheNextMatch() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        // The fixture has "retrieval" once on each of its 12 pages.
        field.typeText("retrieval\n")
        let first = app.staticTexts["Page 1"].firstMatch
        await waitUntil("Find lists its first match on page 1") { first.exists }
        await waitForPage("1 of 12")
        // Return again, with the query unchanged, must move on to the next match.
        await tap(field, "the Find field")
        field.typeText("\n")
        await waitForPage("2 of 12")
        let second = app.staticTexts["Page 2"].firstMatch
        await waitUntil("Find lists the next match on page 2") { second.exists }
        // Find also says which match this is, of how many.
        let place = app.staticTexts["Match 2 of 12"].firstMatch
        await waitUntil("Find says this is match 2 of 12") { place.exists }
    }

    /// USE-3: Find opens with the cursor in its field, so the word can be typed at once.
    /// Nothing in Find is tapped before the typing here, and typing into a field that does
    /// not have the keyboard is an error. The field used to open without the cursor, and had
    /// to be tapped before anything could be typed.
    func testFindFieldIsReadyToTypeWhenFindOpens() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await waitUntil("Find opens") { field.exists }
        field.typeText("zucchini\n")
        await waitForPage("7 of 12")
        let match = app.staticTexts["Page 7"].firstMatch
        await waitUntil("Find lists its match on page 7") { match.exists }
        await tap(app.buttons["Done"].firstMatch, "Done in Find")

        // Opened again, Find still holds the word, and the cursor is in its field again.
        // The guide has the word once, so Return goes round the PDF and back to it.
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await tap(app.descendants(matching: .any)["reader.find.open"].firstMatch, "the Find command")
        await waitUntil("Find opens again with the word still in its field") {
            field.exists && field.value as? String == "zucchini"
        }
        field.typeText("\n")
        let wentRound = app.staticTexts["Continued from the beginning"].firstMatch
        // The page does not change on a single match. The status must be
        // visible without first scrolling past the matching passage.
        await waitUntil("Return shows that Find continued from the beginning") {
            wentRound.exists && wentRound.isHittable
        }
        await waitForPage("7 of 12")
        await tap(app.buttons["find.previous"].firstMatch, "Previous on the only match")
        let backwards = app.staticTexts["Continued from the end"].firstMatch
        await waitUntil("Previous replaces the forward status and keeps the match") {
            backwards.exists && backwards.isHittable && !wentRound.exists && match.exists &&
                self.app.staticTexts["Match 1 of 1"].firstMatch.exists
        }
        await waitForPage("7 of 12")
    }

    /// USE-3: Find's field takes the cursor when Find opens, and not again when it is scrolled
    /// out of view and back. The field is a row of a list, and a row appears anew each time it
    /// comes back into view: taking the cursor each time would bring the keyboard back over a
    /// match the user had scrolled down to read. The text is made large here, so that Find
    /// has more to show than fits and its field can be scrolled away.
    func testFindFieldTakesTheCursorOnlyWhenFindOpens() async throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("Scrolling Find's field away is checked on iPhone, where Find is short enough to need scrolling.")
        }
        try await launchSheaf(extraArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        await openGuide()
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await waitUntil("Find opens") { field.exists }
        // The on-screen keyboard is how this check sees that the field has the cursor.
        let keyboard = app.keyboards.firstMatch
        guard keyboard.waitForExistence(timeout: 10) else {
            throw XCTSkip("This simulator shows no on-screen keyboard, so whether Find's field took the cursor again cannot be seen.")
        }
        // The fixture has "retrieval" on every page. Return puts the keyboard away.
        field.typeText("retrieval\n")
        let first = app.staticTexts["Page 1"].firstMatch
        await waitUntil("Find lists its first match on page 1") { first.exists }
        await waitUntil("Return puts the keyboard away") { !keyboard.exists }
        // Find settles back to its resting height once the keyboard has gone.
        try? await Task.sleep(for: .seconds(1))

        // Drags run between two points just below the field's resting place, inside Find's list.
        let resting = field.frame
        let upperY = resting.maxY + 16
        let span = min(200, window.frame.maxY - 50 - upperY)
        let upper = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: resting.midX, dy: upperY))
        let lower = upper.withOffset(CGVector(dx: 0, dy: span))
        var drags = 0
        while field.exists, drags < 8 {
            lower.press(forDuration: 0.1, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.3)
            drags += 1
        }
        XCTAssertFalse(field.exists, "Find's field did not scroll out of view; this check needs Find to show more than fits")
        // Back to its resting place and no further: a drag past the top of the list would pull
        // Find itself down. It stops at once if the keyboard comes back, which moves Find.
        // These drags run at the usual speed: on a small iPhone a slow drag downwards from
        // here does not move the list at all, though a finger doing the same does.
        drags = 0
        while !keyboard.exists, drags < 8 {
            let above = field.exists ? resting.minY - field.frame.minY : span
            guard above > 20 else { break }
            upper.press(forDuration: 0.1, thenDragTo: upper.withOffset(CGVector(dx: 0, dy: min(above, span))),
                        withVelocity: .default, thenHoldForDuration: 0.3)
            drags += 1
        }
        // Time for the keyboard to come up, if the field took the cursor again.
        try? await Task.sleep(for: .seconds(1))
        XCTAssertFalse(keyboard.exists, "Find's field took the cursor again when it was scrolled back into view, and the keyboard came back")
        XCTAssertTrue(field.exists && field.isHittable, "Find's field did not come back into view")
    }

    func testDetailsShowTheTitleAndNotes() async throws {
        try await launchSheaf()
        await openGuide()
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        await tap(app.buttons["Details"].firstMatch, "the Details choice")
        let title = app.staticTexts["Title, " + Self.guideTitle].firstMatch
        await waitUntil("Details shows the title \(Self.guideTitle)") { title.exists }
        let notes = app.staticTexts[Self.guideNotes].firstMatch
        await waitUntil("Details shows the fixture notes") { notes.exists }
    }

    /// A tag on Details searches the library for the PDFs that have it.
    func testATagOnDetailsSearchesTheLibraryForIt() async throws {
        try await launchSheaf()
        await openGuide()
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        await tap(app.buttons["Details"].firstMatch, "the Details choice")
        await tap(app.buttons["Tag reading"].firstMatch, "the tag \"reading\" on Details")
        let search = app.searchFields.firstMatch
        await waitUntil("the library's search field holds #reading") { search.exists && (search.value as? String) == "#reading" }
        let guide = documentRow(Self.guideFilename)
        await waitUntil("the search lists the guide, which has that tag") { guide.exists }
    }

    /// A collection named on Details shows that collection in the library. On iPhone the
    /// library used to stay covered by Details.
    func testACollectionOnDetailsShowsItInTheLibrary() async throws {
        try await launchSheaf()
        await openGuide()
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        await tap(app.buttons["Details"].firstMatch, "the Details choice")
        let collection = app.buttons["Smoke Reading List"].firstMatch
        for _ in 0..<5 where !(collection.exists && collection.isHittable) { window.swipeUp() }
        await tap(collection, "the collection named on Details")
        let search = app.searchFields.firstMatch
        await waitUntil("the library is shown") { search.exists }
    }

    /// A search asked for from outside, as the Search Sheaf shortcut asks, shows the library
    /// and its results even while a PDF is open.
    func testASearchRequestShowsTheLibraryOverAnOpenPDF() async throws {
        try await launchSheaf(extraArguments: ["--sheaf-smoke-library-stand-ins"])
        await openGuide()
        await tap(app.buttons["smoke.standIn.searchRequest"].firstMatch, "the stand-in for a search request")
        let search = app.searchFields.firstMatch
        await waitUntil("the library's search field holds zucchini") { search.exists && (search.value as? String) == "zucchini" }
        let guide = documentRow(Self.guideFilename)
        await waitUntil("the search lists the guide") { guide.exists && guide.label.contains("page 7") }
    }

    /// Typing # and the start of a tag offers the tag, and choosing it completes the filter.
    func testTypingAHashOffersTheLibrarysTags() async throws {
        try await launchSheaf()
        await openGuide()
        await returnToLibrary()
        let search = app.searchFields.firstMatch
        await tap(search, "the library search field")
        search.typeText("#rea")
        let suggestion = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "#reading")).firstMatch
        await tap(suggestion, "the suggestion #reading")
        await waitUntil("the search field holds the completed filter") { (search.value as? String) == "#reading " }
        let guide = documentRow(Self.guideFilename)
        await waitUntil("the search lists the guide, which has that tag") { guide.exists }
    }

    func testLibrarySearchFindsTheMarkerOnPageSeven() async throws {
        try await launchSheaf()
        await openGuide()
        await returnToLibrary()
        let search = app.searchFields.firstMatch
        await tap(search, "the library search field")
        search.typeText("zucchini")
        let results = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library.document.'"))
        let guide = documentRow(Self.guideFilename)
        await waitUntil("search shows the guide matched on page 7") {
            guide.exists && guide.label.contains("page 7")
        }
        XCTAssertEqual(results.count, 1, "Search for zucchini should show exactly one result")
        XCTAssertTrue(guide.label.hasPrefix(Self.guideTitle), guide.label)
        // Kept to look at: the searched word is marked in the passage.
        attachEvidence(named: "search result")
    }

    /// A search result that says "page 7" opens the PDF at page 7, and the page is still 7
    /// after a look at Details. On iPhone in Continuous the reader used to come up at page 1.
    func testSearchResultOpensAtItsPageAndStaysThereAfterDetails() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
        await chooseContinuousLayout()
        await returnToLibrary()
        let search = app.searchFields.firstMatch
        await tap(search, "the library search field")
        search.typeText("zucchini")
        let guide = documentRow(Self.guideFilename)
        await waitUntil("search shows the guide matched on page 7") {
            guide.exists && guide.label.contains("page 7")
        }
        await tap(guide, "the guide's search result")
        await waitForPageAndRequireItStays("7 of 12")
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        await tap(app.buttons["Details"].firstMatch, "the Details choice")
        let title = app.staticTexts["Title, " + Self.guideTitle].firstMatch
        await waitUntil("Details shows the title \(Self.guideTitle)") { title.exists }
        await tap(app.buttons["PDF"].firstMatch, "the PDF choice")
        await waitForPageAndRequireItStays("7 of 12")
    }

    /// FUNC-1: a PDF opened from a search result has the search's words found on the page
    /// the result named, as if Find had been used: the reader highlights the match, and Find,
    /// opened without typing, holds the words and the match. The library used to give the
    /// reader only the page, so nothing was highlighted and Find opened empty.
    func testSearchResultOpensWithItsMatchFound() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
        await chooseContinuousLayout()
        await returnToLibrary()
        let search = app.searchFields.firstMatch
        await tap(search, "the library search field")
        search.typeText("zucchini")
        let guide = documentRow(Self.guideFilename)
        await waitUntil("search shows the guide matched on page 7") {
            guide.exists && guide.label.contains("page 7")
        }
        await tap(guide, "the guide's search result")
        await waitForPageAndRequireItStays("7 of 12")
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        let find = app.descendants(matching: .any)["reader.find.open"].firstMatch
        await waitUntil("Reader options opens") { find.exists && find.isHittable }
        // The reader says so in this menu only when it has highlighted a match on the page.
        let highlighted = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Matching embedded text is highlighted.")).firstMatch
        // The highlight and what Find holds are checked in one run, so a failure of one still shows the others.
        continueAfterFailure = true
        XCTAssertTrue(highlighted.exists, "The reader did not highlight the search's match on the page")
        continueAfterFailure = false
        await tap(find, "the Find command")
        // Nothing is typed: the words and the match come from the library search.
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await waitUntil("Find opens") { field.exists }
        continueAfterFailure = true
        await waitUntil("Find opens with the library search's words in its field", timeout: 10) {
            field.value as? String == "zucchini"
        }
        let match = app.staticTexts["Page 7"].firstMatch
        await waitUntil("Find shows the search's match on page 7", timeout: 10) { match.exists }
    }

    /// FUNC-1: a page asked for while a search result still waits for its match is the page
    /// the reader shows, and Find holds nothing from that result. A search result chosen
    /// while Details is showing waits for its match before it makes a reader. When the wait
    /// ended it used to send the reader to the result's page, whatever had been asked for since.
    ///
    /// The library is beside Details only on an iPad or a Mac. Here the library's two taps
    /// are made by stand-ins (`SheafLibraryStandIns` in App/Views/SheafLibraryView.swift),
    /// which also keep a result's match from being looked for until Release is tapped.
    /// Details' Page 7 button is the real one.
    func testAPageAskedForWhileASearchResultWaitsIsThePageShown() async throws {
        try await launchSheaf(extraArguments: ["--sheaf-smoke-library-stand-ins"])
        await openGuide()
        await waitForPage("1 of 12")
        await chooseContinuousLayout()
        let searchResult = app.buttons["smoke.standIn.searchResult"].firstMatch
        let release = app.buttons["smoke.standIn.release"].firstMatch
        // Suggested keywords appear only after the PDF's text has been read.
        let addAsTag = app.buttons["Add as tag"].firstMatch

        // Details' Page 7 button is tapped while the guide's search result on page 1 waits.
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        await tap(app.buttons["Details"].firstMatch, "the Details choice")
        await waitUntil("Details lists a suggested keyword") { addAsTag.exists }
        let pageSeven = app.buttons["Page 7"].firstMatch
        var swipes = 0
        while !(pageSeven.exists && pageSeven.isHittable), swipes < 5 {
            window.swipeUp(velocity: .slow)
            swipes += 1
        }
        await tap(searchResult, "the stand-in for the guide's search result on page 1")
        await tap(pageSeven, "the Page 7 button beside a suggested keyword")
        await waitForPage("7 of 12")
        await tap(release, "Release, so the search result's match is looked for")
        try? await Task.sleep(for: .seconds(2))
        // Both ways of asking, and what Find holds, are checked in one run, so a failure of one still shows the others.
        continueAfterFailure = true
        XCTAssertEqual(pageIndicator.label, "7 of 12",
                       "The search result that was waiting moved the reader after Details' Page 7 button was tapped")
        continueAfterFailure = false

        // Page 3 of the guide is asked for from the library while the search result on page 1 waits.
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        await tap(app.buttons["Details"].firstMatch, "the Details choice")
        await waitUntil("Details lists a suggested keyword") { addAsTag.exists }
        await tap(searchResult, "the stand-in for the guide's search result on page 1")
        await tap(app.buttons["smoke.standIn.page"].firstMatch, "the stand-in for a request from the library for page 3")
        await waitForPage("3 of 12")
        await tap(release, "Release, so the search result's match is looked for")
        try? await Task.sleep(for: .seconds(2))
        continueAfterFailure = true
        XCTAssertEqual(pageIndicator.label, "3 of 12",
                       "The search result that was waiting moved the reader after page 3 was asked for from the library")
        continueAfterFailure = false

        // Neither result was shown, so Find holds neither its words nor its match.
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await waitUntil("Find opens") { field.exists }
        continueAfterFailure = true
        XCTAssertNotEqual(field.value as? String, "retrieval",
                          "Find holds the words of a search result that a later page request replaced")
        XCTAssertFalse(app.staticTexts["Page 1"].firstMatch.exists,
                       "Find holds the match of a search result that a later page request replaced")
    }

    /// The PDF that is still chosen, opened again after a look at the library, comes up at
    /// the page being read.
    func testReopeningAPDFResumesAtTheLastPageRead() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
        await chooseContinuousLayout()
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        field.typeText("zucchini\n")
        await waitForPage("7 of 12")
        await tap(app.buttons["Done"].firstMatch, "Done in Find")
        await waitForPage("7 of 12")
        await returnToLibrary()
        await openGuide()
        await waitForPageAndRequireItStays("7 of 12")
    }

    /// A PDF chosen in the library opens at its first page, also when it was read before:
    /// the page being read is kept only while that PDF stays chosen. It used to be kept
    /// for every PDF, and between launches, so a PDF opened at a page nothing explained.
    func testChoosingAnotherPDFAndComingBackOpensAtTheFirstPage() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
        await chooseContinuousLayout()
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        field.typeText("zucchini\n")
        await waitForPage("7 of 12")
        await tap(app.buttons["Done"].firstMatch, "Done in Find")
        await waitForPage("7 of 12")
        await returnToLibrary()
        await openDocument("Garden Notes.pdf")
        await returnToLibrary()
        await openGuide()
        await waitForPageAndRequireItStays("1 of 12")
    }

    /// The Page button beside a suggested keyword on Details opens the page it names, not
    /// the page last read. The fixture's keyword "Photography" is found on page 7 only.
    func testDetailsPageButtonOpensThatPage() async throws {
        try await launchSheaf()
        await openGuide()
        await waitForPage("1 of 12")
        await chooseContinuousLayout()
        await tap(app.descendants(matching: .any)["reader.options"].firstMatch, "Reader options")
        await chooseFind()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find in this PDF")).firstMatch
        await tap(field, "the Find field")
        // The fixture has "retrieval" once on each of its 12 pages, so Return twice reads page 2:
        // the page last read is then neither page 1 nor the page the button names.
        field.typeText("retrieval\n")
        let first = app.staticTexts["Page 1"].firstMatch
        await waitUntil("Find lists its first match on page 1") { first.exists }
        await tap(field, "the Find field")
        field.typeText("\n")
        await waitForPage("2 of 12")
        await tap(app.buttons["Done"].firstMatch, "Done in Find")
        await waitForPage("2 of 12")
        await tap(app.buttons["reader.options"].firstMatch, "the Reader options menu")
        await tap(app.buttons["Details"].firstMatch, "the Details choice")
        // Suggested keywords appear only after the PDF's text has been read.
        let addAsTag = app.buttons["Add as tag"].firstMatch
        await waitUntil("Details lists a suggested keyword") { addAsTag.exists }
        let pageSeven = app.buttons["Page 7"].firstMatch
        var swipes = 0
        while !(pageSeven.exists && pageSeven.isHittable), swipes < 5 {
            window.swipeUp(velocity: .slow)
            swipes += 1
        }
        await tap(pageSeven, "the Page 7 button beside a suggested keyword")
        await waitForPageAndRequireItStays("7 of 12")
    }

    /// REL-3: a PDF that can no longer be read while it is open shows "PDF unavailable" with
    /// Retry, and the reader counts no pages then. It used to forget the page being read:
    /// Retry, and the reopening when Sheaf came back to the front, went to the page the reader
    /// had started at, and that page replaced the reading position.
    ///
    /// The reader here starts at page 3. The guide is taken out of the fixture folder while
    /// the contact sheet is open, as the Files app could do it, and a page is tapped there.
    /// It is put back before Retry, and the second time before Sheaf returns to the front.
    func testAPDFThatStopsBeingReadableComesBackAtThePageBeingRead() async throws {
        try await launchSheaf()
        let guide = try guideInTheFixtureFolder()
        let setAside = FileManager.default.temporaryDirectory
            .appendingPathComponent("Guide set aside " + UUID().uuidString + ".pdf")
        // Whatever happens below, the guide is back in its folder afterwards, and the contact
        // sheet is not left chosen: with it saved, the reader opens with its controls closed
        // and no page indicator, and every later check would stop where it opens a PDF.
        addTeardownBlock { @MainActor in
            if !FileManager.default.fileExists(atPath: guide.path) {
                try? FileManager.default.moveItem(at: setAside, to: guide)
            }
            self.chooseAReadingLayoutIfTheContactSheetIsChosen()
        }
        await openGuide()
        await waitForPage("1 of 12")
        // Read to page 3, leave, and open the guide again: this reader starts at page 3.
        await showContactSheet()
        await tap(contactSheetPage(3), "page 3 in the contact sheet")
        await waitForPage("3 of 12")
        await returnToLibrary()
        await openGuide()
        await waitForPage("3 of 12")

        // Page 5 is tapped while the guide is away: the reader says so and offers Retry.
        await showContactSheet()
        let pageFive = contactSheetPage(5)
        await waitUntil("the contact sheet shows page 5") { pageFive.exists }
        try FileManager.default.moveItem(at: guide, to: setAside)
        await tap(pageFive, "page 5 in the contact sheet")
        // Sheaf watches the folder. The reader says the PDF is unavailable and offers Retry;
        // once the folder has been looked at again, Sheaf says the PDF is no longer in the
        // folder and offers Try again. Which is on screen depends on which was first.
        let retry = app.buttons["reader.error.retry"].firstMatch
        let tryAgain = app.buttons["Try again"].firstMatch
        await waitUntil("Sheaf says the PDF is unavailable and offers to try again") { retry.exists || tryAgain.exists }
        try FileManager.default.moveItem(at: setAside, to: guide)
        // Sheaf may see the guide come back before either button is tapped.
        if retry.exists, retry.isHittable { retry.tap() } else if tryAgain.exists, tryAgain.isHittable { tryAgain.tap() }
        let afterRetry = await pageOnceTheGuideHasItsPagesAgain()
        // Both ways back are checked in one run, so a failure here still shows the second.
        continueAfterFailure = true
        XCTAssertEqual(afterRetry, "5 of 12", "Retry did not open the guide at page 5, the page being read")
        continueAfterFailure = false

        // Page 7 is tapped while the guide is away, and Sheaf leaves the front and returns.
        // The contact sheet opens with the page being read in its top row, so each page
        // tapped here is a later one: earlier pages may be scrolled out of sight.
        await showContactSheet()
        let pageSeven = contactSheetPage(7)
        await waitUntil("the contact sheet shows page 7") { pageSeven.exists }
        try FileManager.default.moveItem(at: guide, to: setAside)
        await tap(pageSeven, "page 7 in the contact sheet")
        await waitUntil("Sheaf says the PDF is unavailable and offers to try again") { retry.exists || tryAgain.exists }
        // Another app in front is a real change of state on every device this runs on.
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        let left = app.wait(for: .runningBackground, timeout: 5) || app.wait(for: .runningBackgroundSuspended, timeout: 10)
        XCTAssertTrue(left, "Sheaf did not leave the front (state \(app.state.rawValue))")
        try FileManager.default.moveItem(at: setAside, to: guide)
        app.activate()
        let afterReturn = await pageOnceTheGuideHasItsPagesAgain()
        XCTAssertEqual(afterReturn, "7 of 12",
                       "Coming back to Sheaf did not open the guide at page 7, the page being read")
    }

    /// The fixture's guide, in the app's own folder on this simulator. A simulator's
    /// processes share one file system, so a check can take the PDF out of the fixture
    /// folder and put it back while Sheaf stays in front. The folder is named in
    /// App/Testing/SheafSmokeFixture.swift, which writes the guide again if it is missing.
    private func guideInTheFixtureFolder() throws -> URL {
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let path = "Library/Application Support/Sheaf Smoke Fixture v3/Synthetic PDFs/" + Self.guideFilename
        let found = try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent(path) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard found.count == 1 else {
            XCTFail("Expected the fixture's guide in one app folder beside \(containers.path), found it in \(found.count)")
            throw CocoaError(.fileNoSuchFile)
        }
        return found[0]
    }

    /// USE-3: a page chosen in the contact sheet opens in the layout the sheet was chosen from,
    /// and the PDF opened next opens in it too. It used to open in 1-up, and 1-up was then the
    /// layout of every PDF opened after. Checked from 2-up and then from 1-up, so a page that
    /// always opens in one layout fails one of the two. 1-up is left chosen.
    func testAPageChosenInTheContactSheetOpensInTheLayoutTheSheetWasChosenFrom() async throws {
        try await launchSheaf()
        addTeardownBlock { @MainActor in self.chooseAReadingLayoutIfTheContactSheetIsChosen() }
        for title in ["2-up", "1-up"] {
            // The guide opens at page 1: it was not open in this launch, or another PDF was opened since.
            await openGuide()
            await waitForPage("1 of 12")
            let reading = app.segmentedControls["reader.layout"].buttons[title].firstMatch
            await tap(reading, "the \(title) choice")
            await waitUntil("\(title) is the layout chosen") { reading.isSelected }
            await showContactSheet()
            await tap(contactSheetPage(5), "page 5 in the contact sheet")
            await waitForPageAndRequireItStays("5 of 12")
            let shown = XCTAttachment(screenshot: window.screenshot())
            shown.name = "page 5 chosen in the contact sheet, opened from \(title)"; shown.lifetime = .keepAlways
            add(shown)
            XCTAssertEqual(chosenLayout(), title,
                           "Page 5, chosen in the contact sheet, did not open in \(title), the layout the sheet was chosen from")
            await returnToLibrary()
            await openDocument("Garden Notes.pdf")
            await waitForPage("1 of 1")
            XCTAssertEqual(chosenLayout(), title, "The PDF opened next did not open in \(title)")
            await returnToLibrary()
        }
    }

    /// The layout the reader's layout control shows chosen, if it shows one.
    private func chosenLayout() -> String? {
        let layouts = app.segmentedControls["reader.layout"]
        return ["1-up", "Continuous", "2-up", "Contact sheet"].first { layouts.buttons[$0].firstMatch.isSelected }
    }

    /// A tap on the page puts the reader's controls away, and the status bar with its
    /// clock and battery goes with them. The next tap brings both back.
    func testTappingThePageHidesTheStatusBarWithTheControls() async throws {
        try await launchSheaf()
        await openGuide()
        let statusBar = XCUIApplication(bundleIdentifier: "com.apple.springboard").statusBars.firstMatch
        let controls = app.segmentedControls["reader.layout"].buttons["1-up"].firstMatch
        let page = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        await waitUntil("the reader's controls and the status bar are shown") { controls.exists && statusBar.exists }

        let onePage = app.segmentedControls["reader.layout"].buttons["1-up"].firstMatch
        if !onePage.isSelected { onePage.tap() }
        /// The lower two thirds of the screen, which no bar is ever over.
        func pagePixels(_ name: String) throws -> Data {
            Thread.sleep(forTimeInterval: 1.5)
            let screenshot = window.screenshot()
            let kept = XCTAttachment(screenshot: screenshot)
            kept.name = name; kept.lifetime = .keepAlways
            add(kept)
            let image = try XCTUnwrap(screenshot.image.cgImage)
            let cropped = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: image.height / 3, width: image.width,
                                                                 height: image.height / 2)))
            let context = try XCTUnwrap(CGContext(data: nil, width: cropped.width, height: cropped.height, bitsPerComponent: 8,
                                                  bytesPerRow: cropped.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
            return Data(bytes: try XCTUnwrap(context.data), count: cropped.width * cropped.height * 4)
        }
        let withControls = try pagePixels("page with the controls")

        page.tap()
        await waitUntil("the controls and the status bar are hidden") { !controls.exists && !statusBar.exists }
        XCTAssertEqual(try pagePixels("page only"), withControls, "Putting the controls away moved or resized the page")

        page.tap()
        await waitUntil("the controls and the status bar are back") { controls.exists && statusBar.exists }
        XCTAssertEqual(try pagePixels("page with the controls again"), withControls, "Bringing the controls back moved or resized the page")
    }

    /// Turned on its side, the reader still has its whole bar: the way back, all four
    /// layouts in one control, and the menu. Opening the PDF has closed the library beside it.
    func testOnItsSideTheReaderKeepsItsWholeBarAndTheLibraryIsClosed() async throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        try await launchSheaf()
        await openGuide()
        let layouts = app.segmentedControls["reader.layout"]
        await waitUntil("the layout control is shown") { layouts.exists }
        try await Task.sleep(for: .seconds(1.5))
        let kept = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        kept.name = "reader on its side"; kept.lifetime = .keepAlways
        add(kept)
        for title in ["1-up", "Continuous", "2-up", "Contact sheet"] {
            XCTAssertTrue(layouts.buttons[title].isHittable, "\(title) is not in the reader's bar")
        }
        XCTAssertTrue(app.buttons["reader.options"].firstMatch.isHittable, "The reader's menu is not in its bar")
        XCTAssertTrue(app.buttons["reader.library.toggle"].firstMatch.isHittable, "The way back to the library is not in the bar")
        let row = documentRow(Self.guideFilename)
        XCTAssertFalse(row.exists && row.isHittable, "The library is still open beside the PDF")
    }

    /// A pinch on the page grid changes how many pages go across, both ways, and the
    /// pages are still there to tap afterwards.
    func testPinchingThePageGridChangesHowManyGoAcross() async throws {
        try await launchSheaf()
        await openGuide()
        let layouts = app.segmentedControls["reader.layout"]
        await tap(layouts.buttons["Contact sheet"].firstMatch, "the contact sheet choice")
        let grid = app.collectionViews["reader.contact.grid"].firstMatch
        let first = app.buttons["reader.contact.page.1"].firstMatch
        await waitUntil("the page grid shows page 1") { grid.exists && first.exists }
        // The pinched page stays in the middle, so page 1 may leave the view: any page in view will do.
        let anyPage = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'reader.contact.page.'")).firstMatch
        func settledWidth() async throws -> CGFloat {
            try await Task.sleep(for: .seconds(1))
            return anyPage.exists ? anyPage.frame.width : 0
        }
        // The size is kept between launches: go to the most across first, then back.
        grid.pinch(withScale: 0.4, velocity: -2)
        let small = try await settledWidth()
        grid.pinch(withScale: 2.5, velocity: 2)
        let large = try await settledWidth()
        let kept = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        kept.name = "page grid after pinching out"; kept.lifetime = .keepAlways
        add(kept)
        XCTAssertGreaterThan(large, small + 20, "Pinching out did not put fewer pages across: \(small) then \(large)")
        grid.pinch(withScale: 0.4, velocity: -2)
        let smallAgain = try await settledWidth()
        XCTAssertLessThan(smallAgain, large - 20, "Pinching in did not put more pages across: \(large) then \(smallAgain)")
        // A pinch past the most or the fewest across changes nothing: the pages must come
        // back to the size they were, not stay as small or as large as they were pinched.
        for _ in 0..<3 { grid.pinch(withScale: 0.4, velocity: -2) }
        let most = try await settledWidth()
        grid.pinch(withScale: 0.4, velocity: -2)
        let pastMost = try await settledWidth()
        XCTAssertEqual(pastMost, most, accuracy: 1, "A pinch in past the most across left the pages scaled")
        for _ in 0..<5 { grid.pinch(withScale: 2.5, velocity: 2) }
        let fewest = try await settledWidth()
        grid.pinch(withScale: 2.5, velocity: 2)
        let pastFewest = try await settledWidth()
        let past = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        past.name = "page grid after pinching out past the fewest across"; past.lifetime = .keepAlways
        add(past)
        XCTAssertEqual(pastFewest, fewest, accuracy: 1, "A pinch out past the fewest across left the pages scaled")
        XCTAssertLessThan(pastFewest, grid.frame.width / 2, "The pages are wider than the fewest across allows")
        XCTAssertTrue(anyPage.isHittable, "No page can be tapped after pinching")
        // Leave a reading layout chosen for the checks that follow.
        await tap(layouts.buttons["1-up"].firstMatch, "the 1-up choice")
    }

    /// In 1-up a pinch can enlarge the page and can never make it smaller than it fits:
    /// the page looks the same after a pinch inwards as before it, enlarged or not.
    func testPinchingInNeverMakesThePageSmallerThanItFits() async throws {
        try await launchSheaf()
        await openGuide()
        // The layout is kept between launches, and Continuous can be zoomed out.
        let onePage = app.segmentedControls["reader.layout"].buttons["1-up"].firstMatch
        await tap(onePage, "the 1-up choice")
        await waitUntil("1-up is the layout chosen") { onePage.isSelected }
        // The page's own scroll view where there is one: a pinch across a whole iPad
        // window starts at the screen's edges, where it does not reach the page.
        let scroll = app.scrollViews.firstMatch
        let reader = scroll.exists ? scroll : app.windows.firstMatch
        /// The middle of the page, clear of the status bar and the reader's controls.
        func middleOfThePage(_ name: String) throws -> Data {
            Thread.sleep(forTimeInterval: 2)
            let screenshot = window.screenshot()
            let kept = XCTAttachment(screenshot: screenshot)
            kept.name = name; kept.lifetime = .keepAlways
            add(kept)
            let image = try XCTUnwrap(screenshot.image.cgImage)
            let band = CGRect(x: 0, y: image.height * 3 / 10, width: image.width, height: image.height * 3 / 10)
            let cropped = try XCTUnwrap(image.cropping(to: band))
            let context = try XCTUnwrap(CGContext(data: nil, width: cropped.width, height: cropped.height, bitsPerComponent: 8,
                                                  bytesPerRow: cropped.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
            return Data(bytes: try XCTUnwrap(context.data), count: cropped.width * cropped.height * 4)
        }
        let fitted = try middleOfThePage("fitted")

        reader.pinch(withScale: 0.4, velocity: -1)
        XCTAssertEqual(try middleOfThePage("after a pinch inwards"), fitted,
                       "A pinch inwards made the fitted page smaller")

        reader.pinch(withScale: 2.5, velocity: 2)
        XCTAssertNotEqual(try middleOfThePage("enlarged"), fitted, "A pinch outwards did not enlarge the page")

        // Pinching the enlarged page back inwards is not checked here. XCTest's own inward
        // pinch is not taken as a pinch by an enlarged page on any simulator tried (iPad,
        // an open iPhone Duo, iPhone 17e): the page pans, or a word is selected, and the
        // page stays enlarged. A real two-finger pinch does stop at the fit; that was
        // tried by hand on an open iPhone Duo.
    }

    /// The contact sheet has smaller, usual-size and larger buttons. Larger stops at three
    /// pages across, or two in a view as narrow as an iPhone held upright, and the pages
    /// of a row fill it: the gaps between them are the same. Smaller ends with more on a row.
    func testThumbnailSizeButtonsGoFromSmallToTwoAcross() async throws {
        try await launchSheaf()
        await openGuide()
        addTeardownBlock { @MainActor in self.chooseAReadingLayoutIfTheContactSheetIsChosen() }
        await showContactSheet()
        let larger = app.buttons["Larger thumbnails"].firstMatch
        let smaller = app.buttons["Smaller thumbnails"].firstMatch
        let usual = app.buttons["Usual thumbnail size"].firstMatch
        await waitUntil("the thumbnail-size buttons are in the reader's controls") {
            larger.exists && larger.isHittable && smaller.exists && usual.exists
        }
        let width = app.windows.firstMatch.frame.width

        await waitUntil("Larger stops being offered", timeout: 60) {
            if larger.isEnabled { larger.tap(); return false }
            return true
        }
        // An iPad's reader is narrower than its window while the sidebar shows beside it.
        let fewest = width < 600 ? [2] : width >= 1000 ? [3] : [2, 3]
        var largest: [CGRect] = []
        await waitUntil("the largest pages fill each row, \(fewest) across") {
            let rows = self.contactSheetRows()
            guard let most = rows.map(\.count).max(), fewest.contains(most),
                  let row = rows.first(where: { $0.count == most }) else { return false }
            largest = row
            return true
        }
        let gaps = zip(largest, largest.dropFirst()).map { $1.minX - $0.maxX }
        XCTAssertTrue(gaps.allSatisfy { abs($0 - 24) <= 3 && abs($0 - gaps[0]) <= 1 }, "The gaps between the largest pages are \(gaps), not 24 points each")
        XCTAssertTrue(largest.allSatisfy { abs($0.width - largest[0].width) <= 1 }, "The largest pages differ in width")
        // On an iPhone the grid is the whole width of the window.
        if width < 600, let first = largest.first, let last = largest.last {
            XCTAssertEqual(first.minX, width - last.maxX, accuracy: 2, "The blank space at the two sides differs")
        }
        let twoAcross = XCTAttachment(screenshot: window.screenshot())
        twoAcross.name = "largest thumbnails"; twoAcross.lifetime = .keepAlways
        add(twoAcross)
        await waitUntil("Smaller stops being offered", timeout: 60) {
            if smaller.isEnabled { smaller.tap(); return false }
            return true
        }
        await waitUntil("more small pages share a row") { self.contactSheetRows().contains { $0.count > largest.count } }
        usual.tap()
    }

    /// The frames of the page thumbnails on screen, a row at a time.
    private func contactSheetRows() -> [[CGRect]] {
        let frames = (1...12).map { contactSheetPage($0) }.filter(\.exists).map(\.frame)
        return Dictionary(grouping: frames) { ($0.minY / 4).rounded() }.values.map { $0.sorted { $0.minX < $1.minX } }
    }

    private func contactSheetPage(_ page: Int) -> XCUIElement {
        app.buttons["reader.contact.page.\(page)"].firstMatch
    }

    private func showContactSheet(file: StaticString = #filePath, line: UInt = #line) async {
        let contactSheet = app.segmentedControls["reader.layout"].buttons["Contact sheet"].firstMatch
        await tap(contactSheet, "the Contact sheet choice", file: file, line: line)
        await waitUntil("the contact sheet is the layout chosen", file: file, line: line) { contactSheet.isSelected }
    }

    /// For the end of a check that stopped while the contact sheet was showing. Asserts
    /// nothing, and does nothing unless a reader is in front with the contact sheet chosen.
    private func chooseAReadingLayoutIfTheContactSheetIsChosen() {
        guard app.state == .runningForeground else { return }
        let grid = app.segmentedControls["reader.layout"].buttons["Contact sheet"].firstMatch
        guard grid.waitForExistence(timeout: 5), grid.isSelected else { return }
        let onePage = app.segmentedControls["reader.layout"].buttons["1-up"].firstMatch
        guard onePage.exists, onePage.isHittable else { return }
        onePage.tap()
    }

    /// Waits until the reader counts the guide's 12 pages again, lets it settle as
    /// `waitForPageAndRequireItStays` does, and returns what the page indicator says.
    private func pageOnceTheGuideHasItsPagesAgain(file: StaticString = #filePath, line: UInt = #line) async -> String {
        let indicator = pageIndicator
        await waitUntil("the reader counts the guide's 12 pages again", file: file, line: line) {
            indicator.exists && indicator.label.hasSuffix(" of 12")
        }
        try? await Task.sleep(for: .seconds(1))
        return indicator.label
    }

    /// Chooses Continuous in the reader's layout menu, so a check does not depend on the
    /// layout an earlier run left chosen.
    private func chooseContinuousLayout(file: StaticString = #filePath, line: UInt = #line) async {
        let continuous = app.segmentedControls["reader.layout"].buttons["Continuous"].firstMatch
        await tap(continuous, "the Continuous choice", file: file, line: line)
        await waitUntil("Continuous is the layout chosen", file: file, line: line) { continuous.isSelected }
    }

    /// Waits for the page indicator to read `label`, then requires that it still does a
    /// moment later: a reader that starts at its page and then falls back to page 1 fails.
    private func waitForPageAndRequireItStays(_ label: String, file: StaticString = #filePath, line: UInt = #line) async {
        await waitForPage(label, file: file, line: line)
        try? await Task.sleep(for: .seconds(1))
        XCTAssertEqual(pageIndicator.label, label, "The reader did not stay on page \(label)", file: file, line: line)
    }
}
