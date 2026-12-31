import FileCore
import Foundation
import XCTest

final class DownloadQueueTests: XCTestCase {
    private func makeQueue(_ provider: InMemoryProvider, temp: TempDirectory, connectionID: UUID) async -> DownloadQueue {
        let queue = DownloadQueue(storeURL: temp.url.appendingPathComponent("state/downloads.json"),
                                  documentsDirectory: temp.url.appendingPathComponent("Documents")) { requested in
            guard requested == connectionID else { throw FileCoreError.invalidConfiguration("unknown connection") }
            return provider
        }
        await queue.setChunkSize(64 * 1024)
        await queue.setRetryDelays([.milliseconds(10), .milliseconds(10), .milliseconds(10)])
        await queue.setLocalReserve(0)
        return queue
    }

    func testFolderDownloadRecreatesTreeAndKeepsExistingLocalFiles() async throws {
        let provider = InMemoryProvider()
        let files: [String: Data] = [
            "Trip/notes.txt": Data("hello\n".utf8),
            "Trip/Day 1/photo.bin": randomData(300_000, seed: 4),
            "Trip/Day 1/Café ☕️/menu.txt": Data("crème brûlée\n".utf8),
            "Trip/Day 2/empty.dat": Data(),
        ]
        for (path, data) in files { try provider.seedFile(path, data: data) }
        try await provider.createDirectory(RemotePath("Trip/Empty Folder"))
        let temp = try TempDirectory()
        let downloads = temp.url.appendingPathComponent("Documents/Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads.appendingPathComponent("Trip"), withIntermediateDirectories: true)
        let connectionID = UUID()
        let queue = await makeQueue(provider, temp: temp, connectionID: connectionID)

        let job = DownloadJob(connectionID: connectionID, connectionName: "Test", source: try RemotePath("Trip"), isFolder: true,
                              destination: .documents("Downloads"))
        await queue.enqueue(job)
        await queue.waitUntilIdle()

        let jobs = await queue.jobs
        let finished = try XCTUnwrap(jobs.first { $0.id == job.id })
        XCTAssertEqual(finished.state, .complete)
        XCTAssertEqual(finished.resolvedName, "Trip (2)", "an existing local folder is never merged into")
        for (path, data) in files {
            let local = downloads.appendingPathComponent(path.replacingOccurrences(of: "Trip/", with: "Trip (2)/"))
            XCTAssertEqual(try Data(contentsOf: local), data, path)
        }
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloads.appendingPathComponent("Trip (2)/Empty Folder").path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        let leftovers = FileManager.default.enumerator(atPath: downloads.path)?.compactMap { $0 as? String }.filter { $0.hasSuffix(DownloadQueue.partialSuffix) }
        XCTAssertEqual(leftovers, [])
    }

    func testInterruptedDownloadResumesFromSavedOffset() async throws {
        let provider = InMemoryProvider()
        let big = randomData(1_000_000, seed: 7)
        try provider.seedFile("big.bin", data: big)
        let temp = try TempDirectory()
        let connectionID = UUID()
        let queue = await makeQueue(provider, temp: temp, connectionID: connectionID)
        let job = DownloadJob(connectionID: connectionID, connectionName: "Test", source: try RemotePath("big.bin"), isFolder: false,
                              destination: .documents("Downloads"))
        // Suspend (as iOS backgrounding does) after a few chunks.
        await queue.setAfterChunk { _, offset in
            if offset >= 300_000 { Task { await queue.suspendForBackground() } }
        }
        await queue.enqueue(job)
        try await Task.sleep(for: .milliseconds(200))
        await queue.waitUntilIdle()
        let pausedJobs = await queue.jobs
        let paused = try XCTUnwrap(pausedJobs.first?.items.first)
        XCTAssertEqual(paused.state, .paused)
        XCTAssertGreaterThan(paused.bytesReceived, 0)

        // A relaunched queue continues from the persisted offset.
        let relaunched = await makeQueue(provider, temp: temp, connectionID: connectionID)
        let readStart = provider.bytesRead
        await relaunched.resumeAfterInterruption()
        await relaunched.waitUntilIdle()
        let resumedJobs = await relaunched.jobs
        let item = try XCTUnwrap(resumedJobs.first?.items.first)
        XCTAssertEqual(item.state, .complete)
        XCTAssertLessThan(provider.bytesRead - readStart, Int64(big.count), "resumed rather than restarted")
        XCTAssertEqual(try Data(contentsOf: temp.url.appendingPathComponent("Documents/Downloads/big.bin")), big)
    }

    /// After the quick retries run out the transfer waits; once the server is back the next retry finishes it.
    func testLostConnectionIsRetriedButUserPauseIsNot() async throws {
        let provider = InMemoryProvider()
        let data = randomData(200_000, seed: 9)
        try provider.seedFile("a.bin", data: data)
        let temp = try TempDirectory()
        let connectionID = UUID()
        let online = OnlineFlag()
        let queue = DownloadQueue(storeURL: temp.url.appendingPathComponent("state/downloads.json"),
                                  documentsDirectory: temp.url.appendingPathComponent("Documents")) { _ in
            guard online.value else { throw FileCoreError.unreachable("server is away") }
            return provider
        }
        await queue.setRetryDelays([.milliseconds(5)])
        await queue.setLocalReserve(0)
        await queue.enqueue(DownloadJob(connectionID: connectionID, connectionName: "Test", source: try RemotePath("a.bin"), isFolder: false,
                                        destination: .documents("Downloads")))
        await queue.waitUntilIdle()
        var job = await queue.jobs[0]
        XCTAssertEqual(job.pauseReason, .connectionLost)
        await queue.retryLostConnections()
        await queue.waitUntilIdle()
        job = await queue.jobs[0]
        XCTAssertEqual(job.pauseReason, .connectionLost, "still away: waits again")

        online.value = true
        await queue.pause(job.id)
        await queue.retryLostConnections()
        await queue.waitUntilIdle()
        job = await queue.jobs[0]
        XCTAssertEqual(job.state, .paused, "paused by the user: left alone")
        await queue.resume(job.id)
        await queue.waitUntilIdle()
        XCTAssertEqual(try Data(contentsOf: temp.url.appendingPathComponent("Documents/Downloads/a.bin")), data)
    }

    func testReturningServerIsNoticedWithoutTheUser() async throws {
        let provider = InMemoryProvider()
        let data = randomData(200_000, seed: 10)
        try provider.seedFile("b.bin", data: data)
        let temp = try TempDirectory()
        let online = OnlineFlag()
        let queue = DownloadQueue(storeURL: temp.url.appendingPathComponent("state/downloads.json"),
                                  documentsDirectory: temp.url.appendingPathComponent("Documents")) { _ in
            guard online.value else { throw FileCoreError.unreachable("server is away") }
            return provider
        }
        await queue.setRetryDelays([.milliseconds(5)])
        await queue.setLocalReserve(0)
        await queue.enqueue(DownloadJob(connectionID: UUID(), connectionName: "Test", source: try RemotePath("b.bin"), isFolder: false,
                                        destination: .documents("Downloads")))
        await queue.waitUntilIdle()
        online.value = true
        await queue.retryLostConnections()
        await queue.waitUntilIdle()
        let state = await queue.jobs[0].state
        XCTAssertEqual(state, .complete)
        XCTAssertEqual(try Data(contentsOf: temp.url.appendingPathComponent("Documents/Downloads/b.bin")), data)
    }

    func testNotEnoughLocalSpaceFailsBeforeWritingAnything() async throws {
        let provider = InMemoryProvider()
        try provider.seedFile("big.bin", data: randomData(10_000, seed: 1))
        let temp = try TempDirectory()
        let connectionID = UUID()
        let queue = await makeQueue(provider, temp: temp, connectionID: connectionID)
        await queue.setLocalReserve(Int64.max / 2)
        let job = DownloadJob(connectionID: connectionID, connectionName: "Test", source: try RemotePath("big.bin"), isFolder: false,
                              destination: .documents("Downloads"))
        await queue.enqueue(job)
        await queue.waitUntilIdle()
        let failedJobs = await queue.jobs
        let failed = try XCTUnwrap(failedJobs.first)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertTrue(failed.failureReason?.contains("free for the download") == true, failed.failureReason ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.url.appendingPathComponent("Documents/Downloads/big.bin").path))
    }

    func testPlannerTotalsFolderSize() async throws {
        let provider = InMemoryProvider()
        try provider.seedFile("A/one.bin", data: randomData(1_000))
        try provider.seedFile("A/B/two.bin", data: randomData(2_500))
        let plan = try await DownloadPlanner.plan(RemoteItem(path: try RemotePath("A"), isDirectory: true, size: nil, modified: nil), provider: provider)
        XCTAssertEqual(plan.totalBytes, 3_500)
        XCTAssertEqual(plan.directories, ["B"])
        XCTAssertEqual(plan.items.map(\.relativePath), ["B/two.bin", "one.bin"])
    }
}

final class LocationSyncTests: XCTestCase {
    func testMergeAddsUpdatesAndRemovesOnlyPreviouslySeenLocations() {
        var synced = ConnectionProfile(kind: .homeServices, name: "Pi", baseURL: "https://pi.example.ts.net:8443")
        synced.iCloudSync = true
        var renamed = synced
        renamed.name = "Homepi Lab"
        let stale = { () -> ConnectionProfile in var p = ConnectionProfile(kind: .smb, name: "Old NAS", host: "nas.local"); p.iCloudSync = true; return p }()
        let notYetDelivered = { () -> ConnectionProfile in var p = ConnectionProfile(kind: .sftp, name: "Studio", host: "studio"); p.iCloudSync = true; return p }()
        let localOnly = ConnectionProfile(kind: .webDAV, name: "Work", baseURL: "https://dav.example.com")
        let fromAnotherDevice = SyncedLocation(profile: ConnectionProfile(kind: .smb, name: "Mac Share", host: "mac.local"), secret: "pw")

        let plan = LocationSyncMerge.plan(
            local: [synced, stale, notYetDelivered, localOnly], localSecrets: { _ in "token" },
            remote: [SyncedLocation(profile: renamed, secret: "token"), fromAnotherDevice],
            previouslySeen: [synced.id, stale.id])
        XCTAssertEqual(plan.add.map(\.profile.name), ["Mac Share"])
        XCTAssertEqual(plan.update.map(\.profile.name), ["Homepi Lab"])
        XCTAssertEqual(plan.remove, [stale.id], "a location iCloud has not delivered yet is kept")

        // A location this device created is never deleted because it vanished
        // from iCloud (withdrawn elsewhere, iCloud Keychain off); it is unshared.
        let mine = LocationSyncMerge.plan(local: [synced], localSecrets: { _ in "token" }, remote: [],
                                          previouslySeen: [synced.id], sharedFromHere: [synced.id])
        XCTAssertEqual(mine.remove, [])
        XCTAssertEqual(mine.unshare, [synced.id])
    }

    func testNetworkRouteRecognizesTailscaleAndLocalAddresses() {
        XCTAssertEqual(NetworkRoute(host: "homepi.example-tailnet.ts.net"), .tailscale)
        XCTAssertEqual(NetworkRoute(host: "100.64.0.10"), .tailscale)
        XCTAssertEqual(NetworkRoute(host: "192.168.1.20"), .localNetwork)
        XCTAssertEqual(NetworkRoute(host: "studio.local"), .localNetwork)
        XCTAssertEqual(NetworkRoute(host: "nas.example.com"), .internet)
        XCTAssertEqual(ConnectionProfile(kind: .homeServices, name: "Pi", baseURL: "https://homepi.example-tailnet.ts.net:8443").networkRoute, .tailscale)
    }

    func testUsageParsesAllocationsAndOwners() throws {
        let json: [String: Any] = [
            "total_bytes": 5_000, "free_bytes": 2_000, "measured_at": "2026-11-18T14:00:00Z", "allocatable_bytes": 2_500,
            "categories": [
                ["id": "files", "name": "Files", "owner": "files-backups", "used_bytes": 100, "limit_bytes": 500, "policy": "reject_when_full"],
                ["id": "recordings", "name": "Camera recordings", "owner": "camera-monitor", "used_bytes": 800, "limit_bytes": 2_000, "policy": "delete_oldest"],
                ["id": "backups", "name": "Backups", "owner": "files-backups", "used_bytes": 1_200, "policy": "delete_oldest",
                 "parts": [["id": "companion", "name": "Mac backups", "used_bytes": 1_000]]],
            ],
            "allocations": ["files": ["limit_bytes": 500, "used_bytes": 100, "policy": "reject_when_full"],
                            "backups": ["limit_bytes": NSNull(), "used_bytes": 1_200, "policy": "delete_oldest"]],
        ]
        let usage = try XCTUnwrap(HomeServicesProvider.parseUsage(json))
        XCTAssertEqual(usage.usedBytes, 3_000)
        XCTAssertEqual(usage.files?.availableBytes, 400)
        XCTAssertNil(usage.backups?.limitBytes)
        XCTAssertEqual(usage.categories.first { $0.id == "recordings" }?.belongsToFilesBackups, false)
        XCTAssertEqual(usage.categories.first { $0.id == "backups" }?.parts.first?.usedBytes, 1_000)
        XCTAssertEqual(usage.allocatableBytes, 2_500)
    }
}

final class OnlineFlag: @unchecked Sendable {
    private var online = false
    private let lock = NSLock()
    var value: Bool {
        get { lock.withLock { online } }
        set { lock.withLock { online = newValue } }
    }
}
