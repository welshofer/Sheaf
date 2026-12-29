import XCTest

/// Shared base for interface checks of the shipping Sheaf app (`Sheaf iOS`).
///
/// Every launch passes `--sheaf-smoke-fixture`, so the Debug simulator build opens
/// its synthetic library (App/Testing/SheafSmokeFixture.swift) in an isolated
/// directory and preferences suite. No real library or document is ever used.
/// Reading the fixture takes several seconds, so the waits here are generous.
@MainActor class SheafUITestCase: XCTestCase {
    /// The fixture's twelve-page PDF; page 7 carries the marker word "zucchini".
    static let guideTitle = "Reader Smoke Guide"
    static let guideFilename = "Reader Smoke Guide.pdf"
    static let guideNotes = "Synthetic test notes. Check page navigation, layouts, search, and the return to the library."
    static let fixtureDocumentCount = 3

    /// First appearance of the library includes building the synthetic folder.
    static let launchTimeout: TimeInterval = 90
    /// Reading text, opening the reader, and searching all wait on background work.
    static let workTimeout: TimeInterval = 45

    private(set) var app: XCUIApplication!

    /// Every test starts upright. A simulator keeps the way it was last turned, by an earlier
    /// test that failed before turning it back or by another project's run, and on its side
    /// the controls these checks look for are off the screen. A test that wants the device
    /// on its side turns it after this.
    override func setUp() async throws {
        try await super.setUp()
        XCUIDevice.shared.orientation = .portrait
    }

    /// Launches Sheaf with its synthetic fixture and waits until the library tree
    /// shows every fixture PDF. `extraArguments` follow the fixture flag.
    /// Sheaf keeps no reading position between launches. `resetReadingPositions` clears
    /// the history the older Gather reader keeps, for this launch only (through the
    /// launch-argument defaults domain).
    ///
    /// The fixture exists only in the Debug simulator build. On a device the same
    /// launch would open the real library, so every check is skipped there.
    @discardableResult
    func launchSheaf(extraArguments: [String] = [], resetReadingPositions: Bool = true,
                     expectedDocumentCount: Int = SheafUITestCase.fixtureDocumentCount,
                     file: StaticString = #filePath, line: UInt = #line) async throws -> XCUIApplication {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Sheaf interface checks run only in a simulator, where the app opens its synthetic fixture.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        var arguments = ["--sheaf-smoke-fixture"]
        if resetReadingPositions { arguments += ["-pdfReadingHistory", "<>"] }
        app.launchArguments = arguments + extraArguments
        app.launch()
        self.app = app
        let library = libraryBranch
        await waitUntil("the library tree lists \(expectedDocumentCount) PDFs", timeout: Self.launchTimeout,
                        file: file, line: line) {
            library.exists && library.label == "Library"
                && (library.value as? String)?.hasPrefix("\(expectedDocumentCount) PDFs, ") == true
        }
        return app
        #endif
    }

    /// The app's window. Swipes, positions and screenshots start from it and never from `app`
    /// or the main screen: on an iPhone Duo the main screen is the outer one, which is dark
    /// while the phone is open, so an app-wide swipe or tap goes nowhere and a picture of
    /// the main screen is black.
    var window: XCUIElement { app.windows.firstMatch }

    /// The Library branch: one button labelled "Library" whose value gives its PDF count and state.
    var libraryBranch: XCUIElement { app.buttons["library.branch.library"].firstMatch }

    func documentRow(_ filename: String) -> XCUIElement {
        app.buttons["library.document." + filename].firstMatch
    }

    var pageIndicator: XCUIElement { app.staticTexts["reader.page.indicator"].firstMatch }

    /// Expands Library if needed and opens a fixture PDF, then waits for the reader.
    func openDocument(_ filename: String = SheafUITestCase.guideFilename,
                      file: StaticString = #filePath, line: UInt = #line) async {
        let row = documentRow(filename)
        if !row.exists { await chooseBranch(libraryBranch, "the Library branch", file: file, line: line) }
        await waitUntil("the library lists \(filename)", file: file, line: line) { row.exists }
        // On a small iPhone the search field floats over the foot of the list. With large
        // text, or the phone on its side, the row's middle is under it and a tap there goes
        // to the field. The list is moved up first, held at the end so it does not coast.
        let search = app.searchFields.firstMatch
        // Only then: on iPad the field is elsewhere, and a drag would move the PDF beside the list.
        if search.exists, search.frame.minY > row.frame.minY, row.frame.midY > search.frame.minY - 40 {
            let top = window.coordinate(withNormalizedOffset: .zero)
            let from = top.withOffset(CGVector(dx: row.frame.midX, dy: row.frame.minY - 20))
            let to = from.withOffset(CGVector(dx: 0, dy: -min(160, row.frame.minY - 120)))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        await tap(row, "the row for \(filename)", file: file, line: line)
        let indicator = pageIndicator
        await waitUntil("the reader shows a page indicator", timeout: Self.workTimeout, file: file, line: line) {
            indicator.exists && indicator.label.contains(" of ")
        }
    }

    /// Opens the fixture's twelve-page guide.
    func openGuide(file: StaticString = #filePath, line: UInt = #line) async {
        await openDocument(Self.guideFilename, file: file, line: line)
    }

    /// Waits for the page indicator to read exactly `label`, such as "7 of 12".
    func waitForPage(_ label: String, file: StaticString = #filePath, line: UInt = #line) async {
        let indicator = pageIndicator
        await waitUntil("the reader shows page \(label)", timeout: Self.workTimeout, file: file, line: line) {
            indicator.exists && indicator.label == label
        }
    }

    /// Returns from the reader to the library.
    func returnToLibrary(file: StaticString = #filePath, line: UInt = #line) async {
        await tap(app.buttons["reader.library.toggle"].firstMatch, "the Back to library control", file: file, line: line)
        let search = app.searchFields.firstMatch
        await waitUntil("the library search field appears", timeout: Self.workTimeout, file: file, line: line) {
            search.exists
        }
    }

    /// Opens the sidebar again where choosing something has closed it.
    func showSidebar(file: StaticString = #filePath, line: UInt = #line) async {
        let library = libraryBranch
        guard !(library.exists && library.isHittable) else { return }
        await tap(app.navigationBars.buttons["Show Sidebar"].firstMatch, "the button that shows the sidebar", file: file, line: line)
        await waitUntil("the sidebar is open", file: file, line: line) { library.exists && library.isHittable }
    }

    /// Chooses a branch in the sidebar and opens the sidebar again, for checks that go on in it.
    func chooseBranch(_ branch: XCUIElement, _ description: String,
                      file: StaticString = #filePath, line: UInt = #line) async {
        await tap(branch, description, file: file, line: line)
        try? await Task.sleep(for: .seconds(0.6))
        await showSidebar(file: file, line: line)
    }

    func collectionBranches(named name: String) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library.branch.collection-' AND label == %@", name))
    }

    /// Presses a collection's branch until its menu opens, then taps `item` there.
    func chooseFromMenu(ofCollection name: String, _ item: String,
                        file: StaticString = #filePath, line: UInt = #line) async {
        let branch = collectionBranches(named: name).firstMatch
        await waitUntil("the collection \(name) can be pressed", file: file, line: line) { branch.exists && branch.isHittable }
        branch.press(forDuration: 1.2)
        await tap(app.buttons[item].firstMatch, "\(item) in the menu of \(name)", file: file, line: line)
    }

    func deleteCollectionIfListed(_ name: String, file: StaticString = #filePath, line: UInt = #line) async {
        guard collectionBranches(named: name).count > 0 else { return }
        await chooseFromMenu(ofCollection: name, "Delete", file: file, line: line)
        await tap(app.buttons["Delete collection"].firstMatch, "Delete collection", file: file, line: line)
        await waitUntil("the collection \(name) is deleted", file: file, line: line) {
            collectionBranches(named: name).count == 0
        }
    }

    /// Chooses Find in the reader's open menu. Tapped where it is, towards its right, without
    /// asking whether it can be tapped: with the largest text on an open iPhone Duo the menu
    /// is wider than the space to the left of its button, its left end is off the screen,
    /// and that question fails the check instead of answering.
    func chooseFind(file: StaticString = #filePath, line: UInt = #line) async {
        let find = app.descendants(matching: .any)["reader.find.open"].firstMatch
        await waitUntil("Reader options offer Find", file: file, line: line) { find.exists }
        // The menu is still opening when its commands first exist.
        try? await Task.sleep(for: .seconds(0.5))
        find.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).tap()
    }

    /// Waits for `element` to exist and be hittable, then taps it.
    func tap(_ element: XCUIElement, _ description: String, timeout: TimeInterval = SheafUITestCase.workTimeout,
             file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil(description + " can be tapped", timeout: timeout, file: file, line: line) {
            element.exists && element.isHittable
        }
        element.tap()
    }

    /// Polls `condition` until it holds. On timeout, attaches a screenshot and the
    /// accessibility tree and fails at the caller's line.
    func waitUntil(_ description: String, timeout: TimeInterval = SheafUITestCase.workTimeout,
                   file: StaticString = #filePath, line: UInt = #line,
                   _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if condition() { return }
        attachEvidence(named: "timeout")
        XCTFail("Timed out after \(Int(timeout)) s waiting until \(description)", file: file, line: line)
    }

    func attachEvidence(named name: String) {
        guard let app else { return }
        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = name + ".png"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name + ".txt"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }
}
