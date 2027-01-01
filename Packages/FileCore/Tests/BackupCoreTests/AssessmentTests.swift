@testable import BackupCore
import XCTest

final class AssessmentTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let pi = BackupDestination.sftpRepository(user: "u", host: "pi.example", path: "/mnt/b/repo", mountPoint: "/mnt/b", volumeUUID: "X")

    private func job(_ destination: BackupDestination? = nil, enabled: Bool = true) -> BackupJobConfiguration {
        BackupJobConfiguration(id: "docs", name: "Documents", sourcePath: "/Users/me/Documents", destination: destination ?? pi, password: .privateFile("p"), enabled: enabled)
    }

    private func status(_ state: JobRunState, successAgo: TimeInterval? = 3600, message: String? = nil) -> JobStatus {
        var status = JobStatus(jobID: "docs", jobName: "Documents")
        status.state = state
        status.message = message
        status.scheduler.lastSuccessAt = successAgo.map { now.addingTimeInterval(-$0) }
        return status
    }

    private func condition(_ status: JobStatus?, enabled: Bool = true, helper: Bool = true) -> BackupAssessment.Condition {
        BackupAssessment.evaluate(job(enabled: enabled), status: status, helperRunning: helper, now: now).condition
    }

    func testEveryStateHasOneAnswer() {
        XCTAssertEqual(condition(status(.succeeded)), .upToDate)
        XCTAssertEqual(condition(status(.succeeded, successAgo: 30 * 3600)), .late)
        XCTAssertEqual(condition(nil), .neverRun)
        XCTAssertEqual(condition(status(.succeeded), enabled: false), .off)
        XCTAssertEqual(condition(status(.succeeded, message: "Snapshot created, but some source files could not be read.")), .incomplete)
        XCTAssertEqual(condition(status(.blocked, message: "Backup destination unavailable: a different disk is mounted on pi.")), .failed(reason: .wrongDrive))
        XCTAssertEqual(condition(status(.failed, message: "Backup destination unavailable: pi timed out.")), .failed(reason: .storageUnreachable))
    }

    func testWaitingAndRunningComeBeforeOlderOutcomes() {
        var queued = status(.failed)
        queued.queuedAt = now
        XCTAssertEqual(condition(queued), .waiting(since: now))
        var running = status(.running)
        running.heartbeatAt = now
        running.progress = JobProgress(percentDone: 0.4)
        XCTAssertEqual(condition(running, helper: false), .running(percent: 0.4))
        running.heartbeatAt = now.addingTimeInterval(-3600)
        XCTAssertEqual(condition(running), .failed(reason: .interrupted))
    }

    /// A good last result must not look healthy once nothing starts backups.
    func testStoppedHelperIsNeverShownAsUpToDate() {
        XCTAssertEqual(condition(status(.succeeded), helper: false), .helperStopped)
        var agent = AgentState()
        agent.lastTickAt = now.addingTimeInterval(-2 * 3600)
        XCTAssertFalse(BackupAssessment.helperIsRunning(agent, statuses: [], now: now))
        XCTAssertFalse(BackupAssessment.helperIsRunning(nil, statuses: [status(.succeeded)], now: now))
        agent.activity = "checking"
        agent.activityStartedAt = now.addingTimeInterval(-2 * 3600)
        XCTAssertTrue(BackupAssessment.helperIsRunning(agent, statuses: [], now: now))
        agent = AgentState()
        agent.lastTickAt = now.addingTimeInterval(-900)
        XCTAssertTrue(BackupAssessment.helperIsRunning(agent, statuses: [], now: now))
    }

    func testIndependence() {
        XCTAssertEqual(pi.independence(ofSource: "/Users/me/Documents"), .otherDevice)
        XCTAssertEqual(BackupDestination.localRepository(path: "/Users/me/Backups", volumeUUID: "").independence(ofSource: "/Users/me/Documents"), .sameDrive)
        XCTAssertEqual(BackupDestination.localRepository(path: "/Volumes/Spare/B", volumeUUID: "").independence(ofSource: "/Users/me/Documents"), .otherDrive)
        XCTAssertEqual(BackupDestination.localRepository(path: "/Volumes/Spare/B", volumeUUID: "").independence(ofSource: "/Volumes/Spare/Photos"), .sameDrive)
        XCTAssertEqual(pi.placeName, "pi")
        XCTAssertEqual(BackupDestination.localRepository(path: "/Volumes/Spare/B", volumeUUID: "").placeName, "Spare")
    }
}
