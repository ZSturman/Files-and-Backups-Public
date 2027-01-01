import XCTest

/// Read-only walk through the app's main screens for before/after UX reviews.
/// Uses the app's real saved state, so its screenshots stay on this Mac.
/// Skipped unless FB_UX_TOUR lists the tabs to visit, e.g. "Files,Transfers,Backups".
final class UXTourTests: XCTestCase {
    private func capture(_ app: XCUIApplication, _ name: String) {
        sleep(2)
        // The devices are shared: never photograph or tap someone else's app.
        guard app.state == .runningForeground else {
            continueAfterFailure = false
            return XCTFail("another app is in front; stopping")
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "ux-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTour() throws {
        guard let tabs = ProcessInfo.processInfo.environment["FB_UX_TOUR"] else { throw XCTSkip("FB_UX_TOUR not provided") }
        startInPortraitOnPhone()
        let app = XCUIApplication()
        app.launch()
        sleep(8)
        for name in tabs.split(separator: ",").map(String.init) {
            openTab(app, name)
            sleep(4)
            capture(app, "\(name)-1")
            app.swipeUp()
            capture(app, "\(name)-2")
            app.swipeDown()
        }
        openTab(app, String(tabs.split(separator: ",")[0]))
        let location = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'location-'")).firstMatch
        if location.waitForExistence(timeout: 5) {
            location.tap()
            sleep(6)
            capture(app, "browser")
        }
    }
}
