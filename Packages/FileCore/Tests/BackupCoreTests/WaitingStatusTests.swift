import XCTest
@testable import BackupCore

/// December 28: the Mac was on a metered network at 02:24. Hours after it was
/// back on Wi-Fi the status still said it was waiting for one.
final class WaitingStatusTests: XCTestCase {
    private func waiting(_ message: String, state: JobRunState = .blocked) -> JobStatus {
        var status = JobStatus(jobID: "job", jobName: "Job")
        status.state = state
        status.message = message
        return status
    }

    func testAnEndedWaitShowsTheLastSuccessAgain() {
        var status = waiting("Waiting for an unmetered network (hotspot or cellular). Run manually to back up now.")
        status.scheduler.lastSuccessAt = Date()
        status.endWaiting()
        XCTAssertEqual(status.state, .succeeded)
        XCTAssertNil(status.message)
    }

    func testAnEndedWaitDoesNotHideAFailureOrInventASuccess() {
        var failed = waiting("Waiting for the backup destination to be connected.")
        failed.scheduler.lastSuccessAt = Date()
        failed.scheduler.consecutiveFailures = 1
        failed.endWaiting()
        XCTAssertEqual(failed.state, .failed)

        var never = waiting("Waiting for the backup destination to be connected.")
        never.endWaiting()
        XCTAssertEqual(never.state, .idle)
    }

    func testTheResultOfARunIsKept() {
        var status = waiting("Backup destination unavailable: the backup destination disappeared during the run.")
        status.endWaiting()
        XCTAssertEqual(status.state, .blocked)
        XCTAssertNotNil(status.message)
    }
}
