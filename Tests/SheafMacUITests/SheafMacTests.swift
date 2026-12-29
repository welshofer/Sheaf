import XCTest

/// Interface checks of the Mac app, in a Debug build opened with `--sheaf-smoke-fixture`.
/// The app then uses its synthetic library in an isolated folder and preferences
/// suite: no real library, folder, or document is touched.
@MainActor final class SheafMacTests: XCTestCase {
    private var app: XCUIApplication!
    private static let launchTimeout: TimeInterval = 90
    private static let workTimeout: TimeInterval = 30

    override func setUp() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        // AppKit reads "-key value" pairs from the arguments and takes a stray word for a file to
        // open, which stops the first window from opening. So the pair comes first and the flag last.
        // Even an interrupted Hide, rename or Start Over must leave the next
        // check with its own unchanged library, files and preferences.
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-SheafPassageFixture", UUID().uuidString,
                               "--sheaf-smoke-fixture"]
        app.launch()
        self.app = app
        let library = branch("library")
        await waitUntil("the library tree appears", timeout: Self.launchTimeout) { library.exists }
    }

    private func branch(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "library.branch." + id).firstMatch
    }

    private func collectionBranch(named name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'library.branch.collection-' AND label == %@", name)).firstMatch
    }

    private func row(_ filename: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "library.document." + filename).firstMatch
    }

    /// An item in the menu bar's menus.
    private func menuItem(_ title: String) -> XCUIElement { app.menuBars.menuItems[title].firstMatch }

    /// An item in the context menu that is open over the window. The menu bar has items of
    /// the same names, in File and Edit, so those are counted out.
    private func contextItem(_ title: String) -> XCUIElement {
        app.windows.firstMatch.menuItems[title].firstMatch
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = SheafMacTests.workTimeout,
                           file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        if condition() { return }
        // Said first: a screen that cannot be captured ends the test at the screenshot below.
        print("SHEAF-TIMEOUT waiting until \(description)")
        if !Self.skipsScreenshots {
            let shot = XCTAttachment(screenshot: app.windows.firstMatch.exists ? app.windows.firstMatch.screenshot() : app.screenshot())
            shot.name = "timeout"; shot.lifetime = .keepAlways
            add(shot)
        }
        // The app's menu bar can include recent documents. Keep both forms
        // of failure evidence limited to the fixture windows.
        let windows = app.windows.allElementsBoundByIndex.map(\.debugDescription).joined(separator: "\n")
        let tree = XCTAttachment(string: windows)
        tree.name = "accessibility tree"; tree.lifetime = .keepAlways
        add(tree)
        print("SHEAF-TREE-BEGIN\n" + windows + "\nSHEAF-TREE-END")
        XCTFail("Timed out after \(Int(timeout)) s waiting until \(description)", file: file, line: line)
    }

    private func expand(_ branch: XCUIElement, until row: XCUIElement, _ what: String) async {
        await waitUntil("\(what) can be clicked") { branch.exists && branch.isHittable }
        if !row.exists { branch.click() }
        await waitUntil("\(what) lists its PDFs") { row.exists && row.isHittable }
    }

    /// A screen that cannot be captured (locked, or asleep) fails a test at its screenshot.
    /// Running with TEST_RUNNER_SHEAF_SKIP_SCREENSHOTS=1 checks behaviour without pictures.
    private static let skipsScreenshots = ProcessInfo.processInfo.environment["SHEAF_SKIP_SCREENSHOTS"] != nil

    private func keepScreenshot(_ name: String) {
        guard !Self.skipsScreenshots else { return }
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.name = name; shot.lifetime = .keepAlways
        add(shot)
    }

    func testDownloadLosingFolderAccessCanRetry() async throws {
        app.terminate()
        app.launchArguments.append("--sheaf-smoke-download-loss")
        app.launch()
        let guide = row("Reader Smoke Guide.pdf")
        await expand(branch("library"), until: guide, "Library")
        guide.click()
        let window = app.windows.firstMatch
        let repair = window.buttons["reader.reconnectFolder"].firstMatch
        await waitUntil("a failed download offers recovery") { repair.isHittable }
        window.buttons["Try again"].firstMatch.click()
        await waitUntil("the PDF opens after retry") { self.showsPage("Page 1 of 12") }
    }

    func testLostAccessOffersReconnectionInTheReader() async throws {
        app.terminate()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "--sheaf-smoke-fixture", "--sheaf-smoke-lost-access"]
        app.launch()
        let window = app.windows.firstMatch
        let reconnect = window.buttons["library.reconnectFolder"].firstMatch
        await waitUntil("the library offers to reconnect the saved folder", timeout: Self.launchTimeout) { reconnect.exists }
        let guide = row("Reader Smoke Guide.pdf")
        await expand(branch("library"), until: guide, "Library")
        guide.click()
        let repair = window.buttons["reader.reconnectFolder"].firstMatch
        await waitUntil("the reader offers to renew access") { repair.exists && repair.isHittable }
        XCTAssertFalse(window.buttons["reader.error.quickLook"].firstMatch.exists)
        window.buttons["Try again"].firstMatch.click()
        await waitUntil("a retry still offers to reconnect") { repair.exists && repair.isHittable }
        keepScreenshot("Reconnect the saved folder")
    }

    func testMissingCoversHaveTheSameSpokenStatus() async throws {
        app.terminate()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-SheafMissingCovers", UUID().uuidString,
                               "-sheafOverviewLayout", "covers", "--sheaf-smoke-fixture"]
        app.launch()
        await showCovers()
        for name in ["Garden Notes.pdf", "Machine Learning Notes.pdf", "Reader Smoke Guide.pdf"] {
            let tile = app.descendants(matching: .any).matching(identifier: "covers.document." + name).firstMatch
            await waitUntil("the tile for \(name) appears") { tile.exists }
            XCTAssertEqual(tile.value as? String == "No longer in the folder", name != "Reader Smoke Guide.pdf")
        }
        keepScreenshot("Mac missing covers")
    }

    /// With no PDF open the window shows the library as covers, and the sidebar its branches.
    func testWindowShowsCoversAndTheLibraryTree() async throws {
        await showCovers()
        let cover = app.descendants(matching: .any).matching(identifier: "covers.document.Reader Smoke Guide.pdf").firstMatch
        await waitUntil("the guide has a cover") { cover.exists }
        keepScreenshot("covers")
    }

    func testSmartCollectionsHintWrapsInTheSidebar() async throws {
        let message = "No shared topics yet. Collections appear when several PDFs share a keyword."
        let hint = app.windows.firstMatch.staticTexts.matching(NSPredicate(format: "value == %@", message)).firstMatch
        await waitUntil("the Smart collections hint settles", timeout: Self.launchTimeout) { hint.exists }
        // Accessibility can expose the entire string even when the sidebar draws only one line.
        XCTAssertGreaterThan(hint.frame.height, 20, "The caption needs more than one line at sidebar width")
        keepScreenshot("smart collections status")
    }

    /// The toolbar's cover-size buttons change how large the covers are, for a Mac with no
    /// trackpad to pinch. The size is put back.
    func testCoverSizeButtonsChangeTheCovers() async throws {
        await showCovers()
        let cover = app.descendants(matching: .any).matching(identifier: "covers.document.Reader Smoke Guide.pdf").firstMatch
        await waitUntil("the guide has a cover") { cover.exists }
        let toolbar = app.windows.firstMatch.toolbars.firstMatch
        let larger = toolbar.buttons["overview.covers.larger"].firstMatch
        let smaller = toolbar.buttons["overview.covers.smaller"].firstMatch
        await waitUntil("the cover-size buttons are in the toolbar") { larger.exists && smaller.exists }
        // Start from a size that can go both ways.
        if !smaller.isEnabled { larger.click() }
        let before = cover.frame.width
        smaller.click()
        await waitUntil("Smaller covers makes the covers smaller") { cover.exists && cover.frame.width < before - 1 }
        larger.click()
        await waitUntil("Larger covers brings them back") { cover.exists && abs(cover.frame.width - before) <= 1 }
    }

    /// The View menu shows the library as a list or as covers and sorts it. Largest first
    /// makes each row of the list give its PDF's size. Both choices are put back.
    func testViewMenuListsAndSortsTheLibrary() async throws {
        await showCovers()
        let view = app.menuBars.menuBarItems["View"].firstMatch
        addTeardownBlock { @MainActor in
            view.click(); self.menuItem("Sort By").click(); self.menuItem("Newest first").click()
            view.click(); self.menuItem("As Covers").click()
        }
        view.click(); menuItem("As List").click()
        let row = app.descendants(matching: .any).matching(identifier: "overview.document.Reader Smoke Guide.pdf").firstMatch
        await waitUntil("View > As List shows the library as a list") { row.exists }
        func saysASize() -> Bool { row.label.contains("KB") || row.label.contains("bytes") || row.label.contains("MB") }
        XCTAssertFalse(saysASize(), "A list sorted newest first gives dates: \(row.label)")
        view.click(); menuItem("Sort By").click(); menuItem("Largest first").click()
        await waitUntil("Largest first makes the rows give sizes") { row.exists && saysASize() }
    }

    /// The covers-or-list choice is kept between launches, so a test that needs covers asks for them.
    private func showCovers() async {
        let grid = app.descendants(matching: .any).matching(identifier: "covers.grid").firstMatch
        let asCovers = app.windows.firstMatch.radioButtons["square.grid.2x2"].firstMatch
        await waitUntil("covers are shown, or can be asked for") {
            if grid.exists { return true }
            if asCovers.exists && asCovers.isHittable { asCovers.click() }
            return false
        }
    }

    private func covers() -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'covers.document.'"))
    }

    /// Choosing a collection shows that collection's PDFs as covers; the switch in the
    /// toolbar shows them as a list instead; and choosing Library closes the open PDF
    /// and shows the whole library again.
    func testChoosingACollectionShowsItsPDFsAsCoversOrAList() async throws {
        await showCovers()
        let guideCover = app.descendants(matching: .any).matching(identifier: "covers.document.Reader Smoke Guide.pdf").firstMatch
        await waitUntil("the library's covers appear") { guideCover.exists }
        let all = covers().count
        let collection = collectionBranch(named: "Smoke Reading List")
        await waitUntil("the collection can be clicked") { collection.exists && collection.isHittable }
        collection.click()
        await waitUntil("only the collection's covers are shown") { guideCover.exists && self.covers().count < all && self.covers().count > 0 }
        keepScreenshot("collection covers")

        let asList = app.windows.firstMatch.radioButtons["list.bullet"].firstMatch
        await waitUntil("the covers-or-list switch is in the toolbar") { asList.exists && asList.isHittable }
        asList.click()
        let listed = app.descendants(matching: .any).matching(identifier: "overview.document.Reader Smoke Guide.pdf").firstMatch
        await waitUntil("the collection is shown as a list") { listed.exists && !guideCover.exists }
        keepScreenshot("collection list")

        listed.click()
        await waitUntil("the PDF opens from the list") { !listed.exists }
        branch("library").click()
        await waitUntil("choosing Library closes the PDF and lists the library") {
            self.app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'overview.document.'")).count == all
        }
        await showCovers()
        await waitUntil("the library is shown as covers again") { self.covers().count == all }
    }

    /// Page one is also visible in Continuous, where Zoom Out can go below
    /// the fit. Wait for the PDF to load, then verify the layout itself.
    private func showSinglePage(in layout: XCUIElement, file: StaticString = #filePath, line: UInt = #line) async {
        let page = app.windows.firstMatch.staticTexts.matching(NSPredicate(format: "value == '1 of 12'")).firstMatch
        let single = layout.radioButtons["1-up"].firstMatch
        await waitUntil("the guide loads and offers 1-up", file: file, line: line) {
            page.exists && single.exists && single.isEnabled && single.isHittable
        }
        if (layout.value as? String) != "1-up" { single.click() }
        await waitUntil("the toolbar confirms 1-up", file: file, line: line) { (layout.value as? String) == "1-up" }
    }

    private func pageTile(_ page: Int) -> XCUIElement {
        app.windows.firstMatch.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Page \(page)")).firstMatch
    }

    /// In the page-thumbnail layout the toolbar has smaller, usual-size and larger buttons.
    /// Larger stops at three pages across, filling the row; the usual size puts more on a row.
    func testThumbnailSizeButtonsGoFromUsualToThreeAcross() async throws {
        let guide = row("Reader Smoke Guide.pdf")
        await expand(branch("library"), until: guide, "the Library branch")
        guide.click()
        let layout = app.windows.firstMatch.radioGroups["reader.layout"].firstMatch
        let toolbar = app.windows.firstMatch.toolbars.firstMatch
        let larger = toolbar.buttons["reader.thumbnails.larger"].firstMatch
        let usual = toolbar.buttons["reader.thumbnails.usual"].firstMatch
        let smaller = toolbar.buttons["reader.thumbnails.smaller"].firstMatch
        await showSinglePage(in: layout)
        await waitUntil("a single page has no thumbnail-size buttons") { !larger.exists }
        // The layout is kept between launches; the other tests expect a single page.
        addTeardownBlock { @MainActor in
            if layout.exists { layout.radioButtons["1-up"].firstMatch.click() }
        }
        layout.radioButtons["Contact sheet"].firstMatch.click()
        await waitUntil("the thumbnail-size buttons appear in the toolbar") { larger.exists && usual.exists && smaller.exists }
        let first = pageTile(1), second = pageTile(2), third = pageTile(3)

        await waitUntil("Larger stops being offered", timeout: 60) {
            if larger.isEnabled { larger.click(); return false }
            return true
        }
        // At this size the second row can be below the window, so only the first row is looked at.
        let fourth = pageTile(4)
        await waitUntil("three pages fill a row, with the same gap between them") {
            guard first.exists, second.exists, third.exists else { return false }
            let a = first.frame, b = second.frame, c = third.frame
            return abs(a.minY - b.minY) < 2 && abs(a.minY - c.minY) < 2 && a.width > 150
                // A tile's frame is a point inside its 24-point share of the blank space.
                && abs((b.minX - a.maxX) - 24) <= 3 && abs((c.minX - b.maxX) - (b.minX - a.maxX)) <= 1
                && abs((self.app.windows.firstMatch.frame.maxX - c.maxX) - 24) <= 3
                && abs(a.width - b.width) <= 1 && abs(a.width - c.width) <= 1
                && (!fourth.exists || fourth.frame.minY > a.minY + 2)
        }
        keepScreenshot("thumbnails three across")

        usual.click()
        await waitUntil("more than three pages share a row at the usual size") {
            fourth.exists && abs(first.frame.minY - fourth.frame.minY) < 2 && first.frame.width < 200
        }
        XCTAssertFalse(usual.isEnabled, "The usual size is not offered while it is the size shown")
        let usualWidth = first.frame.width
        smaller.click()
        await waitUntil("Smaller makes the pages smaller") { first.exists && first.frame.width < usualWidth - 1 }
        usual.click()
        keepScreenshot("thumbnails usual")
    }

    /// Right-clicking a PDF listed under a collection shows the PDF's own menu, with the
    /// file actions, and never the collection's menu. This once showed only the branch's menu.
    func testRightClickOnAPDFInACollectionShowsThePDFMenu() async throws {
        let guide = row("Reader Smoke Guide.pdf")
        await expand(collectionBranch(named: "Smoke Reading List"), until: guide, "the Smoke Reading List branch")
        guide.rightClick()
        await waitUntil("the PDF's menu offers Show in Finder") { self.contextItem("Show in Finder").exists }
        // Read only: choosing it would start another app on this Mac.
        XCTAssertTrue(contextItem("Open in Default PDF App").exists && contextItem("Open in Default PDF App").isEnabled,
                      "The PDF's menu does not offer Open in Default PDF App")
        keepScreenshot("pdf-menu-in-collection")
        XCTAssertTrue(contextItem("Rename File…").exists, "The PDF's menu should offer Rename File")
        XCTAssertTrue(contextItem("Move to Trash…").exists, "The PDF's menu should offer Move to Trash")
        XCTAssertTrue(contextItem("Hide in Sheaf (file stays in your folder)").exists, "Hide should say the file stays")
        XCTAssertTrue(contextItem("Edit title, notes, tags, and collections").exists)
        XCTAssertFalse(contextItem("Delete").exists, "A PDF's menu must not offer to delete its collection")
        XCTAssertFalse(contextItem("Rename").exists, "A PDF's menu must not offer to rename its collection")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// The collection's own row still has the collection's menu.
    func testRightClickOnACollectionShowsTheCollectionMenu() async throws {
        let branch = collectionBranch(named: "Smoke Reading List")
        await waitUntil("the collection is listed") { branch.exists && branch.isHittable }
        branch.rightClick()
        await waitUntil("the collection's menu offers Rename") { self.contextItem("Rename").exists }
        XCTAssertFalse(contextItem("Show in Finder").exists, "A collection's menu is not a PDF's")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// True when the page whose printed text is `text` is on screen in the reader. The fixture
    /// prints "Page N of M" on every page, and the Mac reader has no page indicator of its own.
    private func showsPage(_ text: String) -> Bool {
        // PDFKit's page text does not answer the usual queries, so the page's place is read
        // from the window's own description: "StaticText, 0x…, {{x, y}, {w, h}}, value: Page 1 of 12".
        let window = app.windows.firstMatch
        let frame = window.frame
        let pattern = #"StaticText, [^\n]*?\{\{[-0-9.]+, ([-0-9.]+)\}, \{[-0-9.]+, [-0-9.]+\}\}, value: "# +
            NSRegularExpression.escapedPattern(for: text) + #"\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return false }
        let description = window.debugDescription
        guard let match = regex.firstMatch(in: description, range: NSRange(description.startIndex..., in: description)),
              let range = Range(match.range(at: 1), in: description), let y = Double(description[range]) else { return false }
        return y >= frame.minY && y < frame.maxY
    }

    /// Choosing a PDF opens it at its first page, and choosing another and coming back does too.
    func testChoosingAPDFOpensItsFirstPage() async throws {
        let guide = row("Reader Smoke Guide.pdf"), garden = row("Garden Notes.pdf")
        await expand(branch("library"), until: guide, "the Library branch")
        guide.click()
        await waitUntil("the reader shows the guide's first page") { self.showsPage("Page 1 of 12") }
        garden.click()
        await waitUntil("the reader shows Garden Notes") { self.showsPage("Page 1 of 1") }
        guide.click()
        await waitUntil("the guide opens at its first page again") { self.showsPage("Page 1 of 12") }
        XCTAssertFalse(showsPage("Page 3 of 12") && !showsPage("Page 1 of 12"))
        keepScreenshot("reader")
    }

    /// The PDF menu changes the layout, turns pages, and holds Separate Cover Page, which the
    /// Mac had no control for. Each is put back as it was found.
    func testPDFMenuChangesLayoutAndTurnsPages() async throws {
        let guide = row("Reader Smoke Guide.pdf")
        await expand(branch("library"), until: guide, "the Library branch")
        guide.click()
        let layout = app.windows.firstMatch.radioGroups["reader.layout"].firstMatch
        await showSinglePage(in: layout)
        await waitUntil("the reader shows the guide's first page") { self.showsPage("Page 1 of 12") }
        addTeardownBlock { @MainActor in
            if layout.exists { layout.radioButtons["1-up"].firstMatch.click() }
        }
        let pdfMenu = app.menuBars.menuBarItems["PDF"].firstMatch

        pdfMenu.click()
        XCTAssertFalse(menuItem("Previous Page").isEnabled, "There is no page before the first")
        menuItem("Next Page").click()
        await waitUntil("Next Page shows the second page") { self.showsPage("Page 2 of 12") }
        // The window names the PDF and the page being read.
        // The title and subtitle are texts of the window itself, named by their value.
        func titleText(_ value: String) -> XCUIElement {
            app.windows.firstMatch.staticTexts.matching(NSPredicate(format: "value == %@", value)).firstMatch
        }
        await waitUntil("the window says 2 of 12 under the PDF's title") {
            titleText("2 of 12").exists && titleText("Reader Smoke Guide").exists
        }
        pdfMenu.click(); menuItem("Last Page").click()
        await waitUntil("Last Page shows the last page") { self.showsPage("Page 12 of 12") }
        pdfMenu.click()
        XCTAssertFalse(menuItem("Next Page").isEnabled, "There is no page after the last")
        menuItem("First Page").click()
        await waitUntil("First Page shows the first page") { self.showsPage("Page 1 of 12") }

        pdfMenu.click(); menuItem("2-up").click()
        await waitUntil("the layout control shows 2-up") { (layout.value as? String) == "2-up" }
        // Neither the item's check mark nor which pages a spread holds can be read here, so
        // this checks only that the item is offered and can be chosen. It is chosen twice,
        // which leaves the setting as it was.
        let cover = menuItem("Separate Cover Page")
        pdfMenu.click()
        XCTAssertTrue(cover.exists && cover.isEnabled, "Separate Cover Page is offered while a PDF is open")
        cover.click()
        pdfMenu.click(); cover.click()
        // Target the window on the reader's display after the menu closes.
        app.windows.firstMatch.typeKey("1", modifierFlags: .command)
        await waitUntil("Command-1 returns to one page") { (layout.value as? String) == "1-up" }
    }

    /// Zoom In enlarges the page, which makes Zoom Out available; Zoom to Fit returns to the
    /// fit, where there is nothing smaller to go to.
    func testPDFMenuZoomsInAndBackToFit() async throws {
        let guide = row("Reader Smoke Guide.pdf")
        await expand(branch("library"), until: guide, "the Library branch")
        guide.click()
        let layout = app.windows.firstMatch.radioGroups["reader.layout"].firstMatch
        await showSinglePage(in: layout)
        await waitUntil("the reader shows the guide's first page") { self.showsPage("Page 1 of 12") }
        let pdfMenu = app.menuBars.menuBarItems["PDF"].firstMatch
        let zoomIn = menuItem("Zoom In"), zoomOut = menuItem("Zoom Out"), fit = menuItem("Zoom to Fit")

        pdfMenu.click()
        await waitUntil("Zoom In is offered at the fit and Zoom Out is not") { zoomIn.isEnabled && !zoomOut.isEnabled && !fit.isEnabled }
        zoomIn.click()
        pdfMenu.click()
        await waitUntil("an enlarged page offers Zoom Out and Zoom to Fit") { zoomOut.isEnabled && fit.isEnabled }
        fit.click()
        pdfMenu.click()
        await waitUntil("back at the fit, Zoom Out is not offered") { zoomIn.isEnabled && !zoomOut.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
    }

    /// Find Next and Find Previous step through the matches with the Find sheet closed.
    func testFindNextAndPreviousStepThroughMatchesWithoutTheSheet() async throws {
        let guide = row("Reader Smoke Guide.pdf")
        await expand(branch("library"), until: guide, "the Library branch")
        guide.click()
        let layout = app.windows.firstMatch.radioGroups["reader.layout"].firstMatch
        await showSinglePage(in: layout)
        await waitUntil("the reader shows the guide's first page") { self.showsPage("Page 1 of 12") }
        let pdfMenu = app.menuBars.menuBarItems["PDF"].firstMatch
        pdfMenu.click()
        XCTAssertFalse(menuItem("Find Next").isEnabled, "Find Next is offered before anything has been looked for")
        menuItem("Find in PDF…").click()
        // The sheet's one field, which opens with the cursor in it.
        let field = app.windows.firstMatch.sheets.firstMatch.textFields.firstMatch
        await waitUntil("Find accepts input") { field.exists && field.isEnabled && field.isHittable }
        // The fixture has "retrieval" once on each of its 12 pages.
        field.typeText("retrieval")
        let done = app.windows.firstMatch.sheets.firstMatch.buttons["Done"].firstMatch
        // A library opened a moment ago may not have read the PDF's text yet; Return asks again.
        let sheet = app.windows.firstMatch.sheets.firstMatch
        await waitUntil("Find has a match", timeout: 90) {
            if sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Match ' AND value ENDSWITH ' of 12'")).firstMatch.exists { return true }
            field.typeText("\n")
            return false
        }
        // The fixture has one match on each page, so match k is on page k. The retries may
        // have gone past the first.
        let place = sheet.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Match ' AND value ENDSWITH ' of 12'")).firstMatch
        let words = ((place.value as? String) ?? "").split(separator: " ")
        guard words.count == 4, let match = Int(words[1]), match < 12 else {
            return XCTFail("Find's place could not be read: \(String(describing: place.value))")
        }
        // The sheet's own Next and Previous step through the matches too.
        func says(_ number: Int) -> Bool {
            sheet.staticTexts.matching(NSPredicate(format: "value == %@", "Match \(number) of 12")).firstMatch.exists
        }
        sheet.buttons["find.next"].firstMatch.click()
        await waitUntil("Next in the sheet shows match \(match + 1)") { says(match + 1) }
        sheet.buttons["find.previous"].firstMatch.click()
        await waitUntil("Previous in the sheet returns to match \(match)") { says(match) }
        done.click()
        await waitUntil("Find closes") { !field.exists }

        pdfMenu.click(); menuItem("Find Next").click()
        await waitUntil("Find Next shows the match on page \(match + 1)") { self.showsPage("Page \(match + 1) of 12") }
        XCTAssertFalse(field.exists, "Find Next opened the Find sheet")
        pdfMenu.click(); menuItem("Find Previous").click()
        await waitUntil("Find Previous returns to the match on page \(match)") { self.showsPage("Page \(match) of 12") }
    }

    /// Page 7 has only an image. The text must come from Vision, and the
    /// reader's subtitle supplies the page number even without a text layer.
    func testShowPageTextOnScannedPage() async throws {
        app.terminate()
        // A scan needs a fresh guide with an image on page seven.
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "--sheaf-smoke-fixture", "--sheaf-smoke-scan"]
        app.launch()
        let library = branch("library")
        await waitUntil("the scanned fixture opens", timeout: Self.launchTimeout) { library.exists }
        let guide = row("Reader Smoke Guide.pdf")
        await expand(library, until: guide, "the Library branch")
        guide.click()
        let window = app.windows.firstMatch
        let layout = window.radioGroups["reader.layout"].firstMatch
        await showSinglePage(in: layout)
        await waitUntil("the guide opens at its first page") { self.showsPage("Page 1 of 12") }
        app.menuBars.menuBarItems["PDF"].firstMatch.click()
        menuItem("Find in PDF…").click()
        let sheet = window.sheets.firstMatch
        let field = sheet.textFields.firstMatch
        await waitUntil("Find accepts input") { field.exists && field.isEnabled && field.isHittable }
        field.typeText("orchard\n")
        func element(_ id: String) -> XCUIElement {
            sheet.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        let show = element("find.showPageText")
        await waitUntil("the scanned page has a match") { show.exists && show.isHittable }
        show.click()
        let body = element("find.pageText.body")
        func hasReferenceAndDate() -> Bool {
            guard body.exists, let text = body.value as? String else { return false }
            return text.localizedCaseInsensitiveContains("orchard") && text.contains("4826") && text.contains("2026")
        }
        await waitUntil("the extracted reference and date appear") { hasReferenceAndDate() }
        element("find.pageText.original").click()
        let preview = element("find.pageText.preview")
        let extracted = element("find.pageText.extracted")
        await waitUntil("the original page appears") { preview.exists && extracted.exists && extracted.isHittable }
        keepScreenshot("Scanned page comparison")
        extracted.click()
        await waitUntil("the extracted text is still available") { hasReferenceAndDate() && !preview.exists }
        element("find.pageText.back").click()
        let count = sheet.staticTexts.matching(NSPredicate(format: "value == 'Match 1 of 1'")).firstMatch
        await waitUntil("Find keeps the same query and match") {
            field.exists && field.value as? String == "orchard" && count.exists
        }
        sheet.buttons["Done"].firstMatch.click()
        let subtitle = window.staticTexts.matching(NSPredicate(format: "value == '7 of 12'")).firstMatch
        await waitUntil("the reader stays on page 7") { !sheet.exists && subtitle.exists }
    }

    func testReplacementBehindOverviewOpensAtFirstPage() async throws {
        let run = UUID().uuidString
        app.terminate()
        // AppKit consumes key/value pairs before the standalone fixture flag.
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "--sheaf-smoke-replacement", run,
                               "--sheaf-smoke-fixture"]
        app.launch()
        let library = branch("library"), guide = row("Reader Smoke Guide.pdf")
        await waitUntil("the isolated library opens") { library.exists }
        await expand(library, until: guide, "the Library branch")
        guide.click()
        await waitUntil("the two-page fixture opens") { self.showsPage("Page 1 of 2") }
        app.menuBars.menuBarItems["PDF"].firstMatch.click()
        menuItem("Next Page").click()
        await waitUntil("the second page opens") { self.showsPage("Page 2 of 2") }
        library.click()
        await expand(library, until: guide, "the unchanged guide")
        guide.click()
        await waitUntil("the same revision resumes") { self.showsPage("Page 2 of 2") }
        library.click()
        await expand(library, until: guide, "the Library before replacement")
        let signal = Notification.Name("SheafReplaceFixture-" + run)
        DistributedNotificationCenter.default().postNotificationName(signal, object: nil, userInfo: nil, deliverImmediately: true)
        let marker = row("Marker.pdf")
        await waitUntil("the scan has seen the new files") { marker.exists }
        guide.click()
        await waitUntil("the replacement opens at its first page") { self.showsPage("Page 1 of 2") }
    }

    func testRetryPageSearch() async throws {
        app.terminate()
        app.launchArguments.append("--sheaf-smoke-search-failure")
        app.launch()
        let search = app.windows.firstMatch.searchFields.firstMatch
        await waitUntil("the sidebar accepts a search") { search.isHittable }
        search.click()
        search.typeText("Reader")
        let retry = app.descendants(matching: .any).matching(identifier: "library.search.retry").firstMatch
        let guide = row("Reader Smoke Guide.pdf")
        await waitUntil("page warning accompanies a title match") { retry.isHittable && guide.exists }
        retry.click()
        await waitUntil("retry clears the warning and keeps the title") { !retry.exists && guide.exists }
    }

    /// The sidebar's search finds a word in a PDF's text and says the page it is on.
    func testLibrarySearchFindsAWordInAPDFsText() async throws {
        let search = app.windows.firstMatch.searchFields.firstMatch
        await waitUntil("the search field is in the window") { search.exists && search.isHittable }
        search.click()
        search.typeText("zucchini")
        let guide = row("Reader Smoke Guide.pdf")
        await waitUntil("search lists the guide matched on page 7", timeout: 60) {
            guide.exists && (guide.label.contains("page 7") || (guide.value as? String)?.contains("page 7") == true
                             || self.app.windows.firstMatch.staticTexts.matching(NSPredicate(format: "value CONTAINS 'page 7'")).firstMatch.exists)
        }
    }

    /// Typing # and the start of a tag offers the tag, and choosing it completes the filter.
    func testTypingAHashOffersTheLibrarysTags() async throws {
        let search = app.windows.firstMatch.searchFields.firstMatch
        await waitUntil("the search field is in the window") { search.exists && search.isHittable }
        search.click()
        search.typeText("#rea")
        let suggestion = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ OR value == %@ OR title == %@", "#reading", "#reading", "#reading")).firstMatch
        await waitUntil("the suggestion #reading is offered") { suggestion.exists }
        suggestion.click()
        await waitUntil("the search field holds the completed filter") { (search.value as? String) == "#reading " }
        let guide = row("Reader Smoke Guide.pdf")
        await waitUntil("the search lists the guide, which has that tag") { guide.exists }
    }

    /// With the reader clicked, Space, Shift-Space, Home and End turn its pages.
    func testSpaceHomeAndEndTurnPagesInTheReader() async throws {
        let guide = row("Reader Smoke Guide.pdf")
        await expand(branch("library"), until: guide, "the Library branch")
        guide.click()
        let layout = app.windows.firstMatch.radioGroups["reader.layout"].firstMatch
        await showSinglePage(in: layout)
        await waitUntil("the reader shows the guide's first page") { self.showsPage("Page 1 of 12") }
        // A click on the page gives the reader the keyboard.
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6)).click()
        app.typeKey(" ", modifierFlags: [])
        await waitUntil("Space shows page 2") { self.showsPage("Page 2 of 12") }
        app.typeKey(.end, modifierFlags: [])
        await waitUntil("End shows the last page") { self.showsPage("Page 12 of 12") }
        app.typeKey(.home, modifierFlags: [])
        await waitUntil("Home shows the first page") { self.showsPage("Page 1 of 12") }
        app.typeKey(" ", modifierFlags: [])
        await waitUntil("Space shows page 2 again") { self.showsPage("Page 2 of 12") }
        app.typeKey(" ", modifierFlags: .shift)
        await waitUntil("Shift-Space returns to page 1") { self.showsPage("Page 1 of 12") }
    }

    /// File > Add PDFs opens the system's open panel. Nothing is added: it is cancelled.
    func testFileMenuOffersAddPDFs() async throws {
        app.menuBars.menuBarItems["File"].firstMatch.click()
        let item = menuItem("Add PDFs…")
        await waitUntil("File has Add PDFs") { item.exists && item.isEnabled }
        item.click()
        let cancel = app.buttons["Cancel"].firstMatch
        await waitUntil("the open panel appears") { cancel.exists }
        cancel.click()
        await waitUntil("the open panel closes") { !cancel.exists }
    }

    /// File > Print opens the print panel over the window. Nothing is printed: it is cancelled.
    func testFileMenuPrintsTheOpenPDF() async throws {
        app.menuBars.menuBarItems["File"].firstMatch.click()
        XCTAssertFalse(menuItem("Print…").isEnabled, "Print is offered with no PDF open")
        app.typeKey(.escape, modifierFlags: [])
        let guide = row("Reader Smoke Guide.pdf")
        await expand(branch("library"), until: guide, "the Library branch")
        guide.click()
        await waitUntil("the reader shows the guide") { self.app.windows.firstMatch.radioGroups["reader.layout"].firstMatch.exists }
        app.menuBars.menuBarItems["File"].firstMatch.click()
        let item = menuItem("Print…")
        await waitUntil("File offers Print for the open PDF") { item.exists && item.isEnabled }
        item.click()
        let sheet = app.windows.firstMatch.sheets.firstMatch
        let cancel = sheet.buttons["Cancel"].firstMatch
        await waitUntil("the print panel appears") { sheet.exists && cancel.exists }
        cancel.click()
        await waitUntil("the print panel closes") { !sheet.exists }
    }

    /// File > New Collection opens the sheet that names one. Nothing is made: it is cancelled.
    func testFileMenuOffersNewCollection() async throws {
        app.menuBars.menuBarItems["File"].firstMatch.click()
        let item = menuItem("New Collection…")
        await waitUntil("File has New Collection") { item.exists && item.isEnabled }
        item.click()
        let name = app.textFields["collection.name"].firstMatch
        await waitUntil("the naming sheet appears") { name.exists }
        app.typeKey(.escape, modifierFlags: [])
        await waitUntil("Escape closes the sheet") { !name.exists }
    }

    func testFileMenuExplainsHideForSingleAndMultiplePDFs() async throws {
        let garden = row("Garden Notes.pdf"), guide = row("Reader Smoke Guide.pdf")
        await expand(branch("library"), until: guide, "the Library branch")
        garden.click()
        let file = app.menuBars.menuBarItems["File"].firstMatch
        file.click()
        XCTAssertTrue(menuItem("Hide in Sheaf (file stays in your folder)").isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        XCUIElement.perform(withKeyModifiers: .command) { guide.click() }
        file.click()
        let hide = menuItem("Hide 2 PDFs in Sheaf (files stay in your folder)")
        XCTAssertTrue(hide.isEnabled)
        hide.click()
        await waitUntil("Hide removes both rows from the library") { !garden.exists && !guide.exists }
        app.menuBars.menuBarItems["Edit"].firstMatch.click()
        let undo = editItem("Undo")
        XCTAssertTrue(undo.isEnabled)
        undo.click()
        await waitUntil("Undo restores both rows") { garden.exists && guide.exists }
    }

    /// The Edit menu's Undo or Redo item, as the window in front has it. On macOS 27 the item is
    /// titled "Undo" or "Redo" whatever there is to undo, where earlier versions add the action's name.
    private func editItem(_ action: String) -> XCUIElement {
        app.menuBars.menuItems.matching(NSPredicate(format: "title == %@ OR title BEGINSWITH %@", action, action + " ")).firstMatch
    }

    /// Each window has its own Undo. With a second window opened by File > New Window, a PDF
    /// hidden in the first window is undone and redone from the first window's Edit menu, and the
    /// second window's Edit menu has nothing to undo. Once the second window is closed, the first
    /// still undoes the PDF hidden in it, and one hidden after.
    func testUndoHideIsOfferedInTheWindowWhereThePDFWasHidden() async throws {
        // Each window lists the same library, so an element is looked for in one window.
        func element(_ id: String, in window: XCUIElement) -> XCUIElement {
            window.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        // The windows have no identifiers, so each is known by what it shows: the first has its
        // Library branch open and Garden Notes open beside it, and the second the library's covers.
        let first = app.windows.containing(.any, identifier: "library.document.Reader Smoke Guide.pdf").firstMatch
        let second = app.windows.containing(NSPredicate(
            format: "identifier == 'covers.grid' OR identifier BEGINSWITH 'overview.document.'")).firstMatch
        let garden = element("library.document.Garden Notes.pdf", in: first)
        await expand(branch("library"), until: garden, "the Library branch")
        garden.click()
        await waitUntil("Garden Notes opens in the reader") {
            self.app.windows.firstMatch.radioGroups["reader.layout"].firstMatch.exists
        }

        let file = app.menuBars.menuBarItems["File"].firstMatch, edit = app.menuBars.menuBarItems["Edit"].firstMatch
        file.click()
        menuItem("New Window").click()
        await waitUntil("File > New Window opens a second window with the library's covers") {
            self.app.windows.count == 2 && second.exists && first.exists
        }
        // The second window opens in front of the first and a little lower, so a click on the
        // strip of the first window's title bar above it brings the first to the front.
        first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 6)).click()
        await waitUntil("the first window comes to the front") { garden.isHittable }
        file.click()
        let hide = menuItem("Hide in Sheaf (file stays in your folder)")
        XCTAssertTrue(hide.isEnabled, "File does not offer Hide for the PDF open in the first window")
        hide.click()
        await waitUntil("the hidden PDF leaves the first window's Library") { !garden.exists }

        let undo = editItem("Undo"), redo = editItem("Redo")
        func describe(_ item: XCUIElement) -> String {
            item.exists ? "“\(item.title)”, \(item.isEnabled ? "enabled" : "not enabled")" : "no such item"
        }
        /// An item that can be chosen, named for the Hide where the menu names it at all.
        func offers(_ item: XCUIElement, _ action: String) -> Bool {
            item.exists && item.isEnabled && [action, action + " Hide in Sheaf (file stays in your folder)"].contains(item.title)
        }
        // With both windows open, the first window's Undo shows the PDF again and its Redo hides it again.
        edit.click()
        XCTAssertTrue(offers(undo, "Undo"), "The first window's Edit menu offers no Undo for the PDF hidden in it: " + describe(undo))
        undo.click()
        await waitUntil("Undo in the first window shows the PDF hidden there again") { garden.exists }
        edit.click()
        XCTAssertTrue(offers(redo, "Redo"), "The first window's Edit menu offers no Redo for the Hide undone in it: " + describe(redo))
        redo.click()
        await waitUntil("Redo in the first window hides the PDF again") { !garden.exists }

        // The first window now covers the second but for a strip along the second's bottom edge.
        second.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1)).withOffset(CGVector(dx: 0, dy: -6)).click()
        await waitUntil("the second window comes to the front") { element("library.branch.library", in: second).isHittable }
        edit.click()
        XCTAssertTrue(undo.exists && !undo.isEnabled,
                      "The second window's Edit menu offers Undo for the PDF hidden in the first: " + describe(undo))
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("w", modifierFlags: .command)
        await waitUntil("the second window closes") { !second.exists && first.exists }

        // The PDF hidden while both windows were open is still undone in the first.
        edit.click()
        XCTAssertTrue(offers(undo, "Undo"),
                      "Closing the second window took the first window's Undo for the PDF hidden in it: " + describe(undo))
        undo.click()
        await waitUntil("Undo shows the PDF in the first window's Library again") { garden.exists }

        // And so is one hidden after the second window closed.
        garden.rightClick()
        let hideInMenu = first.menuItems["Hide in Sheaf (file stays in your folder)"].firstMatch
        await waitUntil("the PDF's menu offers Hide") { hideInMenu.exists }
        hideInMenu.click()
        await waitUntil("the hidden PDF leaves the Library") { !garden.exists }
        edit.click()
        XCTAssertTrue(offers(undo, "Undo"),
                      "With the second window closed, the first window's Edit menu offers no Undo for the PDF hidden in it: " + describe(undo))
        undo.click()
        await waitUntil("Undo shows the PDF in the Library again") { garden.exists }
    }

    /// The File menu acts on the chosen PDF, and Rename File renames the row. The name is put back.
    func testFileMenuRenamesTheChosenPDF() async throws {
        let original = "Garden Notes.pdf", renamed = "Allotment Notes.pdf"
        let first = row(original), second = row(renamed)
        await expand(branch("library"), until: row("Reader Smoke Guide.pdf"), "the Library branch")
        // An earlier run that stopped half-way may have left the new name behind.
        let (from, to) = second.exists ? (second, first) : (first, second)
        let newName = second.exists ? "Garden Notes" : "Allotment Notes"
        from.click()
        app.menuBars.menuBarItems["File"].click()
        await waitUntil("File offers Rename File") { self.menuItem("Rename File…").exists && self.menuItem("Rename File…").isEnabled }
        XCTAssertTrue(menuItem("Show in Finder").isEnabled && menuItem("Move to Trash…").isEnabled,
                      "File should offer the file actions for the chosen PDF")
        menuItem("Rename File…").click()
        let field = app.textFields["File name"].firstMatch
        await waitUntil("the rename field appears") { field.exists }
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(newName)
        app.buttons["Rename"].firstMatch.click()
        await waitUntil("the row is listed under its new name") { to.exists }
        XCTAssertFalse(from.exists, "The old name should no longer be listed")
        // Undo puts the first name back.
        app.typeKey("z", modifierFlags: .command)
        await waitUntil("Undo renames the file back") { from.exists }
    }

    /// The File menu offers the file actions for the PDF open in the reader, whose file is
    /// `name` + ".pdf", and each acts on that PDF. Nothing is renamed or moved: Rename File and
    /// Move to Trash are cancelled, and the PDF Hide hides is shown again with Show in Sheaf Again.
    private func fileMenuActsOnTheOpenPDF(named name: String) async {
        let file = app.menuBars.menuBarItems["File"].firstMatch
        file.click()
        for title in ["Rename File…", "Show in Finder", "Open in Default PDF App",
                      "Hide in Sheaf (file stays in your folder)", "Move to Trash…"] {
            XCTAssertTrue(menuItem(title).isEnabled, "File does not offer \(title) for \(name), open in the reader")
        }
        // Rename File starts from this PDF's file name.
        menuItem("Rename File…").click()
        let field = app.textFields["File name"].firstMatch
        await waitUntil("Rename File asks for a new name") { field.exists }
        XCTAssertEqual(field.value as? String, name, "Rename File is not for \(name).pdf")
        app.buttons["Cancel"].firstMatch.click()
        await waitUntil("Cancel closes Rename File") { !field.exists }
        // Move to Trash asks about this PDF's file.
        file.click(); menuItem("Move to Trash…").click()
        let question = app.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@", "“\(name).pdf” leaves your folder")).firstMatch
        await waitUntil("Move to Trash asks about \(name).pdf") { question.exists }
        app.buttons["Cancel"].firstMatch.click()
        await waitUntil("Cancel closes the question") { !question.exists }
        // Hide hides this PDF, which the reader says, and Show in Sheaf Again shows it again.
        let hidden = app.windows.firstMatch.staticTexts.matching(NSPredicate(
            format: "value == %@", "Hidden in Sheaf. The file is still in your folder.")).firstMatch
        file.click(); menuItem("Hide in Sheaf (file stays in your folder)").click()
        await waitUntil("Hide hides \(name), open in the reader") { hidden.exists }
        file.click(); menuItem("Show in Sheaf Again").click()
        await waitUntil("Show in Sheaf Again shows \(name) again") { !hidden.exists }
    }

    /// A PDF opened from Continue Reading has no row chosen in the list, and neither has one that
    /// View > Collapse All leaves open. The File menu acts on the PDF in the reader all the same.
    func testFileMenuActsOnTheOpenPDFWhenNoRowIsChosen() async throws {
        let library = branch("library")
        let guide = row("Reader Smoke Guide.pdf")
        await expand(library, until: guide, "the Library branch")
        guide.click()
        let layout = app.windows.firstMatch.radioGroups["reader.layout"].firstMatch
        await showSinglePage(in: layout)
        await waitUntil("the reader shows the guide's first page") { self.showsPage("Page 1 of 12") }
        // A place past the first page puts the guide under Continue Reading.
        app.menuBars.menuBarItems["PDF"].firstMatch.click()
        menuItem("Next Page").click()
        let reading = branch("continueReading")
        await waitUntil("the guide's second page puts it under Continue Reading") { reading.exists && reading.isHittable }
        // Choosing Library closes the guide. Continue Reading opens it again and chooses no row.
        library.click()
        await waitUntil("choosing Library closes the guide") { !layout.exists }
        let place = app.descendants(matching: .any).matching(identifier: "reading.document.Reader Smoke Guide.pdf").firstMatch
        reading.click()
        await waitUntil("Continue Reading lists the guide") { place.exists && place.isHittable }
        place.click()
        await waitUntil("the guide opens from Continue Reading at its second page") {
            layout.exists && self.showsPage("Page 2 of 12")
        }
        await fileMenuActsOnTheOpenPDF(named: "Reader Smoke Guide")

        // Collapse All closes every branch and leaves the PDF open with its row no longer chosen.
        let garden = row("Garden Notes.pdf")
        await expand(library, until: garden, "the Library branch")
        garden.click()
        await waitUntil("Garden Notes opens in the reader") { layout.exists && self.showsPage("Page 1 of 1") }
        app.menuBars.menuBarItems["View"].firstMatch.click()
        menuItem("Collapse All").click()
        await waitUntil("Collapse All closes the Library branch") { !garden.exists }
        await fileMenuActsOnTheOpenPDF(named: "Garden Notes")
    }

    /// Command-Delete is Move to Trash… only while the library list has the keyboard. With a PDF
    /// row chosen, the key deletes the text typed in the search field, and in Find, as in any
    /// field. Back in the list it asks about the Trash. Nothing is moved: the question is
    /// cancelled, and the library is one of its own.
    func testCommandDeleteDeletesTextInFieldsAndAsksAboutTheTrashInTheList() async throws {
        let library = branch("library")
        let guide = row("Reader Smoke Guide.pdf")
        await expand(library, until: guide, "the Library branch")
        guide.click()
        let window = app.windows.firstMatch
        await waitUntil("the guide opens in the reader") { window.radioGroups["reader.layout"].firstMatch.exists }
        let question = app.staticTexts.matching(NSPredicate(format: "value == %@", "Move this PDF to the Trash?")).firstMatch

        let search = window.searchFields.firstMatch
        await waitUntil("the search field is in the window") { search.exists && search.isHittable }
        search.click()
        search.typeText("abc")
        await waitUntil("the search field holds abc") { (search.value as? String) == "abc" }
        app.typeKey(.delete, modifierFlags: .command)
        await waitUntil("Command-Delete empties the search field, or asks about the Trash") {
            question.exists || ((search.value as? String) ?? "").isEmpty
        }
        // A question that comes a moment later counts too.
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(question.exists, "Command-Delete in the search field asked to move the chosen PDF to the Trash")
        XCTAssertEqual((search.value as? String) ?? "", "", "Command-Delete did not delete the search field's text")

        // The same in Find, opened with the list's row just clicked.
        await waitUntil("the guide is listed again") { guide.exists && guide.isHittable }
        guide.click()
        app.menuBars.menuBarItems["PDF"].firstMatch.click()
        menuItem("Find in PDF…").click()
        let sheet = window.sheets.firstMatch
        let field = sheet.textFields.firstMatch
        await waitUntil("Find accepts input") { field.exists && field.isEnabled && field.isHittable }
        field.typeText("abc")
        await waitUntil("the Find field holds abc") { (field.value as? String) == "abc" }
        app.typeKey(.delete, modifierFlags: .command)
        await waitUntil("Command-Delete empties the Find field, or asks about the Trash") {
            question.exists || ((field.value as? String) ?? "").isEmpty
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(question.exists, "Command-Delete in Find asked to move the chosen PDF to the Trash")
        XCTAssertEqual((field.value as? String) ?? "", "", "Command-Delete did not delete the Find field's text")
        sheet.buttons["Done"].firstMatch.click()
        await waitUntil("Find closes") { !field.exists }
        // A question held back while Find was open would come now.
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(question.exists, "Command-Delete in Find asked, once Find closed, to move the chosen PDF to the Trash")

        // With the row clicked, the list has the keyboard, and Command-Delete asks about the guide.
        guide.click()
        app.typeKey(.delete, modifierFlags: .command)
        let message = app.staticTexts.matching(NSPredicate(
            format: "value BEGINSWITH %@", "“Reader Smoke Guide.pdf” leaves your folder")).firstMatch
        await waitUntil("Command-Delete in the list asks about moving the guide to the Trash") { question.exists && message.exists }
        app.buttons["Cancel"].firstMatch.click()
        await waitUntil("Cancel closes the question, and the guide stays") { !question.exists && guide.exists }
    }

    func testHeldShareNotice() async throws {
        app.terminate()
        app.launchArguments.append("--sheaf-smoke-held-share")
        app.launch()
        let library = branch("library")
        await waitUntil("the library opens") { library.exists }
        app.typeKey(",", modifierFlags: .command)
        let notice = app.descendants(matching: .any)["settings.heldShare"].firstMatch
        await waitUntil("Settings explains the held share") { notice.exists }
    }

    func testEveryScanIssueCanBeRead() async throws {
        app.terminate()
        app.launchArguments.append("--sheaf-smoke-scan-issues")
        app.launch()
        let library = branch("library")
        await waitUntil("the library opens") { library.exists }
        app.typeKey(",", modifierFlags: .command)
        let more = app.buttons["settings.moreIssues"].firstMatch
        for remaining in ["23", "3"] {
            await waitUntil("more issues are available") { more.exists && more.label.contains(remaining) }
            more.click()
        }
        let last = app.descendants(matching: .any)["settings.issue.42"].firstMatch
        await waitUntil("all issues are accessible") { last.exists && !more.exists }
    }

    /// Settings offers Start Over, which forgets the collection and lists the folder again.
    func testStartOverForgetsAndListsTheFolderAgain() async throws {
        let collection = collectionBranch(named: "Smoke Reading List")
        await waitUntil("the fixture's collection is listed") { collection.exists }
        app.typeKey(",", modifierFlags: .command)
        let startOver = app.buttons["sheaf-start-over"].firstMatch
        await waitUntil("Settings shows Start Over") { startOver.exists && startOver.isHittable }
        keepScreenshot("settings")
        startOver.click()
        let confirm = app.buttons["Forget Everything and Scan Again"].firstMatch
        await waitUntil("the confirmation appears") { confirm.exists && confirm.isHittable }
        confirm.click()
        await waitUntil("the collection is gone") { !collection.exists }
        let library = branch("library")
        await waitUntil("the folder is listed again", timeout: Self.launchTimeout) {
            (library.value as? String)?.hasPrefix("3 PDFs") == true || library.label.contains("3")
        }
    }
}
