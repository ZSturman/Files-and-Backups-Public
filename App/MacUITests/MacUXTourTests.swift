import XCTest

/// Read-only walk through the Mac app's main screens with its real saved state,
/// for before/after UX reviews. Skipped unless FB_UX_TOUR=1. Never clicks an action.
final class MacUXTourTests: XCTestCase {
    private func capture(_ app: XCUIApplication, _ name: String) {
        sleep(1)
        let attachment = XCTAttachment(image: windowImage(app.windows.firstMatch))
        attachment.name = "ux-mac-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTour() throws {
        guard let screens = ProcessInfo.processInfo.environment["FB_UX_TOUR"] else { throw XCTSkip("FB_UX_TOUR not provided") }
        for name in screens.split(separator: ",").map(String.init) {
            let app = XCUIApplication()
            app.launchArguments = ["-FBInitialTab", name]
            app.launch()
            app.activate()
            XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20))
            sleep(6)
            capture(app, name)
            app.terminate()
        }
    }
}
