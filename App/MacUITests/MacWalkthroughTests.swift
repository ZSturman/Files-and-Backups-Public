import XCTest

/// Walks the Mac app with made-up files and backups: every sidebar row, a
/// file, a backup, a restore up to its last step and the new-backup steps.
/// Nothing leaves this Mac and no real backup is touched.
final class MacWalkthroughTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-FBUITestBackupSample", "YES", "-FBUITestSampleFiles", "YES", "-FBUITestIsolatedState", "YES"]
        // For store pictures: everything is fine.
        if ProcessInfo.processInfo.environment["FB_STORE_SCREENSHOTS"] == "1" { app.launchArguments += ["-FBUITestStore", "YES"] }
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20), "app window")
    }

    override func tearDown() { app.terminate() }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func capture(_ name: String) {
        usleep(800_000)
        XCTAssertEqual(app.state, .runningForeground, "another app is in front")
        let attachment = XCTAttachment(image: windowImage(app.windows.firstMatch))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func open(_ name: String) {
        let row = app.staticTexts["tab-\(name)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), name)
        row.click()
    }

    func testEverySidebarPage() {
        for name in ["Files", "Transfers", "Backups", "Transfers", "Restore Files", "Storage & Protection", "Settings"] {
            open(name)
            let title = app.windows.firstMatch.title
            XCTAssertTrue(app.windows[name].waitForExistence(timeout: 5), "\(name) opens (the window says “\(title)”)")
            capture("mac-" + name.replacingOccurrences(of: " ", with: "-").lowercased())
        }
    }

    func testBrowseWithThePointerAndKeyboard() {
        let drive = app.staticTexts["sidebar-location-Family Drive"].firstMatch
        XCTAssertTrue(drive.waitForExistence(timeout: 10))
        drive.click()
        XCTAssertTrue(any("item-Household").waitForExistence(timeout: 15))
        capture("mac-folder")
        any("item-Recipes").click()
        XCTAssertTrue(any("item-Bread.txt").waitForExistence(timeout: 10))
        any("item-Bread.txt").click()
        XCTAssertTrue(app.buttons["openFile"].waitForExistence(timeout: 10))
        capture("mac-file")
        // Go menu shortcuts.
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(app.windows["Backups"].waitForExistence(timeout: 5), "⌘3 opens Backups")
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.windows["Settings"].waitForExistence(timeout: 5), "⌘, opens Settings")
    }

    func testBackupDetailRestoreAndNewBackup() {
        open("Backups")
        let backup = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'backup-'")).firstMatch
        XCTAssertTrue(backup.waitForExistence(timeout: 15))
        backup.click()
        XCTAssertTrue(app.buttons["restoreFiles"].waitForExistence(timeout: 10))
        capture("mac-backup-detail")
        app.buttons["restoreFiles"].click()
        let version = any("version")
        XCTAssertTrue(version.waitForExistence(timeout: 10))
        version.click()
        XCTAssertTrue(any("check-Budget.xlsx").waitForExistence(timeout: 10))
        any("check-Budget.xlsx").click()
        capture("mac-restore-files")
        app.buttons["restoreSelected"].click()
        XCTAssertTrue(app.buttons["confirmRestore"].waitForExistence(timeout: 10))
        capture("mac-restore-confirm")
        app.typeKey(.escape, modifierFlags: [])
        open("Backups")
        any("newBackup").click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 10))
        capture("mac-new-backup")
    }
}
