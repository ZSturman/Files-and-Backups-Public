import XCTest

/// Pictures for the App Store and the README, from the app's made-up files and
/// backups (scripts/store-screenshots.sh). Skipped unless FB_STORE_SCREENSHOTS=1.
final class StoreScreenshotTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        startInPortraitOnPhone()
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        sleep(1)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "store-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func go(_ app: XCUIApplication, _ name: String) {
        if app.tabBars.buttons[name].exists { return app.tabBars.buttons[name].tap() }
        let row = app.staticTexts["tab-\(name)"].firstMatch
        if !row.waitForExistence(timeout: 2) || !row.isHittable { app.navigationBars.buttons.firstMatch.tap() }
        XCTAssertTrue(row.waitForExistence(timeout: 5), name)
        row.tap()
    }

    func testStoreScreenshots() throws {
        guard ProcessInfo.processInfo.environment["FB_STORE_SCREENSHOTS"] == "1" else { throw XCTSkip("Set FB_STORE_SCREENSHOTS=1") }
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState", "-FBUITestBackupSample", "YES", "-FBUITestSampleFiles", "YES", "-FBUITestStore", "YES"]
        app.launch()
        let drive = app.buttons["location-Family Drive"]
        XCTAssertTrue(drive.waitForExistence(timeout: 20))
        drive.tap()
        XCTAssertTrue(app.buttons["item-Household"].waitForExistence(timeout: 15))
        capture(app, "1-files")
        app.buttons["item-Recipes"].swipeRight()
        XCTAssertTrue(app.buttons["Download"].waitForExistence(timeout: 5))
        app.buttons["Download"].tap()
        XCTAssertTrue(app.staticTexts["browserDownloadStatus"].waitForExistence(timeout: 15))
        go(app, "Backups")
        let backup = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'backup-' AND label CONTAINS 'Projects'")).firstMatch
        XCTAssertTrue(backup.waitForExistence(timeout: 15))
        capture(app, "2-backups")
        backup.tap()
        XCTAssertTrue(app.buttons["restoreFiles"].waitForExistence(timeout: 10))
        app.buttons["restoreFiles"].tap()
        let version = app.descendants(matching: .any)["version"].firstMatch
        XCTAssertTrue(version.waitForExistence(timeout: 10))
        version.tap()
        XCTAssertTrue(app.descendants(matching: .any)["check-Budget.xlsx"].firstMatch.waitForExistence(timeout: 10))
        app.descendants(matching: .any)["check-Budget.xlsx"].firstMatch.tap()
        capture(app, "3-restore")
        go(app, "Transfers")
        XCTAssertTrue(app.staticTexts["downloadState-Recipes"].waitForExistence(timeout: 20))
        capture(app, "4-transfers")
        go(app, "Files")
        if !app.buttons["addStorage"].waitForExistence(timeout: 2) { go(app, "Files") }
        XCTAssertTrue(app.buttons["addStorage"].waitForExistence(timeout: 5))
        app.buttons["addStorage"].tap()
        XCTAssertTrue(app.buttons["manual-localFolder"].waitForExistence(timeout: 15))
        capture(app, "5-add-location")
    }
}
