@testable import BackupCore
import Foundation
import XCTest

/// Requests from the app, carried out with real restic in a temporary folder.
final class HelperRequestTests: XCTestCase {
    private var temp: URL!
    private var paths: AgentPaths!
    private var source: URL!
    private var service: HelperRequestService!

    override func setUpWithError() throws {
        guard ["/opt/homebrew/bin/restic", "/usr/local/bin/restic"].contains(where: FileManager.default.isExecutableFile(atPath:)) else { throw XCTSkip("restic is not installed") }
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("requests-\(UUID().uuidString)").resolvingSymlinksInPath()
        paths = AgentPaths(home: temp.appendingPathComponent("home"))
        source = temp.appendingPathComponent("My Documents")
        for (path, text) in ["Letters/a[1]*.txt": "one", "Letters/b.txt": "two", "Letters/Old/c.txt": "three", "readme.txt": "four"] {
            let url = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        service = HelperRequestService(paths: paths)
        try service.prepare()
    }

    override func tearDownWithError() throws { if let temp { try? FileManager.default.removeItem(at: temp) } }

    private func send(_ action: HelperRequest.Action) async throws -> HelperResponse {
        let request = HelperRequest(action)
        try AgentPaths.write(request, into: paths.requestsDirectory)
        await service.serve(idle: 0.3, poll: 0.05)
        return try XCTUnwrap(paths.loadResponse(request.id))
    }

    func testCreateBackUpBrowseAndRestoreWithoutTouchingTheOriginals() async throws {
        let added = try await send(.addBackup(name: "My Documents", sourcePath: source.path, storage: .folder(path: temp.appendingPathComponent("drive/Backups").path), hour: 1, minute: 30))
        XCTAssertEqual(added.state, .done, added.message ?? "")
        XCTAssertEqual(added.jobID, "my-documents")
        let ran = try await send(.backUpNow(jobID: "my-documents"))
        XCTAssertEqual(ran.state, .done, ran.message ?? "")
        let listed = try await send(.listVersions(jobID: "my-documents"))
        let version = try XCTUnwrap(listed.versions?.first)
        let letters = source.appendingPathComponent("Letters").path
        let folder = try await send(.listFolder(jobID: "my-documents", versionID: version.id, path: letters))
        XCTAssertEqual(folder.entries?.map(\.name), ["Old", "a[1]*.txt", "b.txt"])
        XCTAssertEqual(folder.entries?.last?.size, 3)

        // The original changed since; a restore must not put it back.
        try "changed".write(to: source.appendingPathComponent("Letters/b.txt"), atomically: true, encoding: .utf8)
        let into = temp.appendingPathComponent("Downloads")
        let restored = try await send(.restore(jobID: "my-documents", versionID: version.id, folder: letters, names: ["a[1]*.txt", "Old"], into: into.path))
        XCTAssertEqual(restored.state, .done, restored.message ?? "")
        XCTAssertEqual(restored.restoredFiles, 2, "only the chosen items, with * and [ taken literally")
        let target = URL(fileURLWithPath: try XCTUnwrap(restored.restoredTo))
        XCTAssertEqual(target.deletingLastPathComponent().path, into.path)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Old/c.txt"), encoding: .utf8), "three")
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("Letters/b.txt"), encoding: .utf8), "changed")

        // A second folder shares the storage and its password.
        let other = temp.appendingPathComponent("Pictures")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let second = try await send(.addBackup(name: "Pictures", sourcePath: other.path, storage: .sameAs(jobID: "my-documents"), hour: 2, minute: 0))
        XCTAssertEqual(second.state, .done, second.message ?? "")
        let duplicate = try await send(.addBackup(name: "Again", sourcePath: other.path, storage: .sameAs(jobID: "my-documents"), hour: 2, minute: 0))
        XCTAssertEqual(duplicate.state, .failed)
        let nested = try await send(.addBackup(name: "Inside", sourcePath: source.path, storage: .folder(path: source.appendingPathComponent("B").path), hour: 2, minute: 0))
        XCTAssertEqual(nested.state, .failed)
        XCTAssertEqual(try paths.loadConfiguration().jobs.map(\.id), ["my-documents", "pictures"])
    }

    func testANewTimeEarlierTodayDoesNotStartABackup() async throws {
        _ = try await send(.addBackup(name: "D", sourcePath: source.path, storage: .folder(path: temp.appendingPathComponent("B").path), hour: 1, minute: 0))
        let runner = BackupRunner(paths: paths, configuration: try paths.loadConfiguration())
        _ = try await runner.run(runner.job("d"), reason: .scheduled)
        let earlier = Calendar.current.dateComponents([.hour, .minute], from: Date().addingTimeInterval(-120))
        let changed = try await send(.setSchedule(jobID: "d", hour: earlier.hour!, minute: earlier.minute!))
        XCTAssertEqual(changed.state, .done, changed.message ?? "")
        let after = BackupRunner(paths: paths, configuration: try paths.loadConfiguration())
        XCTAssertEqual(after.configuration.jobs[0].schedule.minute, earlier.minute)
        XCTAssertTrue(after.planDueJobs(systemEvent: nil, skipping: []).isEmpty)
        let bad = try await send(.setSchedule(jobID: "d", hour: 25, minute: 0))
        XCTAssertEqual(bad.state, .failed)
    }

    func testUnsafeOrStaleRequestsAreIgnored() throws {
        let old = HelperRequest(.backUpNow(jobID: "x"), createdAt: Date().addingTimeInterval(-7200))
        try AgentPaths.write(old, into: paths.requestsDirectory)
        try Data("{}".utf8).write(to: paths.requestsDirectory.appendingPathComponent("broken.json"))
        let good = HelperRequest(.backUpNow(jobID: "x"))
        try JSONEncoder.backup.encode(good).write(to: paths.requestsDirectory.appendingPathComponent("\(UUID().uuidString).json"))
        let outside = temp.appendingPathComponent("outside.json")
        try JSONEncoder.backup.encode(good).write(to: outside)
        try FileManager.default.createSymbolicLink(at: paths.requestsDirectory.appendingPathComponent("\(good.id.uuidString).json"), withDestinationURL: outside)
        XCTAssertEqual(service.takeRequests(), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: paths.requestsDirectory.path), [], "nothing is left to start the helper again")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testRestoreRejectsPathsOutsideTheFolder() async throws {
        let job = BackupJobConfiguration(id: "x", name: "x", sourcePath: source.path, destination: .localRepository(path: temp.path, volumeUUID: "u"), password: .privateFile("p"))
        let runner = BackupRunner(paths: paths, configuration: AgentConfiguration(jobs: [job]))
        for (folder, name) in [("/a", "../b"), ("/a/../b", "c"), ("a", "c"), ("/a", "..")] {
            do {
                _ = try await runner.restoreItems(job, versionID: "4515c748", folder: folder, names: [name], into: temp.path) { _ in }
                XCTFail("\(folder) \(name)")
            } catch BackupError.invalidConfiguration {}
        }
    }

    func testIDsAreNarrowAndUnique() {
        XCTAssertEqual(HelperRequestService.newID("Café — Fotos 2026!", existing: []), "cafe-fotos-2026")
        XCTAssertEqual(HelperRequestService.newID("Docs", existing: ["docs", "docs-2"]), "docs-3")
        XCTAssertEqual(HelperRequestService.newID("日本", existing: []), "backup")
    }
}
