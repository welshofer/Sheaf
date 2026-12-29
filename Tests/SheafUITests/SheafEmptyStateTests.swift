import XCTest

/// The Smart collections section's empty state. While reading or grouping is
/// still to come it promises collections; once every PDF has been read and
/// grouped without forming one, it says so instead of promising more.
@MainActor final class SheafEmptyStateTests: SheafUITestCase {
    static let readingHint = "Collections appear as Sheaf reads your PDFs."
    static let noTopicsHint = "No shared topics yet. Collections appear when several PDFs share a keyword."
    static let hiddenTopicsHint = "No automatic collections are shown. Hidden ones can be shown again in Settings."

    /// The fixture's three PDFs share no selected keyword, so no automatic collection
    /// forms. Reading them and the half-second regrouping delay come first, so the
    /// check waits for the settled wording rather than for an idle state.
    func testSmartCollectionsEmptyStateAfterReading() async throws {
        try await launchSheaf()
        let settled = app.staticTexts[Self.noTopicsHint].firstMatch
        await waitUntil("the Smart collections section says no shared topics were found",
                        timeout: Self.launchTimeout) { settled.exists }
        XCTAssertFalse(app.staticTexts[Self.readingHint].exists,
                       "Once reading is done the section must stop promising collections")
        XCTAssertFalse(app.staticTexts[Self.hiddenTopicsHint].exists,
                       "The fixture hides no automatic collection")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library.branch.topic'")).count, 0,
                       "The fixture should form no automatic collection")
    }
}
