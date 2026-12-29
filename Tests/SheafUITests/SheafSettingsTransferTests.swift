import XCTest

/// The Settings controls that save and bring back titles, notes, tags, and
/// collections each open the system's file dialog. Each dialog is cancelled, so
/// the fixture and the simulator's files are left as they were.
final class SheafSettingsTransferTests: SheafUITestCase {
    func testHeldShareNotice() async throws {
        try await launchSheaf(extraArguments: ["-SheafPassageFixture", UUID().uuidString, "--sheaf-smoke-held-share"])
        // Both the toolbar and the Library menu have a button named Settings.
        // Open the sheet directly and wait for it before scrolling its list.
        await tap(app.buttons["library.settings"].firstMatch, "the Settings button")
        let settings = app.navigationBars["Settings"].firstMatch
        await waitUntil("Settings opens") { settings.exists && settings.buttons["Done"].isHittable }
        let notice = app.descendants(matching: .any)["settings.heldShare"].firstMatch
        for _ in 0..<3 where !notice.exists { window.swipeUp() }
        await waitUntil("Settings explains the held share") { notice.exists && notice.label.contains("verify") }
    }

    func testEveryScanIssueCanBeRead() async throws {
        try await launchSheaf(extraArguments: ["-SheafPassageFixture", UUID().uuidString, "--sheaf-smoke-scan-issues"])
        await tap(app.navigationBars.buttons["Library"].firstMatch, "the Library menu")
        await tap(app.buttons["Settings"].firstMatch, "Settings")
        let more = app.buttons["settings.moreIssues"].firstMatch
        for remaining in ["23", "3"] {
            for _ in 0..<12 where !more.isHittable { window.swipeUp() }
            XCTAssertTrue(more.label.contains(remaining), more.label)
            await tap(more, "show more issues")
        }
        let last = app.descendants(matching: .any)["settings.issue.42"].firstMatch
        for _ in 0..<5 where !last.exists { window.swipeUp() }
        await waitUntil("the final scan issue is available") { last.exists }
        XCTAssertTrue(last.label.contains("Issue ") && last.label.contains("could not be read"), last.label)
        XCTAssertFalse(more.exists)
    }

    func testExportAndImportOpenTheSystemFileDialogs() async throws {
        try await launchSheaf()
        await tap(app.navigationBars.buttons["Library"].firstMatch, "the Library menu")
        await tap(app.buttons["Settings"].firstMatch, "the Settings item")

        let importButton = app.buttons["Import…"].firstMatch
        let exportButton = app.buttons["Export titles, notes, tags, and collections…"].firstMatch
        // Settings is long enough that the buttons can be in the list and still below what shows.
        for _ in 0..<6 where !(importButton.exists && importButton.isHittable) { window.swipeUp() }

        await tap(importButton, "Import in Settings")
        await cancelFileDialog(openedBy: "Import")
        await tap(exportButton, "Export in Settings")
        await cancelFileDialog(openedBy: "Export")

        // Settings is still there and nothing was imported or saved.
        await waitUntil("Settings is showing again") { importButton.exists && exportButton.exists }
    }

    /// The system's file dialog has its own Cancel button; Settings has none.
    private func cancelFileDialog(openedBy control: String, file: StaticString = #filePath, line: UInt = #line) async {
        let cancel = app.buttons["Cancel"].firstMatch
        await waitUntil("the system's file dialog opens for \(control)", file: file, line: line) { cancel.exists }
        await tap(cancel, "Cancel in the file dialog", file: file, line: line)
        await waitUntil("the file dialog for \(control) closes", file: file, line: line) { !cancel.exists }
    }

    /// Settings explains the search field's filters.
    func testSettingsShowsSearchTips() async throws {
        try await launchSheaf()
        await tap(app.navigationBars.buttons["Library"].firstMatch, "the Library menu")
        await tap(app.buttons["Settings"].firstMatch, "the Settings item")
        let tip = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "after:2026-01-31")).firstMatch
        for _ in 0..<6 where !tip.exists { window.swipeUp() }
        await waitUntil("Settings shows the tip for after:") { tip.exists }
        XCTAssertTrue(tip.label.contains("on or after that day"), tip.label)
    }
}
