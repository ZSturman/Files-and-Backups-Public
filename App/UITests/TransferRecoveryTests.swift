import XCTest

/// A server that goes away in the middle of a transfer, and comes back. The test never touches the app in between:
/// the transfer has to finish by itself. scripts/run-recovery-tests.sh runs it and cuts the server off for longer
/// than the app's quick retries (17 s) at each "RECOVERY cut" line.
final class TransferRecoveryTests: XCTestCase {
    override func setUp() { continueAfterFailure = false; startInPortraitOnPhone() }

    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private func say(_ text: String) {
        let clock = DateFormatter(); clock.dateFormat = "HH:mm:ss"
        print("RECOVERY \(clock.string(from: Date())) \(text)"); fflush(stdout)
    }

    private func open(_ variables: [String: String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-FBUITestIsolatedState"]
        for (key, value) in variables.merging(["FB_UITEST_PREFILL": "1", "FB_UITEST_NAME": "Recovery test", "FB_UITEST_FIXTURE_UPLOAD": "1",
                                               "FB_UITEST_FIXTURE_MB": env["FB_UITEST_FIXTURE_MB"] ?? "150"], uniquingKeysWith: { $1 }) {
            app.launchEnvironment[key] = value
        }
        app.launch()
        XCTAssertTrue(app.buttons["addStorageEmpty"].waitForExistence(timeout: 15))
        app.buttons["addStorageEmpty"].tap()
        chooseManualSetup(app)
        app.buttons["saveConnection"].tap()
        openLocation(app)
        return app
    }

    private func openLocation(_ app: XCUIApplication) {
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Recovery test'")).firstMatch
        for _ in 0..<5 where !app.buttons["browserAdd"].exists {
            if row.waitForExistence(timeout: 5), row.isHittable { row.tap() }
            _ = app.buttons["browserAdd"].waitForExistence(timeout: 6)
        }
        XCTAssertTrue(app.buttons["browserAdd"].waitForExistence(timeout: 20))
    }

    /// Asks for the cut once bytes move, then watches until the transfer ends.
    private func interrupt(_ app: XCUIApplication, _ kind: String, state: XCUIElement, bytes: XCUIElement) {
        XCTAssertTrue(state.waitForExistence(timeout: 60), "\(kind) listed")
        let moving = kind == "upload" ? "Uploading" : "Downloading"
        let started = Date()
        while Date().timeIntervalSince(started) < 120, !(state.label == moving && !bytes.label.hasPrefix("Zero")) { usleep(200_000) }
        XCTAssertEqual(state.label, moving, "\(kind) moves before the cut")
        say("cut \(kind) at \(bytes.label)")
        var last = "", interrupted = false
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            let now = state.label
            if now != last { say("\(kind): \(now), \(bytes.label)"); last = now }
            if now == "Waiting" || now.hasPrefix("Paused") { interrupted = true }
            if now == "Complete" || now.hasPrefix("Failed") { break }
            usleep(400_000)
        }
        XCTAssertTrue(interrupted, "\(kind) was really interrupted")
        XCTAssertEqual(state.label, "Complete", "\(kind) finishes without help")
        say("\(kind) recovered by itself")
    }

    private func recover(_ variables: [String: String]) {
        let app = open(variables)
        say("slow upload"); sleep(2)
        app.buttons["browserAdd"].tap()
        app.buttons["uploadFixture"].tap()
        openTab(app, "Transfers")
        interrupt(app, "upload", state: app.staticTexts["jobState"].firstMatch, bytes: app.staticTexts["uploadBytes"].firstMatch)
        say("check upload"); sleep(5)

        openTab(app, "Files")
        openLocation(app)
        let folder = app.buttons["item-FB Acceptance"].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 30))
        say("slow download"); sleep(1)
        folder.swipeRight()
        XCTAssertTrue(app.buttons["Download"].waitForExistence(timeout: 5), "leading swipe offers Download")
        app.buttons["Download"].tap()
        if app.alerts.buttons["Download"].waitForExistence(timeout: 1) { app.alerts.buttons["Download"].tap() }
        openTab(app, "Transfers")
        interrupt(app, "download", state: app.staticTexts["downloadState-FB Acceptance"].firstMatch,
                  bytes: app.staticTexts["downloadBytes-FB Acceptance"].firstMatch)
        app.terminate()
        // Starts once more so the app removes its own demo files.
        let cleaner = XCUIApplication()
        cleaner.launchArguments = ["-FBUITestIsolatedState"]
        cleaner.launch()
        XCTAssertTrue(cleaner.buttons["addStorageEmpty"].waitForExistence(timeout: 15))
        cleaner.terminate()
    }

    func testNetworkDriveTransfersRecover() throws {
        guard env["FB_SMB_TEST_HOST"] != nil else { throw XCTSkip("FB_SMB_TEST_* not provided") }
        recover(env.filter { $0.key.hasPrefix("FB_SMB_TEST_") })
    }

    func testHomeServicesTransfersRecover() throws {
        guard env["FB_HS_TEST_URL"] != nil else { throw XCTSkip("FB_HS_TEST_* not provided") }
        recover(env.filter { $0.key.hasPrefix("FB_HS_TEST_") }.merging(["FB_UITEST_PREFILL_KIND": "homeServices"], uniquingKeysWith: { $1 }))
    }
}
