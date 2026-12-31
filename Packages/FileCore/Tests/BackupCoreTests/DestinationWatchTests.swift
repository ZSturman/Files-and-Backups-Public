import XCTest
@testable import BackupCore

final class DestinationWatchTests: XCTestCase {
    func testABriefNetworkLossDoesNotEndTheRun() {
        var watch = DestinationWatch()
        XCTAssertEqual([.present, .unreachable, .unreachable, .present, .unreachable, .unreachable].map { watch.isLost(after: $0) },
                       [false, false, false, false, false, false])
        XCTAssertTrue(watch.isLost(after: .unreachable), "third failure in a row")
    }

    func testAMissingOrDifferentDiskEndsTheRunAtOnce() {
        var watch = DestinationWatch()
        XCTAssertTrue(watch.isLost(after: .missing))
    }

    private func probe(host: String, mount: String, uuid: String) -> DestinationWatch.Probe {
        let paths = AgentPaths(home: FileManager.default.temporaryDirectory.appendingPathComponent("watch-\(UUID().uuidString)"))
        let job = BackupJobConfiguration(id: "p", name: "P", sourcePath: "/s",
                                         destination: .sftpRepository(user: "homepi", host: host, path: mount + "/r", mountPoint: mount, volumeUUID: uuid),
                                         password: .privateFile("p"))
        return BackupRunner(paths: paths, configuration: AgentConfiguration(jobs: [job])).probeDestination(job)
    }

    func testAHostThatDoesNotAnswerIsUnreachableNotMissing() {
        XCTAssertEqual(probe(host: "backup-host.invalid", mount: "/mnt/disk", uuid: "X"), .unreachable)
    }

    /// Read-only, against a real host: FB_WATCH_HOST, FB_WATCH_MOUNT, FB_WATCH_UUID.
    func testRealDisk() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["FB_WATCH_HOST"], let mount = env["FB_WATCH_MOUNT"], let uuid = env["FB_WATCH_UUID"] else { throw XCTSkip("no real host given") }
        XCTAssertEqual(probe(host: host, mount: mount, uuid: uuid), .present)
        XCTAssertEqual(probe(host: host, mount: mount, uuid: "0000-0000"), .missing)
        XCTAssertEqual(probe(host: host, mount: "/mnt", uuid: uuid), .missing)
    }
}
