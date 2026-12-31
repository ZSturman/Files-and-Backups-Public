import XCTest

/// Simulator flow against the disposable Samba fixture (the simulator shares
/// the Mac's network, so 127.0.0.1:4445 reaches the container). Credentials
/// come from FB_SMB_TEST_* passed as TEST_RUNNER_ env vars; skipped otherwise.
final class AddStorageFlowTests: XCTestCase {
    override func setUp() { startInPortraitOnPhone() }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testEmptyStateOffersAddStorageAndSaveNeedsRequiredFields() {
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState"]
        app.launch()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 10))
        capture(app, "01-first-launch")
        app.buttons["addStorageEmpty"].tap()
        chooseManualSetup(app)
        XCTAssertTrue(app.textFields["connectionName"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["saveConnection"].isEnabled, "save stays disabled until required fields are filled")
    }

    /// No server: a folder chosen in Files, then a new folder in it.
    func testFolderOnThisDeviceNeedsNoServer() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState"]
        app.launch()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 10))
        app.buttons["addStorageEmpty"].tap()
        let option = app.buttons["manual-localFolder"]
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        capture(app, "add-location")
        option.tap()
        let choose = app.buttons["chooseFolder"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        sleep(2) // the chooser sheet is still being replaced by the form
        choose.tap()
        let open = app.buttons["Open"].firstMatch
        let appeared = open.waitForExistence(timeout: 60)
        if !appeared { capture(app, "no-picker"); print("PICKER " + app.buttons.allElementsBoundByIndex.map { "\($0.identifier)|\($0.label)" }.joined(separator: "; ")) }
        XCTAssertTrue(appeared, "the Files picker appears")
        let browse = app.tabBars.buttons["Browse"].firstMatch
        if browse.exists { browse.tap(); if !app.navigationBars["Browse"].exists { browse.tap() } }
        for name in ["On My iPhone", "On My iPad"] where !app.navigationBars[name].exists {
            let place = app.cells.staticTexts[name].firstMatch
            if place.waitForExistence(timeout: 3) { place.tap() }
        }
        let own = app.cells.containing(NSPredicate(format: "label BEGINSWITH 'Files & Backups'")).firstMatch
        if own.waitForExistence(timeout: 5) { own.tap() }
        capture(app, "picker")
        sleep(1)
        app.buttons["Open"].firstMatch.tap()
        XCTAssertTrue(app.buttons["testConnection"].waitForExistence(timeout: 10))
        app.buttons["testConnection"].tap()
        let connected = app.staticTexts["Connected"].firstMatch.waitForExistence(timeout: 20)
        if !connected { capture(app, "not-connected") }
        XCTAssertTrue(connected)
        capture(app, "folder-connected")
        app.buttons["saveConnection"].tap()
        let location = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'location-'")).firstMatch
        XCTAssertTrue(location.waitForExistence(timeout: 15))
        capture(app, "folder-location")
        location.tap()
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'permission'")).firstMatch.waitForExistence(timeout: 4))
        capture(app, "folder-browser")
    }

    func testBrowseAndDownloadExistingFilesFromDriveRoot() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["FB_SMB_TEST_EXISTING_MEDIA"] == "1", let host = env["FB_SMB_TEST_HOST"],
              let port = env["FB_SMB_TEST_PORT"], let share = env["FB_SMB_TEST_SHARE"],
              let user = env["FB_SMB_TEST_USER"], let password = env["FB_SMB_TEST_PASSWORD"] else {
            throw XCTSkip("Seed the existing-media Samba fixture first")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState"]
        for (key, value) in ["FB_UITEST_PREFILL": "1", "FB_UITEST_NAME": "Pi External Drive",
                            "FB_SMB_TEST_HOST": host, "FB_SMB_TEST_PORT": port, "FB_SMB_TEST_SHARE": share,
                            "FB_SMB_TEST_USER": user, "FB_SMB_TEST_PASSWORD": password] {
            app.launchEnvironment[key] = value
        }
        app.launch()
        let add = app.buttons["addStorageEmpty"]
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        add.tap()
        let driveOption = app.buttons["addPiDrive"]
        XCTAssertTrue(driveOption.waitForExistence(timeout: 10))
        driveOption.tap()
        let save = app.buttons["saveConnection"]
        XCTAssertTrue(save.waitForExistence(timeout: 15))
        waitForBannerToClear()
        save.tap()

        let drive = app.buttons["location-Pi External Drive"]
        XCTAssertTrue(drive.waitForExistence(timeout: 15))
        drive.tap()
        let movies = app.buttons["item-Movies"]
        XCTAssertTrue(movies.waitForExistence(timeout: 30), "an existing folder appears at the share root")
        movies.tap()
        let archive = app.buttons["item-Archive"]
        XCTAssertTrue(archive.waitForExistence(timeout: 15))
        archive.tap()
        let movie = app.buttons["item-Existing Movie.mp4"]
        XCTAssertTrue(movie.waitForExistence(timeout: 15))
        movie.swipeRight()
        let download = app.buttons["Download"]
        XCTAssertTrue(download.waitForExistence(timeout: 5), "the leading swipe offers Download")
        download.tap()
        XCTAssertTrue(app.staticTexts["browserDownloadStatus"].waitForExistence(timeout: 15), "the file download was queued")
        app.navigationBars.buttons["Movies"].tap()
        XCTAssertTrue(archive.waitForExistence(timeout: 15))
        archive.swipeRight()
        XCTAssertTrue(download.waitForExistence(timeout: 5))
        download.tap()
        XCTAssertTrue(app.staticTexts["browserDownloadStatus"].waitForExistence(timeout: 15), "the folder download was queued")

        openTab(app, "Transfers")
        for name in ["Existing Movie.mp4", "Archive"] {
            let state = app.staticTexts["downloadState-\(name)"]
            XCTAssertTrue(state.waitForExistence(timeout: 20))
            let complete = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Complete'"), object: state)
            wait(for: [complete], timeout: 30)
        }
    }

    func testAddSMBShareBrowseAndUploadFixture() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["FB_SMB_TEST_HOST"], let port = env["FB_SMB_TEST_PORT"], let share = env["FB_SMB_TEST_SHARE"],
              let user = env["FB_SMB_TEST_USER"], let password = env["FB_SMB_TEST_PASSWORD"], let root = env["FB_SMB_TEST_ROOT"] else {
            throw XCTSkip("SMB fixture variables not provided")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState"]
        app.launchEnvironment["FB_UITEST_FIXTURE_UPLOAD"] = "1"
        app.launch()
        app.buttons["addStorageEmpty"].tap()
        chooseManualSetup(app)

        func type(_ id: String, _ text: String) {
            let field = app.textFields[id].exists ? app.textFields[id] : app.secureTextFields[id]
            XCTAssertTrue(field.waitForExistence(timeout: 5), id)
            enter(field, text)
        }
        type("connectionName", "Samba Fixture")
        type("smbHost", host)
        type("smbPort", port)
        type("smbUser", user)
        type("smbPassword", password)
        type("smbShare", share)
        type("smbRoot", root)

        reveal(app.buttons["testConnection"], in: app).tap()
        XCTAssertTrue(waitRevealing(app.staticTexts["Connected"], in: app, timeout: 30), "capability summary after Test Connection")
        capture(app, "02-add-storage-capabilities")
        app.buttons["saveConnection"].tap()

        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Samba Fixture'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()

        app.buttons["browserAdd"].tap()
        app.buttons["uploadFixture"].tap()

        openTab(app, "Transfers")
        let complete = app.staticTexts["Complete"]
        XCTAssertTrue(complete.waitForExistence(timeout: 60), "upload completes")
        capture(app, "04-transfers")

        openTab(app, "Locations")
        XCTAssertTrue(app.buttons["item-FB Acceptance"].waitForExistence(timeout: 10) || app.staticTexts["FB Acceptance"].waitForExistence(timeout: 10))
        capture(app, "03-browser")

        // Rename inside the uploaded folder (regression: dialog state race).
        let folder = app.buttons["item-FB Acceptance"]
        XCTAssertTrue(folder.waitForExistence(timeout: 10))
        folder.tap()
        let notes = app.buttons["item-notes.txt"]
        XCTAssertTrue(notes.waitForExistence(timeout: 20))
        notes.swipeLeft()
        XCTAssertTrue(app.buttons["Rename"].waitForExistence(timeout: 5))
        app.buttons["Rename"].tap()
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.clearAndType("renamed.txt")
        // On a device the first tap can be taken by the keyboard; tap until the alert closes.
        for _ in 0..<3 where app.alerts.firstMatch.exists {
            app.alerts.firstMatch.buttons["Rename"].tap()
            _ = app.alerts.firstMatch.waitForNonExistence(timeout: 3)
        }
        XCTAssertTrue(app.buttons["item-renamed.txt"].waitForExistence(timeout: 20), "rename applied")
    }
}
