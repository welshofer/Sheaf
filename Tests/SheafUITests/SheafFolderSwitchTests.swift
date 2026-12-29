import XCTest

/// Choosing a different folder marks PDFs not found in it, so Sheaf asks first.
/// These checks never confirm the question: the system folder picker is not driven.
@MainActor final class SheafFolderSwitchTests: SheafUITestCase {
    private static let question = "Choose a different folder?"
    private static let explanation = "PDFs that are not found in the new folder stay in Sheaf, marked No longer in the folder, with their titles, notes, tags, and collections kept. A PDF with the same name and place in the new folder is treated as the same PDF. Nothing in either folder changes."

    func testDownloadLosingFolderAccessCanRetry() async throws {
        try await launchSheaf(extraArguments: ["-SheafPassageFixture", UUID().uuidString, "--sheaf-smoke-download-loss"])
        await chooseBranch(libraryBranch, "Library")
        await tap(documentRow(Self.guideFilename), "the guide waiting for download")
        let repair = app.buttons["reader.reconnectFolder"].firstMatch
        await waitUntil("lost access ends download progress") { repair.isHittable }
        await tap(app.buttons["Try again"].firstMatch, "reopen after access returns")
        await waitForPage("1 of 12")
    }

    func testLostAccessOffersReconnectionInTheReader() async throws {
        try await launchSheaf(extraArguments: ["--sheaf-smoke-lost-access"])
        let reconnect = app.buttons["library.reconnectFolder"].firstMatch
        await waitUntil("the library offers to reconnect the saved folder") { reconnect.exists }
        let guide = documentRow(Self.guideFilename)
        if !guide.exists { await chooseBranch(libraryBranch, "the Library branch") }
        await tap(guide, "the guide in the saved library")
        let repair = app.buttons["reader.reconnectFolder"].firstMatch
        await waitUntil("the reader offers to renew access") { repair.exists && repair.isHittable }
        XCTAssertTrue(app.staticTexts["Folder access needed"].firstMatch.exists)
        XCTAssertFalse(app.buttons["reader.error.quickLook"].firstMatch.exists)
        await tap(app.buttons["Try again"].firstMatch, "retry without changing the folder")
        await waitUntil("a retry still offers to reconnect") { repair.exists && repair.isHittable }
        XCTAssertFalse(pageIndicator.exists)
    }

    func testChoosingADifferentFolderAsksFirst() async throws {
        try await launchSheaf()
        let libraryMenu = app.navigationBars.buttons["Library"].firstMatch

        // The Library menu's item asks before any picker appears.
        await tap(libraryMenu, "the Library menu")
        await tap(app.buttons["Choose a different folder…"].firstMatch, "the Choose a different folder item")
        await expectQuestionThenCancel(from: "the Library menu")
        XCTAssertEqual(libraryBranch.label, "Library", "Cancelling the question changed the library")
        XCTAssertEqual((libraryBranch.value as? String)?.hasPrefix("\(Self.fixtureDocumentCount) PDFs, "), true,
                       "Cancelling the question changed the library")

        // Settings asks the same question before any picker appears.
        await tap(libraryMenu, "the Library menu")
        await tap(app.buttons["Settings"].firstMatch, "the Settings item")
        await tap(app.buttons["Choose a different folder"].firstMatch, "the Settings folder button")
        await expectQuestionThenCancel(from: "Settings")
        await tap(app.buttons["Done"].firstMatch, "Done in Settings")
        let library = libraryBranch
        await waitUntil("the library still lists \(Self.fixtureDocumentCount) PDFs") {
            library.exists && library.label == "Library"
                && (library.value as? String)?.hasPrefix("\(Self.fixtureDocumentCount) PDFs, ") == true
        }
    }

    /// Waits for the question and its explanation, then dismisses it without choosing.
    /// An iPad shows the question in a popover with no Cancel button; tapping outside
    /// the popover is its cancel.
    private func expectQuestionThenCancel(from source: String,
                                          file: StaticString = #filePath, line: UInt = #line) async {
        let title = app.staticTexts[Self.question].firstMatch
        await waitUntil("\(source) asks \"\(Self.question)\"", file: file, line: line) { title.exists }
        // Subscripting a query with text this long trips an XCTest assertion, so match the label.
        let message = app.staticTexts.matching(NSPredicate(format: "label == %@", Self.explanation)).firstMatch
        await waitUntil("the question explains what happens to PDFs", file: file, line: line) { message.exists }
        XCTAssertTrue(app.buttons["Choose a different folder…"].firstMatch.exists,
                      "The question has no button that goes on to choose a folder", file: file, line: line)
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists && cancel.isHittable {
            cancel.tap()
        } else {
            // A popover over the Settings sheet adds its own dismiss region on top of the
            // sheet's, so use the last one and tap it on the side away from the popover.
            let regions = app.otherElements.matching(identifier: "PopoverDismissRegion").allElementsBoundByIndex
            guard let region = regions.last(where: { $0.frame.minX >= 0 && $0.frame.minY >= 0 }) ?? regions.last else {
                attachEvidence(named: "no-popover-dismiss-region")
                return XCTFail("The question showed no Cancel button and no popover to dismiss", file: file, line: line)
            }
            let popover = app.sheets.containing(.staticText, identifier: Self.question).firstMatch.frame
            let popoverIsLow = popover.midY > region.frame.midY
            region.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: popoverIsLow ? 0.08 : 0.92)).tap()
        }
        await waitUntil("the question goes away", file: file, line: line) { !title.exists }
    }
}
