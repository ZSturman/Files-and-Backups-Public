@testable import BackupCore
import Foundation
import XCTest

/// The scheduler with several jobs on one repository. A stand-in for restic
/// records what was run and moves a simulated clock forward, so hours of
/// backups take milliseconds. Nothing outside a temporary folder is touched.
final class QueueTests: XCTestCase {
    private var temp: URL!
    private var paths: AgentPaths!
    private var calendar = Calendar(identifier: .gregorian)

    override func setUpWithError() throws {
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)")
        paths = AgentPaths(home: temp.appendingPathComponent("home"))
        try paths.prepare()
        for folder in ["repository", "source"] {
            try FileManager.default.createDirectory(at: temp.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: paths.secretsDirectory.appendingPathComponent("p").path, contents: Data("fixture\n".utf8), attributes: [.posixPermissions: 0o600])
        // $T/clock: simulated time. $T/minutes-<tag>: how long that backup takes.
        // $T/fail-<tag>: that backup fails (the file is removed by the test).
        try write("restic", """
        #!/bin/bash
        T="\(temp.path)"
        advance() { echo $(( $(cat "$T/clock") + $1 * 60 )) > "$T/clock"; }
        if [[ "$*" == *" backup "* || "$1" == backup ]]; then
          tag=$(echo "$*" | sed -E 's/.*job-([a-z0-9-]+).*/\\1/')
          if [[ -e "$T/busy" ]]; then echo "overlap $tag" >> "$T/log"; fi
          touch "$T/busy"; echo "backup $tag" >> "$T/log"
          [[ -e "$T/hold" ]] && sleep 1.5
          if [[ -e "$T/long" ]]; then trap 'rm -f "$T/busy"; exit 130' INT; for i in $(seq 100); do sleep 0.1; done; fi
          advance $(cat "$T/minutes-$tag" 2>/dev/null || echo 1)
          rm -f "$T/busy"
          if [[ -e "$T/fail-$tag" ]]; then echo "network lost" >&2; exit 1; fi
          echo '{"message_type":"summary","snapshot_id":"4515c74846f53f1e","total_files_processed":1,"total_bytes_processed":1}'
        elif [[ "$1" == check ]]; then echo "check" >> "$T/log"; advance 35; echo "no errors were found"
        else echo "$1" >> "$T/log"; fi
        """)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: temp.appendingPathComponent("restic").path)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    private func write(_ name: String, _ text: String) throws {
        try text.write(to: temp.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func setClock(_ iso: String) throws {
        try write("clock", "\(Int(ISO8601DateFormatter().date(from: iso)!.timeIntervalSince1970))")
    }

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private var log: [String] {
        ((try? String(contentsOf: temp.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    /// The log without housekeeping commands.
    private var work: [String] { log.filter { $0.hasPrefix("backup") || $0 == "check" || $0.hasPrefix("overlap") } }

    private func job(_ id: String, _ hour: Int, _ minute: Int = 0) throws -> BackupJobConfiguration {
        BackupJobConfiguration(id: id, name: id, sourcePath: temp.appendingPathComponent("source").path,
                               destination: .localRepository(path: temp.appendingPathComponent("repository").path, volumeUUID: try VolumeIdentity.of(path: temp.path).uuid),
                               password: .privateFile("p"), schedule: DailySchedule(hour: hour, minute: minute))
    }

    private func runner(_ jobs: [BackupJobConfiguration]) -> BackupRunner {
        let runner = BackupRunner(paths: paths, configuration: AgentConfiguration(jobs: jobs, resticPath: temp.appendingPathComponent("restic").path))
        let clock = temp.appendingPathComponent("clock")
        runner.now = { Date(timeIntervalSince1970: TimeInterval((try? String(contentsOf: clock, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0)) }
        runner.calendar = calendar
        runner.networkCost = { NetworkCost.Snapshot(isExpensive: false, isConstrained: false, isSatisfied: true) }
        runner.repositoryPollInterval = 0.05
        return runner
    }

    /// Marks jobs as backed up yesterday evening, with a recent check.
    private func seed(_ jobs: [BackupJobConfiguration], success: String, check: String?) {
        for job in jobs {
            var status = JobStatus(jobID: job.id, jobName: job.name)
            status.state = .succeeded
            status.scheduler.lastScheduledSuccessAt = date(success)
            status.scheduler.lastSuccessAt = date(success)
            status.scheduler.lastHandledSlot = job.schedule.mostRecentSlot(atOrBefore: date(success), calendar: calendar)
            status.scheduler.destinationWasAvailable = true
            status.lastCheckAt = check.map(date)
            StatusStore(paths: paths).save(status)
        }
    }

    /// December 30–31, 2026: five jobs half an hour apart, each followed by
    /// its own long integrity check, on a Mac that stayed awake. Jobs whose
    /// hour of grace ran out waited until the next day.
    func testJobsDelayedForHoursByOtherJobsStillRunInTheSameTick() async throws {
        let jobs = [try job("workspace", 2), try job("documents", 2, 30), try job("pictures", 3), try job("downloads", 3, 20), try job("desktop", 3, 30)]
        seed(jobs, success: "2026-12-30T12:00:00Z", check: nil)
        for id in ["workspace", "documents", "pictures"] { try write("minutes-\(id)", "70") }
        try setClock("2026-12-31T10:00:10Z") // 02:00 PST
        let runner = runner(jobs)
        await runner.tick(systemEvent: nil)

        XCTAssertEqual(work, ["backup workspace", "backup documents", "backup pictures", "backup downloads", "backup desktop", "check"],
                       "every job ran once, in slot order, and one check followed for the shared repository")
        for job in jobs {
            let status = runner.status(job)
            XCTAssertEqual(status.state, .succeeded)
            XCTAssertNil(status.queuedAt)
            XCTAssertEqual(status.lastCheckPassed, true, "the check covers every job in the repository")
        }
        XCTAssertEqual(runner.status(jobs[0]).history?.first?.lateBy, nil)
        XCTAssertGreaterThan(runner.status(jobs[4]).history?.first?.lateBy ?? 0, 3600, "a late start is recorded")
        await runner.tick(systemEvent: nil)
        XCTAssertEqual(work.count, 6, "nothing runs twice")
    }

    func testDueJobsAreShownAsQueuedBeforeTheyStart() async throws {
        let jobs = [try job("a", 2), try job("b", 2)]
        seed(jobs, success: "2026-12-30T10:05:00Z", check: "2026-12-30T10:05:00Z")
        try setClock("2026-12-31T10:00:10Z")
        let runner = runner(jobs)
        XCTAssertEqual(runner.planDueJobs(systemEvent: nil, skipping: []).map(\.job.id), ["a", "b"])
        XCTAssertNotNil(runner.status(jobs[1]).queuedAt)
        XCTAssertEqual(runner.status(jobs[1]).state, .succeeded, "the last outcome stays readable for older apps")
        // The process dies here. A new one must still see both as due.
        XCTAssertEqual(self.runner(jobs).planDueJobs(systemEvent: nil, skipping: []).count, 2)
    }

    /// Mac awake but the disk or network was missing for hours.
    func testASlotMissedForHoursStaysDueWithoutWakeOrReconnect() {
        var state = SchedulerState()
        state.lastHandledSlot = date("2026-12-30T10:00:00Z")
        state.lastScheduledSuccessAt = date("2026-12-30T22:00:00Z") // 16 h ago: not "old"
        state.destinationWasAvailable = true
        let (decision, after) = Scheduler.decide(now: date("2026-12-31T14:00:00Z"), schedule: .default, state: state, systemEvent: nil, destinationAvailable: true, calendar: calendar)
        XCTAssertEqual(decision, .run(.catchUp, slot: nil))
        XCTAssertEqual(after.lastHandledSlot, date("2026-12-31T10:00:00Z"))
    }

    func testASlotCoveredByALaterBackupIsNotRunAgain() {
        var state = SchedulerState()
        state.lastHandledSlot = date("2026-12-29T10:00:00Z")
        state.lastScheduledSuccessAt = date("2026-12-31T11:00:00Z")
        let (decision, _) = Scheduler.decide(now: date("2026-12-31T14:00:00Z"), schedule: .default, state: state, systemEvent: nil, destinationAvailable: true, calendar: calendar)
        guard case .wait = decision else { return XCTFail("\(decision)") }
    }

    /// The old rule only retried 24 hours after the last success.
    func testAFailedSlotIsRetriedEvenIfYesterdaysBackupIsRecentAndEveryDayGetsItsOwnRetries() {
        var state = SchedulerState()
        state.lastHandledSlot = date("2026-12-31T10:00:00Z")
        state.lastScheduledSuccessAt = date("2026-12-30T22:00:00Z")
        for _ in 0..<4 { state = Scheduler.record(success: false, reason: .scheduled, snapshotID: nil, finishedAt: date("2026-12-31T10:05:00Z"), state: state) }
        func decide(_ iso: String) -> (ScheduleDecision, SchedulerState) {
            Scheduler.decide(now: date(iso), schedule: .default, state: state, systemEvent: nil, destinationAvailable: true, calendar: calendar)
        }
        guard case .wait = decide("2026-12-31T20:00:00Z").0 else { return XCTFail("bounded") }
        state = decide("2027-01-01T10:00:05Z").1
        state = Scheduler.record(success: false, reason: .scheduled, snapshotID: nil, finishedAt: date("2027-01-01T10:05:00Z"), state: state)
        XCTAssertEqual(decide("2027-01-01T10:21:00Z").0, .run(.retry, slot: nil))
        XCTAssertEqual(state.consecutiveFailures, 5)
    }

    func testAnInterruptedRunIsRetriedOnceAndManualOnesAreNot() async throws {
        let scheduled = try job("night", 2), manual = try job("manual", 2)
        seed([scheduled, manual], success: "2026-12-30T10:05:00Z", check: "2026-12-30T10:05:00Z")
        for (job, reason) in [(scheduled, RunReason.scheduled), (manual, .manual)] {
            var status = StatusStore(paths: paths).load(job)
            status.state = .running
            status.reason = reason
            status.runID = "run-\(job.id)"
            status.startedAt = date("2026-12-31T10:00:00Z")
            status.heartbeatAt = date("2026-12-31T10:10:00Z")
            status.scheduler.lastHandledSlot = date("2026-12-31T10:00:00Z")
            StatusStore(paths: paths).save(status)
        }
        // One minute after the crash: the heartbeat is fresh but nobody holds the lock.
        try setClock("2026-12-31T10:11:00Z")
        let runner = runner([scheduled, manual])
        await runner.tick(systemEvent: nil)
        XCTAssertEqual(work, [], "the retry waits its 15 minutes")
        XCTAssertEqual(runner.status(scheduled).state, .interrupted)
        XCTAssertEqual(runner.status(scheduled).scheduler.slotFailures, 1)
        try setClock("2026-12-31T10:26:00Z")
        await runner.tick(systemEvent: nil)
        XCTAssertEqual(work, ["backup night"])
        XCTAssertTrue(log.contains("unlock"), "a lock left by the interrupted run is cleared first")
        XCTAssertEqual(runner.status(scheduled).history?.map(\.state), [.succeeded, .interrupted])
    }

    func testAManualRunWaitsForAnotherBackupOnTheSameRepository() async throws {
        let first = try job("first", 2), second = try job("second", 3)
        try setClock("2026-12-31T20:00:00Z")
        try write("hold", "")
        let one = runner([first, second]), two = runner([first, second])
        async let a = one.run(first, reason: .manual)
        try await Task.sleep(for: .milliseconds(500))
        async let b = two.run(second, reason: .manual)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNotNil(two.status(second).queuedAt)
        let results = try await (a, b)
        XCTAssertEqual([results.0.state, results.1.state], [.succeeded, .succeeded])
        XCTAssertNil(results.1.queuedAt)
        XCTAssertFalse(log.contains { $0.hasPrefix("overlap") })
    }

    func testGivingUpOnABusyRepositoryIsReported() async throws {
        let job = try job("only", 2)
        try setClock("2026-12-31T20:00:00Z")
        let runner = runner([job])
        runner.repositoryWaitLimit = 0.1
        let holder = try JobLock(url: paths.repositoryLockFile(for: job.destination))
        defer { holder.release() }
        do {
            _ = try await runner.run(job, reason: .manual)
            XCTFail("expected a busy repository")
        } catch BackupError.repositoryBusy {}
        XCTAssertNil(runner.status(job).queuedAt)
    }

    func testAFailureDoesNotStopTheOtherJobsAndIsRetried() async throws {
        let jobs = [try job("bad", 2), try job("good", 2)]
        seed(jobs, success: "2026-12-30T10:05:00Z", check: "2026-12-30T10:05:00Z")
        try write("fail-bad", "")
        try setClock("2026-12-31T10:00:05Z")
        let runner = runner(jobs)
        await runner.tick(systemEvent: nil)
        XCTAssertEqual(work, ["backup bad", "backup good"])
        XCTAssertEqual(runner.status(jobs[0]).state, .failed)
        try FileManager.default.removeItem(at: temp.appendingPathComponent("fail-bad"))
        try setClock("2026-12-31T10:20:00Z")
        await runner.tick(systemEvent: nil)
        XCTAssertEqual(work, ["backup bad", "backup good", "backup bad"])
        XCTAssertEqual(runner.status(jobs[0]).state, .succeeded)
    }

    func testStoppingABackupIsNotAFailureAndIsNotRetried() async throws {
        let job = try job("only", 2)
        seed([job], success: "2026-12-30T10:05:00Z", check: "2026-12-30T10:05:00Z")
        try setClock("2026-12-31T10:00:05Z")
        try write("long", "")
        let runner = runner([job])
        async let tick: Void = runner.tick(systemEvent: nil)
        try await Task.sleep(for: .milliseconds(700))
        FileManager.default.createFile(atPath: paths.cancelFile(for: "only").path, contents: nil)
        await tick
        let status = runner.status(job)
        XCTAssertEqual(status.state, .interrupted)
        XCTAssertEqual(status.scheduler.slotFailures, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cancelFile(for: "only").path))
        try setClock("2026-12-31T10:30:00Z")
        await runner.tick(systemEvent: nil)
        XCTAssertEqual(work, ["backup only"])
        XCTAssertEqual(runner.status(job).history?.count, 1)
    }

    func testListingDoesNotTouchTheStatusOfARunningBackup() async throws {
        let job = try job("only", 2)
        var status = JobStatus(jobID: job.id, jobName: job.name)
        status.state = .running
        status.pid = 42
        StatusStore(paths: paths).save(status)
        let before = try Data(contentsOf: paths.statusFile(for: job.id))
        try setClock("2026-12-31T20:00:00Z")
        _ = try? await runner([job]).snapshots(job)
        XCTAssertEqual(try Data(contentsOf: paths.statusFile(for: job.id)), before)
    }

    func testTheCompanionRecordsThatItIsAlive() async throws {
        try setClock("2026-12-31T20:00:00Z")
        await runner([]).tick(systemEvent: nil)
        XCTAssertEqual(paths.loadAgentState()?.lastTickAt, date("2026-12-31T20:00:00Z"))
    }

    func testAClockThatWasAheadDoesNotBlockBackups() {
        var state = SchedulerState()
        state.lastHandledSlot = date("2027-06-01T09:00:00Z")
        state.lastScheduledSuccessAt = date("2027-06-01T09:05:00Z")
        let (decision, _) = Scheduler.decide(now: date("2026-12-31T10:00:05Z"), schedule: .default, state: state, systemEvent: nil, destinationAvailable: true, calendar: calendar)
        XCTAssertEqual(decision, .run(.scheduled, slot: date("2026-12-31T10:00:00Z")))
    }
}
