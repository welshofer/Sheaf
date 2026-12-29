import XCTest
import UIKit

/// What a person can do with a PDF from its row, and with the library from Settings.
/// Each check uses the synthetic fixture only; its folder is the fixture's own.
@MainActor final class SheafFileActionTests: SheafUITestCase {
    /// Settings has its own button in the library, not only an item inside another menu.
    func testSettingsHasItsOwnButton() async throws {
        try await launchSheaf()
        await tap(app.buttons["library.settings"].firstMatch, "the Settings button")
        let startOver = app.buttons["sheaf-start-over"].firstMatch
        await waitUntil("Settings shows Start Over") { startOver.exists }
        await tap(app.buttons["Done"].firstMatch, "Done in Settings")
        let library = libraryBranch
        await waitUntil("the library is shown again") { library.exists && library.isHittable }
    }

    /// A PDF listed under a collection shows the PDF's own menu. It once showed the
    /// collection's menu instead, so the file actions could not be reached there.
    func testPDFInACollectionShowsItsOwnMenu() async throws {
        try await launchSheaf()
        let branch = collectionBranches(named: "Smoke Reading List").firstMatch
        await chooseBranch(branch, "the Smoke Reading List branch")
        let row = documentRow(Self.guideFilename)
        await waitUntil("the collection lists the guide") { row.exists && row.isHittable }
        row.press(forDuration: 1.2)
        let rename = app.buttons["Rename File…"].firstMatch
        await waitUntil("the PDF's menu offers Rename File") { rename.exists }
        XCTAssertTrue(app.buttons["Hide in Sheaf (file stays in your folder)"].firstMatch.exists,
                      "The PDF's menu should offer Hide and say the file stays")
        XCTAssertTrue(app.buttons["Edit title, notes, tags, and collections"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Delete"].firstMatch.exists, "A PDF's menu must not offer to delete the collection")
        XCTAssertFalse(app.buttons["Hide this collection"].firstMatch.exists, "A PDF's menu must not be its branch's menu")
        // Dismiss the menu without choosing.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.02)).tap()
    }

    /// Rename File renames the file in the fixture folder; the row follows the new name
    /// because the title was the file's name. The name is put back afterwards.
    func testRenameFileRenamesTheRow() async throws {
        try await launchSheaf()
        let original = "Garden Notes.pdf", renamed = "Allotment Notes.pdf"
        await chooseBranch(libraryBranch, "the Library branch")
        // An earlier run that stopped half-way may have left the new name behind.
        let from = documentRow(renamed).exists ? renamed : original
        let to = from == original ? renamed : original
        try await rename(from, to: String(to.dropLast(4)))
        let row = documentRow(to)
        await waitUntil("the row is listed under its new file name \(to)") { row.exists }
        XCTAssertFalse(documentRow(from).exists, "The old name should no longer be listed")
        if to == renamed {
            try await rename(renamed, to: "Garden Notes")
            let back = documentRow(original)
            await waitUntil("the row has its first name again") { back.exists }
        }
    }

    private func rename(_ filename: String, to name: String) async throws {
        let row = documentRow(filename)
        await waitUntil("\(filename) is listed") { row.exists && row.isHittable }
        row.press(forDuration: 1.2)
        await tap(app.buttons["Rename File…"].firstMatch, "Rename File in the PDF's menu")
        let field = app.alerts.textFields.firstMatch
        await waitUntil("the rename field appears") { field.exists }
        field.tap()
        if let existing = field.value as? String, !existing.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count + 2))
        }
        field.typeText(name)
        // A tap while the keyboard is still rising can miss the button, so tap until the alert goes.
        let confirm = app.alerts.buttons["Rename"].firstMatch
        await tap(confirm, "Rename in the alert")
        await waitUntil("the rename alert closes") {
            if confirm.exists && confirm.isHittable { confirm.tap() }
            return !app.alerts.firstMatch.exists
        }
    }

    /// Start Over forgets the collection and what was written, then lists the folder again.
    /// The fixture rebuilds its collection and notes at the next launch.
    func testStartOverForgetsAndListsTheFolderAgain() async throws {
        try await launchSheaf()
        XCTAssertGreaterThan(collectionBranches(named: "Smoke Reading List").count, 0, "The fixture's collection should be listed first")
        await tap(app.buttons["library.settings"].firstMatch, "the Settings button")
        let startOver = app.buttons["sheaf-start-over"].firstMatch
        await waitUntil("Settings shows Start Over") { startOver.exists }
        // The button is under the folder's rows; bring it into view.
        if !startOver.isHittable { window.swipeUp() }
        await tap(startOver, "Start Over")
        await tap(app.buttons["Forget Everything and Scan Again"].firstMatch, "the confirmation")
        await tap(app.buttons["Done"].firstMatch, "Done in Settings")
        let library = libraryBranch
        await waitUntil("the folder is listed again with \(Self.fixtureDocumentCount) PDFs", timeout: Self.launchTimeout) {
            library.exists && (library.value as? String)?.hasPrefix("\(Self.fixtureDocumentCount) PDFs, ") == true
        }
        await waitUntil("the collection is gone") { collectionBranches(named: "Smoke Reading List").count == 0 }
    }

    /// With no PDF open, iPad shows the library as covers, and a cover opens its PDF.
    func testCoversOpenAPDFOnIPad() async throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("The cover grid is beside the sidebar, which only iPad shows before a PDF is chosen.")
        }
        try await launchSheaf()
        let cover = app.buttons["covers.document." + Self.guideFilename].firstMatch
        await tap(cover, "the guide's cover")
        let indicator = pageIndicator
        await waitUntil("the reader opens at the first page") { indicator.exists && indicator.label == "1 of 12" }
    }

    func testPinchingLibraryAndCollectionCoversOnIPad() async throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("This check opens the collection overview from the iPad sidebar.")
        }
        try await launchSheaf(extraArguments: ["--sheaf-cover-grid-fixture", "-sheafOverviewLayout", "covers"],
                              expectedDocumentCount: 21)
        let collection = collectionBranches(named: "Smoke Reading List").firstMatch
        let grid = app.descendants(matching: .any).matching(identifier: "covers.grid").firstMatch
        let first = app.buttons["covers.document.Cover 01.pdf"].firstMatch
        func openOverview(_ branch: XCUIElement, _ title: String) async {
            await tap(branch, title)
            await waitUntil("the \(title) cover grid fills the detail pane") {
                grid.exists && grid.isHittable && !(self.libraryBranch.exists && self.libraryBranch.isHittable)
            }
        }

        XCTAssertTrue((collection.value as? String)?.hasPrefix("13 PDFs,") == true)
        await openOverview(collection, "collection")
        // Begin with both fingers on one cover; the Library check below spans several.
        let collectionCover = try XCTUnwrap(try coverRow(in: grid).interiorCover)
        collectionCover.pinch(withScale: 0.4, velocity: -2)
        let small = try coverRow(in: grid)
        grid.pinch(withScale: 2.8, velocity: 2)
        grid.pinch(withScale: 2.8, velocity: 2)
        let large = try coverRow(in: grid)
        XCTAssertEqual(large.columns, 3)
        XCTAssertLessThan(large.columns, small.columns)
        XCTAssertGreaterThan(large.width, small.width + 20)

        for _ in 0..<4 where !first.isHittable { grid.swipeDown() }
        let beforeScroll = first.frame.minY
        grid.swipeUp()
        XCTAssertTrue(!first.isHittable || first.frame.minY < beforeScroll - 40, "One finger did not scroll the enlarged covers")
        for _ in 0..<4 where !first.isHittable { grid.swipeDown() }
        first.press(forDuration: 1.2)
        let remove = app.buttons["Remove from “Smoke Reading List”"].firstMatch
        await waitUntil("the cover's collection menu is shown") { remove.exists }
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.8)).tap()
        await waitUntil("the menu closes") { !remove.exists }
        await tap(first, "Cover 01")
        await waitForPage("1 of 1")
        await returnToLibrary()
        await openOverview(collection, "collection")
        XCTAssertEqual(try coverRow(in: grid).width, large.width, accuracy: 1,
                       "Returning from the PDF changed the cover size")

        await showSidebar()
        await openOverview(libraryBranch, "Library")
        let returned = try coverRow(in: grid)
        XCTAssertEqual(returned.columns, large.columns)
        // Start on separate covers. Releasing the pinch must leave the Library open.
        grid.pinch(withScale: 0.4, velocity: -2)
        let library = try coverRow(in: grid)
        XCTAssertGreaterThan(library.columns, large.columns)
        XCTAssertLessThan(library.width, large.width - 20)
    }

    /// Inspect all the cover frames from one accessibility snapshot. A pinch may move
    /// the first PDF off screen, so use the fullest visible row.
    private func coverRow(in grid: XCUIElement) throws -> (columns: Int, width: CGFloat, interiorCover: XCUIElement?) {
        let snapshot = try grid.snapshot()
        let bounds = snapshot.frame
        func covers(_ item: any XCUIElementSnapshot) -> [any XCUIElementSnapshot] {
            if item.elementType == .button, item.identifier.hasPrefix("covers.document.") {
                return item.frame.intersects(bounds) ? [item] : []
            }
            return item.children.flatMap(covers)
        }
        let visible = covers(snapshot)
        let rows = Dictionary(grouping: visible.map(\.frame)) { Int($0.minY.rounded()) }
        let row = try XCTUnwrap(rows.values.max { $0.count < $1.count })
        let left = try XCTUnwrap(row.min { $0.minX < $1.minX })
        let right = try XCTUnwrap(row.max { $0.maxX < $1.maxX })
        XCTAssertEqual(left.minX, bounds.minX + 24, accuracy: 2)
        XCTAssertEqual(right.maxX, bounds.maxX - 24, accuracy: 2)
        let interior = visible.first { bounds.insetBy(dx: 8, dy: 80).contains($0.frame) }
        return (row.count, left.width, interior.map { app.buttons[$0.identifier].firstMatch })
    }

    /// On iPad, choosing a collection shows that collection's PDFs beside the sidebar,
    /// and the switch above them shows them as covers or as a list.
    func testChoosingACollectionShowsItsPDFsAsCoversOrAListOnIPad() async throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("A collection's PDFs are shown beside the sidebar, which only iPad has.")
        }
        try await launchSheaf()
        let covers = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'covers.document.'"))
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'overview.document.'"))
        let layout = app.segmentedControls["overview.layout"].firstMatch
        await waitUntil("the covers-or-list switch is shown") { layout.exists }
        // The choice is kept between launches.
        if covers.count == 0 { layout.buttons.element(boundBy: 0).tap() }
        await waitUntil("the library's covers are shown") { covers.count == Self.fixtureDocumentCount }
        await chooseBranch(collectionBranches(named: "Smoke Reading List").firstMatch, "the Smoke Reading List branch")
        await waitUntil("only the collection's covers are shown") { covers.count > 0 && covers.count < Self.fixtureDocumentCount }
        layout.buttons.element(boundBy: 1).tap()
        await waitUntil("the collection is shown as a list") { rows.count > 0 && covers.count == 0 }
        layout.buttons.element(boundBy: 0).tap()
        await waitUntil("the collection is shown as covers again") { covers.count > 0 && rows.count == 0 }
    }
}
