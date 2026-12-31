import XCTest

/// Screenshots for the App Store and the README, from made-up files on the disposable
/// Samba fixture (scripts/store-screenshots.sh). Skipped unless FB_STORE_SCREENSHOTS=1.
final class StoreScreenshotTests: XCTestCase {
    override func setUp() { startInPortraitOnPhone() }

    private func capture(_ app: XCUIApplication, _ name: String) {
        sleep(1)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testStoreScreenshots() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["FB_STORE_SCREENSHOTS"] == "1" else { throw XCTSkip("Set FB_STORE_SCREENSHOTS=1") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState"]
        app.launchEnvironment["FB_UITEST_PREFILL"] = "1"
        app.launchEnvironment["FB_UITEST_NAME"] = "Family Drive"
        for key in ["HOST", "PORT", "SHARE", "USER", "PASSWORD"] {
            app.launchEnvironment["FB_SMB_TEST_\(key)"] = try XCTUnwrap(env["FB_SMB_TEST_\(key)"])
        }
        app.launch()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 20))
        capture(app, "store-5-first-launch")
        app.buttons["addStorageEmpty"].tap()
        if !app.buttons["manual-localFolder"].waitForExistence(timeout: 15) { app.buttons["addStorageEmpty"].tap() }
        XCTAssertTrue(app.buttons["manual-localFolder"].waitForExistence(timeout: 15))
        capture(app, "store-4-add-location")
        app.buttons["manual-smb"].tap()
        XCTAssertTrue(app.buttons["saveConnection"].waitForExistence(timeout: 15))
        waitForBannerToClear()
        app.buttons["saveConnection"].tap()
        let drive = app.buttons["location-Family Drive"]
        XCTAssertTrue(drive.waitForExistence(timeout: 15))
        sleep(4)
        capture(app, "store-1-locations")
        drive.tap()
        let photos = app.buttons["item-Photos"]
        XCTAssertTrue(photos.waitForExistence(timeout: 30))
        capture(app, "store-2-browser")
        let recipes = app.buttons["item-Recipes"]
        for name in ["Photos", "Recipes"] {
            let item = name == "Photos" ? photos : recipes
            item.swipeRight()
            let download = app.buttons["Download"]
            XCTAssertTrue(download.waitForExistence(timeout: 5))
            download.tap()
            XCTAssertTrue(app.staticTexts["browserDownloadStatus"].waitForExistence(timeout: 15))
        }
        openTab(app, "Transfers")
        let state = app.staticTexts["downloadState-Recipes"]
        XCTAssertTrue(state.waitForExistence(timeout: 20))
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Complete'"), object: state)], timeout: 60)
        capture(app, "store-3-transfers")
    }
}
