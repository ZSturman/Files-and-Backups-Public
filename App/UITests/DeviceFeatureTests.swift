import XCTest

/// Physical-device acceptance for the November 2026 features against the live
/// Home Services server, inside a disposable folder (FB_HS_TEST_ROOT) that
/// scripts/run-device-features.sh creates and moves to Trash afterwards.
/// Every test except `testPairThisDevice` runs in isolated app state.
final class DeviceFeatureTests: XCTestCase {
    override func setUp() { startInPortraitOnPhone() }

    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Launches isolated state and adds the live server rooted at the disposable folder.
    private func launchWithLocation(extraEnvironment: [String: String] = [:]) throws -> XCUIApplication {
        guard let url = env["FB_HS_TEST_URL"], let token = env["FB_HS_TEST_TOKEN"], let root = env["FB_HS_TEST_ROOT"] else {
            throw XCTSkip("FB_HS_TEST_URL/TOKEN/ROOT not provided")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState"]
        var values = ["FB_UITEST_PREFILL": "1", "FB_UITEST_PREFILL_KIND": "homeServices", "FB_UITEST_NAME": "Pi Features",
                      "FB_HS_TEST_URL": url, "FB_HS_TEST_TOKEN": token, "FB_HS_TEST_ROOT": root]
        values.merge(extraEnvironment) { _, new in new }
        for (key, value) in values { app.launchEnvironment[key] = value }
        app.launch()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 15))
        app.buttons["addStorageEmpty"].tap()
        chooseManualSetup(app)
        XCTAssertTrue(app.buttons["saveConnection"].waitForExistence(timeout: 10))
        app.buttons["saveConnection"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS ' free of '")).firstMatch.waitForExistence(timeout: 40),
                      "location card shows space")
        return app
    }

    private func megabytes(_ label: String) -> Double? {
        // "12.3 MB of 150 MB" → 12.3 (KB/GB converted).
        let parts = label.components(separatedBy: " of ").first?.split(separator: " ") ?? []
        guard parts.count == 2, let value = Double(parts[0].replacingOccurrences(of: ",", with: "")) else { return nil }
        switch parts[1] {
        case "KB": return value / 1000
        case "MB": return value
        case "GB": return value * 1000
        case "bytes", "byte": return 0
        default: return nil
        }
    }

    /// Pairs the REAL app on this device with a fresh per-device credential
    /// (FB_PAIR_LINK, a one-use invitation). With FB_PAIR_ISOLATED=1 the
    /// pairing goes to isolated test state and the saved pairing is untouched.
    func testPairThisDevice() throws {
        guard let link = env["FB_PAIR_LINK"] else { throw XCTSkip("FB_PAIR_LINK not provided") }
        let app = XCUIApplication()
        app.launchArguments = (env["FB_PAIR_ISOLATED"] == "1" ? ["-FBUITestIsolatedState"] : []) + ["-FBPairInvitation", link]
        app.launch()
        let connect = app.buttons["pairConnect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 30), "pairing preview")
        capture(app, "pair-preview")
        connect.tap()
        XCTAssertTrue(app.staticTexts["pairConnected"].waitForExistence(timeout: 40) || app.otherElements["pairConnected"].exists, "connected")
        capture(app, "pair-connected")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS ' free of '")).firstMatch.waitForExistence(timeout: 40))
        capture(app, "locations-after-pairing")
    }

    /// Read-only: the REAL app's saved Pi pairing still connects and shows
    /// space used and the latest backup.
    func testThisDevicesPairingWorks() throws {
        let app = XCUIApplication()
        app.launch()
        let used = app.staticTexts.containing(NSPredicate(format: "label CONTAINS ' free of '")).firstMatch
        XCTAssertTrue(used.waitForExistence(timeout: 40), "a location shows space used")
        capture(app, "paired-app")
        openTab(app, "Backups")
        let backup = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'backup-'")).firstMatch
        XCTAssertTrue(backup.waitForExistence(timeout: 40), "the Pi’s backups are listed")
        capture(app, "paired-backups")
    }

    /// Upload continues while the app is in the background (iOS 26+), then the
    /// uploaded folder downloads to Files › On My iPhone › Files & Backups.
    func testBackgroundUploadThenFolderDownload() throws {
        let app = try launchWithLocation(extraEnvironment: ["FB_UITEST_FIXTURE_UPLOAD": "1", "FB_UITEST_FIXTURE_MB": env["FB_UITEST_FIXTURE_MB"] ?? "150"])
        let card = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Pi Features'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        for _ in 0..<5 where !app.buttons["browserAdd"].exists {
            if card.isHittable { card.tap() }
            _ = app.buttons["browserAdd"].waitForExistence(timeout: 6)
        }
        app.buttons["browserAdd"].tap()
        app.buttons["uploadFixture"].tap()
        openTab(app, "Transfers")

        let bytes = app.staticTexts["uploadBytes"].firstMatch
        XCTAssertTrue(bytes.waitForExistence(timeout: 30))
        // Wait for steady progress, then leave the app.
        var before: Double = 0
        for _ in 0..<60 {
            before = megabytes(bytes.label) ?? 0
            if before > 5 { break }
            sleep(1)
        }
        XCTAssertGreaterThan(before, 0, "upload started: \(bytes.label)")
        #if targetEnvironment(simulator)
        print("BACKGROUND-UPLOAD skipped: Simulator does not run background processing tasks")
        #else
        XCUIDevice.shared.press(.home)
        sleep(25)
        app.activate()
        // The app records bytes moved while away, before transfers resume.
        let report = app.staticTexts["backgroundReport"]
        XCTAssertTrue(report.waitForExistence(timeout: 10), "background report")
        capture(app, "after-background")
        print("BACKGROUND-UPLOAD before=\(before) MB report=\(report.label)")
        let moved = Int64(report.label.components(separatedBy: "moved=").last?.split(separator: " ").first ?? "") ?? 0
        XCTAssertTrue(report.label.hasPrefix("continued=true"), "iOS kept the transfer running: \(report.label)")
        XCTAssertGreaterThan(moved, 5_000_000, "data moved while the app was in the background: \(report.label)")
        #endif

        XCTAssertTrue(app.staticTexts["Complete"].waitForExistence(timeout: 300), "upload completes")
        openTab(app, "Files")
        let folder = app.buttons["item-FB Acceptance"]
        XCTAssertTrue(waitRevealing(folder, in: app, timeout: 30))
        sleep(3) // the list refreshes after an upload, which closes an open swipe
        folder.swipeRight()
        let download = app.buttons["Download"]
        XCTAssertTrue(download.waitForExistence(timeout: 5), "leading swipe offers Download")
        download.tap()
        // ~150 MB stays under the confirmation threshold unless the device is nearly full.
        if app.alerts.buttons["Download"].waitForExistence(timeout: 5) { app.alerts.buttons["Download"].tap() }
        openTab(app, "Transfers")
        let state = app.staticTexts["downloadState-FB Acceptance"]
        XCTAssertTrue(state.waitForExistence(timeout: 30), "download listed")
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline, state.label != "Complete" { sleep(2) }
        capture(app, "download-complete")
        XCTAssertEqual(state.label, "Complete")
    }

    /// Phone Backup copies a fixture folder, then finds nothing new.
    func testPhoneBackupCopiesOnlyNewFiles() throws {
        let app = try launchWithLocation(extraEnvironment: ["FB_UITEST_PHONE_BACKUP_FIXTURE": "1"])
        openTab(app, "Backups")
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Back Up This'")).firstMatch
        XCTAssertTrue(waitRevealing(row, in: app, timeout: 20))
        row.tap()
        let fixture = app.buttons["phoneBackupUseTestFolder"]
        XCTAssertTrue(waitRevealing(fixture, in: app, timeout: 10))
        fixture.tap()
        let now = app.buttons["phoneBackupNow"]
        XCTAssertTrue(waitRevealing(now, in: app, timeout: 10))
        now.tap()
        let status = app.staticTexts["phoneBackupStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 180))
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline, !(status.exists && status.label.hasPrefix("Backed up")) { sleep(2) }
        XCTAssertEqual(status.label, "Backed up 2 new items.")
        capture(app, "phone-backup-first")
        reveal(now, in: app).tap()
        let second = Date().addingTimeInterval(120)
        // The status is hidden while a run is going on.
        while Date() < second, !(status.exists && status.label.hasPrefix("Up to date")) { sleep(2) }
        XCTAssertTrue(status.label.hasPrefix("Up to date"), status.label)
    }

    /// One file that can't be read must not keep the others from being backed up.
    func testPhoneBackupGoesOnPastAnUnreadableFile() throws {
        let app = try launchWithLocation(extraEnvironment: ["FB_UITEST_PHONE_BACKUP_FIXTURE": "1", "FB_UITEST_PHONE_BACKUP_UNREADABLE": "1"])
        openTab(app, "Backups")
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Back Up This'")).firstMatch
        XCTAssertTrue(waitRevealing(row, in: app, timeout: 20))
        row.tap()
        let fixture = app.buttons["phoneBackupUseTestFolder"]
        XCTAssertTrue(waitRevealing(fixture, in: app, timeout: 10))
        fixture.tap()
        let now = app.buttons["phoneBackupNow"]
        XCTAssertTrue(waitRevealing(now, in: app, timeout: 10))
        now.tap()
        let status = app.staticTexts["phoneBackupStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 180))
        XCTAssertTrue(status.label.hasPrefix("Backed up 2 new items."), status.label)
        let problem = app.staticTexts.containing(NSPredicate(format: "label CONTAINS '0-locked.txt'")).firstMatch
        XCTAssertTrue(waitRevealing(problem, in: app, timeout: 10), "says what is missing")
        capture(app, "phone-backup-unreadable")
    }

    /// Phone Backup of real Photos library content: the newest few photos only,
    /// read through PhotoKit (originals are never changed). Copies them, then
    /// finds nothing new, then sends only the two added by raising the limit;
    /// a fresh start (as after reinstalling) recognises everything already on
    /// the location instead of sending duplicates.
    func testPhoneBackupPhotosIncrementalWithoutDuplicates() throws {
        let limit = Int(env["FB_UITEST_PHOTOS_LIMIT"] ?? "") ?? 3
        let photos = ["FB_UITEST_PHONE_BACKUP_PHOTOS": "1", "FB_UITEST_PHOTOS_LIMIT": "\(limit)"]
        allowPhotosAccessIfAsked()  // a request left open by an earlier run blocks the app
        var app = try launchWithLocation(extraEnvironment: photos)
        let now = openPhoneBackupWithPhotos(app)
        XCTAssertEqual(backUp(now, in: app, until: "Backed up"), "Backed up \(limit) new items.")
        capture(app, "photos-first")
        XCTAssertEqual(backUp(now, in: app, until: "Up to date"), "Up to date. Nothing new to back up.")
        reveal(app.buttons["phoneBackupMorePhotos"], in: app).tap()
        XCTAssertEqual(backUp(now, in: app, until: "Backed up"), "Backed up 2 new items.")
        capture(app, "photos-incremental")

        app.terminate()
        app = try launchWithLocation(extraEnvironment: photos.merging(["FB_UITEST_PHOTOS_LIMIT": "\(limit + 2)"]) { _, new in new })
        let fresh = openPhoneBackupWithPhotos(app)
        XCTAssertEqual(backUp(fresh, in: app, until: "Up to date"), "Up to date. \(limit + 2) items were already on Pi Features.")
        capture(app, "photos-fresh-start")
    }

    /// Answers the system Photos request with read access to the library
    /// (iOS may confirm full access twice). The staged alert nests its button
    /// inside a same-named button, hence firstMatch.
    private func allowPhotosAccessIfAsked() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for label in ["Allow Full Access", "Allow Access to All Photos"] {
            let allow = springboard.buttons[label].firstMatch
            if allow.exists { allow.tap() }
        }
    }

    /// Opens Phone Backup with the newest photos as the source and returns Back Up Now.
    private func openPhoneBackupWithPhotos(_ app: XCUIApplication) -> XCUIElement {
        openTab(app, "Backups")
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Back Up This'")).firstMatch
        XCTAssertTrue(waitRevealing(row, in: app, timeout: 20))
        row.tap()
        let use = app.buttons["phoneBackupUsePhotos"]
        XCTAssertTrue(waitRevealing(use, in: app, timeout: 10))
        use.tap()
        let now = app.buttons["phoneBackupNow"]
        XCTAssertTrue(waitRevealing(now, in: app, timeout: 10))
        return now
    }

    /// Taps Back Up Now (allowing Photos access if iOS asks) and returns the
    /// status once it starts with `prefix`, or the problem shown instead.
    private func backUp(_ now: XCUIElement, in app: XCUIApplication, until prefix: String) -> String {
        reveal(now, in: app).tap()
        let status = app.staticTexts["phoneBackupStatus"]
        let problem = app.descendants(matching: .any)["phoneBackupProblem"]
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            allowPhotosAccessIfAsked()
            if status.exists, status.label.hasPrefix(prefix) { return status.label }
            if problem.exists { return "problem: " + problem.label }
            sleep(2)
        }
        return status.exists ? status.label : "no status"
    }

    // MARK: iCloud Keychain sharing (publish on one device, receive on the others)
    //
    // Each device keeps named test state ("sync-<service>") across launches so a
    // received location is really removed when the publisher withdraws it.
    // With FB_SYNC_REAL=1 the shared location is the live server rooted at
    // FB_HS_TEST_ROOT, so receivers prove the shared access works by browsing
    // and uploading; otherwise it is an unreachable placeholder SMB location.

    /// Taps the switch itself, 30 pt in from the trailing end of a full-width
    /// Toggle row (a fraction of the width misses it on the wider iPad form).
    private func flip(_ toggle: XCUIElement) {
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: toggle.frame.width - 30, dy: 0)).tap()
    }

    private func launchSync(_ service: String, prefillName: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestState", "sync-\(service)", "-FBUITestSyncService", service]
        var values = ["FB_UITEST_FIXTURE_UPLOAD": "1", "FB_UITEST_FIXTURE_MB": "0"]
        if let prefillName {
            values.merge(["FB_UITEST_PREFILL": "1", "FB_UITEST_NAME": prefillName]) { _, new in new }
            if env["FB_SYNC_REAL"] == "1", let url = env["FB_HS_TEST_URL"], let token = env["FB_HS_TEST_TOKEN"], let root = env["FB_HS_TEST_ROOT"] {
                values.merge(["FB_UITEST_PREFILL_KIND": "homeServices", "FB_HS_TEST_URL": url, "FB_HS_TEST_TOKEN": token, "FB_HS_TEST_ROOT": root]) { _, new in new }
            } else {
                values.merge(["FB_SMB_TEST_HOST": "sync-test.invalid", "FB_SMB_TEST_SHARE": "Share", "FB_SMB_TEST_USER": "sync",
                              "FB_SMB_TEST_PASSWORD": "not-a-real-password"]) { _, new in new }
            }
        }
        for (key, value) in values { app.launchEnvironment[key] = value }
        app.launch()
        return app
    }

    private func syncNames() throws -> (service: String, name: String) {
        guard let service = env["FB_SYNC_SERVICE"], let name = env["FB_SYNC_NAME"] else { throw XCTSkip("FB_SYNC_SERVICE/NAME not provided") }
        return (service, name)
    }

    private func shareToggle(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        openTab(app, "Settings")
        let toggle = app.switches["share-\(name)"].firstMatch
        XCTAssertTrue(waitRevealing(toggle, in: app, timeout: 20), "share toggle in Settings")
        return toggle
    }

    func testICloudSyncPublish() throws {
        let (service, name) = try syncNames()
        let app = launchSync(service, prefillName: name)
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 15))
        app.buttons["addStorageEmpty"].tap()
        chooseManualSetup(app)
        XCTAssertTrue(app.buttons["saveConnection"].waitForExistence(timeout: 10))
        app.buttons["saveConnection"].tap()
        let toggle = shareToggle(app, name)
        if (toggle.value as? String) != "1" { flip(toggle) }
        sleep(2)
        XCTAssertFalse(app.descendants(matching: .any)["syncProblem"].exists, app.descendants(matching: .any)["syncProblem"].label)
        XCTAssertEqual(toggle.value as? String, "1", "shared through iCloud")
        capture(app, "sync-published")
    }

    /// Waits for the shared location; with a real one, browses it and uploads
    /// a small folder through the shared access.
    func testICloudSyncReceive() throws {
        let (service, name) = try syncNames()
        let deadline = Date().addingTimeInterval(Double(env["FB_SYNC_WAIT"] ?? "300") ?? 300)
        var app = launchSync(service)
        while !app.staticTexts[name].waitForExistence(timeout: 10) {
            guard Date() < deadline else { return XCTFail("“\(name)” did not arrive through iCloud Keychain in time") }
            app.terminate()
            sleep(15)
            app = launchSync(service)
        }
        capture(app, "sync-received")
        guard env["FB_SYNC_REAL"] == "1" else { return }
        let card = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        for _ in 0..<5 where !app.buttons["browserAdd"].exists {
            if card.isHittable { card.tap() }
            _ = app.buttons["browserAdd"].waitForExistence(timeout: 6)
        }
        XCTAssertTrue(waitRevealing(app.buttons["item-Sync Marker"], in: app, timeout: 30), "browses the shared location")
        let uploads = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'item-FB Acceptance'"))
        let before = uploads.count
        app.buttons["browserAdd"].tap()
        app.buttons["uploadFixture"].tap()
        let end = Date().addingTimeInterval(120)
        while Date() < end, uploads.count <= before { sleep(2) }
        capture(app, "sync-received-upload")
        XCTAssertGreaterThan(uploads.count, before, "uploads through the shared access")
    }

    /// Unshares on the publisher, then removes the test location there.
    func testICloudSyncWithdraw() throws {
        let (service, name) = try syncNames()
        let app = launchSync(service)
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 30), "shared location is present")
        let toggle = shareToggle(app, name)
        if (toggle.value as? String) == "1" { flip(toggle) }
        sleep(2)
        XCTAssertEqual(toggle.value as? String, "0", "no longer shared")
        removeLocation(name, in: app)
    }

    /// After the publisher withdrew it, the received location disappears here.
    func testICloudSyncRemoved() throws {
        let (service, name) = try syncNames()
        let deadline = Date().addingTimeInterval(Double(env["FB_SYNC_WAIT"] ?? "300") ?? 300)
        var app = launchSync(service)
        while app.staticTexts[name].waitForExistence(timeout: 10) {
            guard Date() < deadline else { return XCTFail("“\(name)” is still here after it was withdrawn") }
            app.terminate()
            sleep(15)
            app = launchSync(service)
        }
        capture(app, "sync-removed")
    }

    private func removeLocation(_ name: String, in app: XCUIApplication) {
        openTab(app, "Files")
        let card = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.swipeLeft()
        app.buttons["Remove"].firstMatch.tap()
        let confirm = app.buttons["Remove Location"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertFalse(app.staticTexts[name].waitForExistence(timeout: 5), "test location removed from this device")
    }
}
