import AppKit
import XCTest

/// Drives the signed Mac app: SMB Add Storage → upload → file detail rename,
/// and the Backups tab reading the standalone companion's real status.
final class MacAppTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }
    // macOS reads "-Name value" launch arguments as defaults: a flag without a value
    // swallows the next argument and a stray word is opened as a document (no window),
    // so test flags always carry a value.

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(image: windowImage(app.windows.firstMatch))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// XCUIElement.screenshot() fails ("Image creation failed") for a window on
    /// any display but the main one, while whole-display screenshots work, so such
    /// a window is cropped from its display's screenshot. XCUIScreen.screens and
    /// NSScreen.screens both list the main display first and are matched in order.
    private func windowImage(_ window: XCUIElement) -> NSImage {
        let frame = window.frame
        let displays = NSScreen.screens.map(\.frame)
        let mainHeight = displays.first?.height ?? 0
        // AppKit frames grow up from the main display's bottom edge; XCUI frames grow down from its top.
        let flipped = displays.map { CGRect(x: $0.minX, y: mainHeight - $0.maxY, width: $0.width, height: $0.height) }
        guard let index = flipped.firstIndex(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }), index > 0,
              index < XCUIScreen.screens.count,
              let full = XCUIScreen.screens[index].screenshot().image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return window.screenshot().image
        }
        let display = flipped[index]
        let scale = CGFloat(full.width) / display.width
        let crop = CGRect(x: (frame.minX - display.minX) * scale, y: (frame.minY - display.minY) * scale,
                          width: frame.width * scale, height: frame.height * scale)
        guard let cropped = full.cropping(to: crop) else { return window.screenshot().image }
        return NSImage(cgImage: cropped, size: frame.size)
    }

    func testBackupsTabShowsCompanionProtection() {
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState", "YES", "-FBInitialTab", "backups"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20), "app window")
        // macOS exposes SwiftUI Text as `value`.
        let protected = app.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Protected' OR value BEGINSWITH 'Overdue'")).firstMatch
        XCTAssertTrue(protected.waitForExistence(timeout: 20), "companion status is readable from the sandboxed app")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "value == 'This Mac — Documents'")).firstMatch.exists)
        capture(app, "mac-backups")
    }

    func testSMBUploadAndRenameOnMac() throws {
        guard let host = env["FB_SMB_TEST_HOST"], let root = env["FB_SMB_TEST_ROOT"] else { throw XCTSkip("SMB fixture not provided") }
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState", "YES"]
        for (key, value) in ["FB_UITEST_PREFILL": "1", "FB_UITEST_NAME": "Samba on Mac", "FB_SMB_TEST_HOST": host,
                             "FB_SMB_TEST_PORT": env["FB_SMB_TEST_PORT"] ?? "", "FB_SMB_TEST_SHARE": env["FB_SMB_TEST_SHARE"] ?? "",
                             "FB_SMB_TEST_USER": env["FB_SMB_TEST_USER"] ?? "", "FB_SMB_TEST_PASSWORD": env["FB_SMB_TEST_PASSWORD"] ?? "",
                             "FB_SMB_TEST_ROOT": root, "FB_UITEST_FIXTURE_UPLOAD": "1", "FB_UITEST_FIXTURE_MB": "8"] {
            app.launchEnvironment[key] = value
        }
        app.launch()
        app.activate()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["addStorageEmpty"].isEnabled, "app is frontmost and interactive")
        app.buttons["addStorage"].click()
        XCTAssertTrue(app.buttons["manual-smb"].waitForExistence(timeout: 10), "Add a Location chooser")
        app.buttons["manual-smb"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Add Storage sheet opens")
        XCTAssertTrue(sheet.buttons["testConnection"].waitForExistence(timeout: 10))
        sheet.buttons["testConnection"].click()
        XCTAssertTrue(sheet.staticTexts.matching(NSPredicate(format: "value == 'Connected' OR label == 'Connected'")).firstMatch.waitForExistence(timeout: 30), "capability summary")
        capture(app, "mac-add-storage")
        sheet.buttons["saveConnection"].click()

        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Samba on Mac'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        if !app.descendants(matching: .any)["browserAdd"].waitForExistence(timeout: 5) { row.doubleClick() }
        // Toolbar menus are menu buttons on macOS.
        let add = app.descendants(matching: .any)["browserAdd"]
        XCTAssertTrue(add.waitForExistence(timeout: 30))
        add.click()
        app.menuItems["uploadFixture"].click()
        let folder = app.buttons["item-FB Acceptance"]
        XCTAssertTrue(folder.waitForExistence(timeout: 120), "upload completes and the browser refreshes")
        capture(app, "mac-browser")
        folder.click()
        let notes = app.buttons["item-notes.txt"]
        XCTAssertTrue(notes.waitForExistence(timeout: 20))
        notes.click()
        XCTAssertTrue(app.buttons["renameFile"].waitForExistence(timeout: 20), "file detail")
        app.buttons["renameFile"].click()
        let field = app.sheets.textFields.firstMatch.exists ? app.sheets.textFields.firstMatch : app.dialogs.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("renamed.txt")
        let confirm = app.sheets.buttons["Rename"].exists ? app.sheets.buttons["Rename"] : app.dialogs.buttons["Rename"]
        confirm.click()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "value == 'renamed.txt' OR label == 'renamed.txt'")).firstMatch.waitForExistence(timeout: 20), "renamed")
        capture(app, "mac-file-detail")
    }

    /// Store and README screenshots from the made-up files of scripts/store-screenshots.sh.
    func testStoreScreenshotsOnMac() throws {
        guard env["FB_STORE_SCREENSHOTS"] == "1", let host = env["FB_SMB_TEST_HOST"] else { throw XCTSkip("Set FB_STORE_SCREENSHOTS=1") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState", "YES"]
        for (key, value) in ["FB_UITEST_PREFILL": "1", "FB_UITEST_NAME": "Family Drive", "FB_SMB_TEST_HOST": host,
                             "FB_SMB_TEST_PORT": env["FB_SMB_TEST_PORT"] ?? "", "FB_SMB_TEST_SHARE": env["FB_SMB_TEST_SHARE"] ?? "",
                             "FB_SMB_TEST_USER": env["FB_SMB_TEST_USER"] ?? "", "FB_SMB_TEST_PASSWORD": env["FB_SMB_TEST_PASSWORD"] ?? ""] {
            app.launchEnvironment[key] = value
        }
        app.launch()
        app.activate()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 20))
        capture(app, "store-mac-first-launch")
        app.buttons["addStorageEmpty"].click()
        XCTAssertTrue(app.buttons["manual-smb"].waitForExistence(timeout: 10))
        sleep(1)
        capture(app, "store-mac-add")
        app.buttons["manual-smb"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.buttons["saveConnection"].waitForExistence(timeout: 10))
        sheet.buttons["saveConnection"].click()
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Family Drive'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        sleep(4)
        capture(app, "store-mac-locations")
        row.click()
        let photos = app.buttons["item-Photos"]
        if !photos.waitForExistence(timeout: 8) { row.doubleClick() }
        XCTAssertTrue(photos.waitForExistence(timeout: 30))
        sleep(1)
        capture(app, "store-mac-browser")
    }

    /// Pairs the REAL Mac app with a fresh credential (FB_PAIR_LINK, a one-use
    /// invitation); skipped without the link. With FB_PAIR_ISOLATED=1 the
    /// pairing goes to isolated test state and the saved pairing is untouched.
    func testPairThisMac() throws {
        guard let link = env["FB_PAIR_LINK"] else { throw XCTSkip("FB_PAIR_LINK not provided") }
        let app = XCUIApplication()
        app.launchArguments = (env["FB_PAIR_ISOLATED"] == "1" ? ["-FBUITestIsolatedState", "YES"] : []) + ["-FBPairInvitation", link]
        app.launch()
        app.activate()
        let connect = app.descendants(matching: .any)["pairConnect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 30), "pairing preview")
        capture(app, "mac-pair-preview")
        connect.click()
        XCTAssertTrue(app.descendants(matching: .any)["pairConnected"].waitForExistence(timeout: 40), "connected")
        capture(app, "mac-pair-connected")
        app.buttons["Done"].firstMatch.click()
        let backup = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS 'Last backup:' OR label CONTAINS 'Last backup:'")).firstMatch
        XCTAssertTrue(backup.waitForExistence(timeout: 40), "the Pi shows its latest backup")
        capture(app, "mac-locations")
    }

    /// Read-only: the REAL Mac app's saved Pi pairing still connects and shows
    /// space used and the latest backup.
    func testThisMacsPairingWorks() {
        let app = XCUIApplication()
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20), "app window")
        let any = app.descendants(matching: .any)
        XCTAssertTrue(any.matching(NSPredicate(format: "value CONTAINS ' used of ' OR label CONTAINS ' used of '")).firstMatch.waitForExistence(timeout: 40),
                      "a location shows space used")
        XCTAssertTrue(any.matching(NSPredicate(format: "value CONTAINS 'Last backup:' OR label CONTAINS 'Last backup:'")).firstMatch.waitForExistence(timeout: 40),
                      "the Pi shows its latest backup")
        capture(app, "mac-paired-app")
    }

    /// Uploads the fixture folder to the SMB fixture, then downloads the folder
    /// (right-click › Download Folder) into a temporary folder.
    func testFolderDownloadOnMac() throws {
        guard let host = env["FB_SMB_TEST_HOST"], let root = env["FB_SMB_TEST_ROOT"] else { throw XCTSkip("SMB fixture not provided") }
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState", "YES"]
        for (key, value) in ["FB_UITEST_PREFILL": "1", "FB_UITEST_NAME": "Samba Downloads", "FB_SMB_TEST_HOST": host,
                             "FB_SMB_TEST_PORT": env["FB_SMB_TEST_PORT"] ?? "", "FB_SMB_TEST_SHARE": env["FB_SMB_TEST_SHARE"] ?? "",
                             "FB_SMB_TEST_USER": env["FB_SMB_TEST_USER"] ?? "", "FB_SMB_TEST_PASSWORD": env["FB_SMB_TEST_PASSWORD"] ?? "",
                             "FB_SMB_TEST_ROOT": root, "FB_UITEST_FIXTURE_UPLOAD": "1", "FB_UITEST_FIXTURE_MB": "8"] {
            app.launchEnvironment[key] = value
        }
        app.launch()
        app.activate()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 20))
        app.buttons["addStorage"].click()
        XCTAssertTrue(app.buttons["manual-smb"].waitForExistence(timeout: 10))
        app.buttons["manual-smb"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.buttons["saveConnection"].waitForExistence(timeout: 10))
        sheet.buttons["saveConnection"].click()
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Samba Downloads'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        if !app.descendants(matching: .any)["browserAdd"].waitForExistence(timeout: 5) { row.doubleClick() }
        let add = app.descendants(matching: .any)["browserAdd"]
        XCTAssertTrue(add.waitForExistence(timeout: 30))
        add.click()
        app.menuItems["uploadFixture"].click()
        let folder = app.buttons["item-FB Acceptance"]
        XCTAssertTrue(folder.waitForExistence(timeout: 120), "upload completes")
        folder.rightClick()
        app.menuItems["Download Folder"].click()
        if app.dialogs.buttons["Download"].waitForExistence(timeout: 3) { app.dialogs.buttons["Download"].click() }
        // macOS shows tabs as a segmented control in the toolbar.
        let transfers = app.radioButtons["Transfers"].exists ? app.radioButtons["Transfers"] : app.descendants(matching: .any)["Transfers"].firstMatch
        transfers.click()
        let state = app.staticTexts["downloadState-FB Acceptance"]
        XCTAssertTrue(state.waitForExistence(timeout: 30), "download listed")
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline, (state.value as? String ?? state.label) != "Complete" { sleep(1) }
        capture(app, "mac-download-complete")
        XCTAssertEqual(state.value as? String ?? state.label, "Complete")
    }

    /// The Samba fixture is seeded on the server before launch, independently of the app.
    func testBrowseAndDownloadExistingFilesFromDriveRoot() throws {
        guard env["FB_SMB_TEST_EXISTING_MEDIA"] == "1", let host = env["FB_SMB_TEST_HOST"] else {
            throw XCTSkip("Seed the existing-media Samba fixture first")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState", "YES"]
        for (key, value) in ["FB_UITEST_PREFILL": "1", "FB_UITEST_NAME": "Pi External Drive", "FB_SMB_TEST_HOST": host,
                            "FB_SMB_TEST_PORT": env["FB_SMB_TEST_PORT"] ?? "", "FB_SMB_TEST_SHARE": env["FB_SMB_TEST_SHARE"] ?? "",
                            "FB_SMB_TEST_USER": env["FB_SMB_TEST_USER"] ?? "", "FB_SMB_TEST_PASSWORD": env["FB_SMB_TEST_PASSWORD"] ?? "",
                            "FB_SMB_TEST_ROOT": ""] {
            app.launchEnvironment[key] = value
        }
        app.launch()
        app.activate()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 20))
        app.buttons["addStorageEmpty"].click()
        XCTAssertTrue(app.buttons["addPiDrive"].waitForExistence(timeout: 10))
        app.buttons["addPiDrive"].click()
        let save = app.sheets.buttons["saveConnection"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.click()

        let drive = app.descendants(matching: .any)["sidebar-location-Pi External Drive"].firstMatch
        XCTAssertTrue(drive.waitForExistence(timeout: 10))
        drive.click()
        let movies = app.buttons["item-Movies"]
        XCTAssertTrue(movies.waitForExistence(timeout: 20), "an existing folder appears at the share root")
        movies.click()
        let archive = app.buttons["item-Archive"]
        XCTAssertTrue(archive.waitForExistence(timeout: 15))
        archive.click()
        XCTAssertTrue(app.buttons["item-Existing Movie.mp4"].waitForExistence(timeout: 15))
        XCTAssertTrue(drive.exists, "the drive stays visible while browsing a nested folder")
        app.buttons["download-Existing Movie.mp4"].click()
        assertDownloadQueued(in: app)
        app.buttons["browseAncestor-Movies"].click()
        XCTAssertTrue(archive.waitForExistence(timeout: 15))
        app.buttons["download-Archive"].click()
        assertDownloadQueued(in: app)
        app.buttons["browseRoot"].click()
        XCTAssertTrue(movies.waitForExistence(timeout: 15))

        // Address the test build even when another copy is installed and running.
        let bundleURL = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("FilesBackups.app", isDirectory: true)
        XCTAssertTrue(NSRunningApplication.runningApplications(withBundleIdentifier: "com.zacharysturman.filesbackups")
            .contains { $0.bundleURL?.path == bundleURL.path })
        let transfersURL = try XCTUnwrap(URL(string: "filesbackups://transfers"))
        NSWorkspace.shared.open([transfersURL], withApplicationAt: bundleURL,
                                configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        XCTAssertTrue(app.buttons["Clear Finished"].waitForExistence(timeout: 10), "Transfers is open")
        for name in ["Existing Movie.mp4", "Archive"] {
            let state = app.staticTexts["downloadState-\(name)"]
            XCTAssertTrue(state.waitForExistence(timeout: 20))
            let complete = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Complete' OR label == 'Complete'"), object: state)
            wait(for: [complete], timeout: 30)
        }
    }

    private func assertDownloadQueued(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let feedback = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["browserDownloadStatus", "browserDownloadError"])).firstMatch
        XCTAssertTrue(feedback.waitForExistence(timeout: 15), "the download action reports its result", file: file, line: line)
        XCTAssertEqual(feedback.identifier, "browserDownloadStatus", feedback.value as? String ?? feedback.label, file: file, line: line)
    }

    // MARK: iCloud Keychain sharing with the iPhone and iPad (see DeviceFeatureTests)

    private func launchSync(_ service: String, prefillName: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestState", "sync-\(service)", "-FBUITestSyncService", service]
        var values = ["FB_UITEST_FIXTURE_UPLOAD": "1", "FB_UITEST_FIXTURE_MB": "0"]
        if let prefillName, let url = env["FB_HS_TEST_URL"], let token = env["FB_HS_TEST_TOKEN"], let root = env["FB_HS_TEST_ROOT"] {
            values.merge(["FB_UITEST_PREFILL": "1", "FB_UITEST_NAME": prefillName, "FB_UITEST_PREFILL_KIND": "homeServices",
                          "FB_HS_TEST_URL": url, "FB_HS_TEST_TOKEN": token, "FB_HS_TEST_ROOT": root]) { _, new in new }
        }
        for (key, value) in values { app.launchEnvironment[key] = value }
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20), "app window")
        return app
    }

    private func syncNames() throws -> (service: String, name: String) {
        guard let service = env["FB_SYNC_SERVICE"], let name = env["FB_SYNC_NAME"] else { throw XCTSkip("FB_SYNC_SERVICE/NAME not provided") }
        return (service, name)
    }

    /// The location's row on the Locations tab (its name is part of the row's label).
    private func text(_ app: XCUIApplication, _ value: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", value, value)).firstMatch
    }

    private func tab(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.radioButtons[name].exists ? app.radioButtons[name] : app.descendants(matching: .any)[name].firstMatch
    }

    /// The location's "Use on My Other Devices" toggle in Settings (a switch
    /// whose name is a separate text on macOS, so it is found by identifier).
    private func shareToggle(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        tab(app, "Settings").click()
        let toggle = app.switches["share-\(name)"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 20), "share toggle in Settings")
        return toggle
    }

    private func isOn(_ toggle: XCUIElement) -> Bool { "\(toggle.value ?? "")" == "1" }

    func testICloudSyncPublishOnMac() throws {
        let (service, name) = try syncNames()
        guard env["FB_HS_TEST_ROOT"] != nil else { throw XCTSkip("FB_HS_TEST_URL/TOKEN/ROOT not provided") }
        let app = launchSync(service, prefillName: name)
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 20))
        app.buttons["addStorage"].click()
        XCTAssertTrue(app.buttons["manual-smb"].waitForExistence(timeout: 10))
        app.buttons["manual-smb"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.buttons["saveConnection"].waitForExistence(timeout: 10))
        sheet.buttons["saveConnection"].click()
        XCTAssertTrue(text(app, name).waitForExistence(timeout: 20), "location saved")
        let toggle = shareToggle(app, name)
        if !isOn(toggle) { toggle.click() }
        sleep(2)
        let problem = app.descendants(matching: .any)["syncProblem"]
        XCTAssertFalse(problem.exists, "\(problem.value ?? problem.label)")
        XCTAssertTrue(isOn(toggle), "shared through iCloud")
        capture(app, "mac-sync-published")
    }

    func testICloudSyncReceiveOnMac() throws {
        let (service, name) = try syncNames()
        let deadline = Date().addingTimeInterval(Double(env["FB_SYNC_WAIT"] ?? "300") ?? 300)
        var app = launchSync(service)
        while !text(app, name).waitForExistence(timeout: 10) {
            guard Date() < deadline else { return XCTFail("“\(name)” did not arrive through iCloud Keychain in time") }
            app.terminate()
            sleep(15)
            app = launchSync(service)
        }
        capture(app, "mac-sync-received")
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        row.click()
        let add = app.descendants(matching: .any)["browserAdd"]
        if !add.waitForExistence(timeout: 5) { row.doubleClick() }
        XCTAssertTrue(app.buttons["item-Sync Marker"].waitForExistence(timeout: 30), "browses the shared location")
        let uploads = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'item-FB Acceptance'"))
        let before = uploads.count
        add.click()
        app.menuItems["uploadFixture"].click()
        let end = Date().addingTimeInterval(120)
        while Date() < end, uploads.count <= before { sleep(2) }
        capture(app, "mac-sync-received-upload")
        XCTAssertGreaterThan(uploads.count, before, "uploads through the shared access")
    }

    func testICloudSyncWithdrawOnMac() throws {
        let (service, name) = try syncNames()
        let app = launchSync(service)
        XCTAssertTrue(text(app, name).waitForExistence(timeout: 30), "shared location is present")
        let toggle = shareToggle(app, name)
        if isOn(toggle) { toggle.click() }
        sleep(2)
        XCTAssertFalse(isOn(toggle), "no longer shared")
        tab(app, "Locations").click()
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.rightClick()
        app.menuItems["Remove"].firstMatch.click()
        let confirm = app.buttons["Remove Location"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        XCTAssertFalse(text(app, name).waitForExistence(timeout: 5), "test location removed from this Mac")
    }

    func testICloudSyncRemovedOnMac() throws {
        let (service, name) = try syncNames()
        let deadline = Date().addingTimeInterval(Double(env["FB_SYNC_WAIT"] ?? "300") ?? 300)
        var app = launchSync(service)
        while text(app, name).waitForExistence(timeout: 10) {
            guard Date() < deadline else { return XCTFail("“\(name)” is still here after it was withdrawn") }
            app.terminate()
            sleep(15)
            app = launchSync(service)
        }
        capture(app, "mac-sync-removed")
    }
}
