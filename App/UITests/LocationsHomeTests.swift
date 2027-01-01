import XCTest

/// The Files home screen against a live Home Services server: add it,
/// then check the card shows the free space. Read-only on
/// the server. Skipped unless FB_HS_TEST_URL and FB_HS_TEST_TOKEN are given.
final class LocationsHomeTests: XCTestCase {
    override func setUp() { startInPortraitOnPhone() }

    func testLocationCardShowsFreeSpace() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["FB_HS_TEST_URL"], let token = env["FB_HS_TEST_TOKEN"] else {
            throw XCTSkip("FB_HS_TEST_URL/FB_HS_TEST_TOKEN not provided")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState"]
        for (key, value) in ["FB_UITEST_PREFILL": "1", "FB_UITEST_PREFILL_KIND": "homeServices", "FB_UITEST_NAME": "Homepi Lab",
                             "FB_HS_TEST_URL": url, "FB_HS_TEST_TOKEN": token] {
            app.launchEnvironment[key] = value
        }
        app.launch()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 10))
        app.buttons["addStorageEmpty"].tap()
        chooseManualSetup(app)
        XCTAssertTrue(app.buttons["saveConnection"].waitForExistence(timeout: 10))
        app.buttons["saveConnection"].tap()

        let used = app.staticTexts.containing(NSPredicate(format: "label CONTAINS ' free of '")).firstMatch
        XCTAssertTrue(used.waitForExistence(timeout: 40), "usage line on the location card")
        XCTAssertTrue(app.buttons["homeUpload"].exists, "upload without opening a folder first")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "locations-home"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
