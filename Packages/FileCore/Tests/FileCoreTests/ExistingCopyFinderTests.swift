import FileCore
import XCTest

/// Duplicate prevention for copy-style backups (Phone Backup): a file counts as
/// already backed up only when an identical copy (size and SHA-256) is there.
final class ExistingCopyFinderTests: XCTestCase {
    private let folder = try! RemotePath("Device Backups/iPhone/Photos/2026/11")
    private var temp: TempDirectory!

    override func setUpWithError() throws { temp = try TempDirectory() }
    override func tearDown() { temp = nil }

    private func local(_ data: Data) throws -> URL {
        try temp.file("export/IMG_0001.HEIC", data)
    }

    func testIdenticalCopyIsFound() async throws {
        let provider = InMemoryProvider()
        let data = randomData(300_000, seed: 2)
        try provider.seedFile("Device Backups/iPhone/Photos/2026/11/IMG_0001.HEIC", data: data)
        let found = try await ExistingCopyFinder(provider: provider).existingCopy(of: try local(data), named: "IMG_0001.HEIC", in: folder)
        XCTAssertEqual(found, try folder.appending("IMG_0001.HEIC"))
    }

    func testSameNameAndSizeWithDifferentContentIsNotACopy() async throws {
        let provider = InMemoryProvider()
        try provider.seedFile("Device Backups/iPhone/Photos/2026/11/IMG_0001.HEIC", data: randomData(300_000, seed: 3))
        let found = try await ExistingCopyFinder(provider: provider)
            .existingCopy(of: try local(randomData(300_000, seed: 4)), named: "IMG_0001.HEIC", in: folder)
        XCTAssertNil(found, "a different photo with the same name and size must still be backed up")
    }

    func testKeepBothCopyIsFound() async throws {
        let provider = InMemoryProvider()
        let data = randomData(120_000, seed: 5)
        try provider.seedFile("Device Backups/iPhone/Photos/2026/11/IMG_0001.HEIC", data: randomData(120_000, seed: 6))
        try provider.seedFile("Device Backups/iPhone/Photos/2026/11/IMG_0001 (2).HEIC", data: data)
        let found = try await ExistingCopyFinder(provider: provider).existingCopy(of: try local(data), named: "IMG_0001.HEIC", in: folder)
        XCTAssertEqual(found, try folder.appending("IMG_0001 (2).HEIC"))
    }

    func testDifferentSizeIsNotACopyAndIsNotReadBack() async throws {
        let provider = InMemoryProvider()
        try provider.seedFile("Device Backups/iPhone/Photos/2026/11/IMG_0001.HEIC", data: randomData(200_000, seed: 7))
        let found = try await ExistingCopyFinder(provider: provider)
            .existingCopy(of: try local(randomData(200_001, seed: 7)), named: "IMG_0001.HEIC", in: folder)
        XCTAssertNil(found)
        XCTAssertEqual(provider.bytesRead, 0, "only same-size candidates are read back")
    }

    func testMissingFolderHasNoCopies() async throws {
        let found = try await ExistingCopyFinder(provider: InMemoryProvider())
            .existingCopy(of: try local(randomData(10, seed: 1)), named: "IMG_0001.HEIC", in: folder)
        XCTAssertNil(found)
    }

    func testEmptyFileMatchesEmptyCopy() async throws {
        let provider = InMemoryProvider()
        try provider.seedFile("Device Backups/iPhone/Photos/2026/11/IMG_0001.HEIC", data: Data())
        let found = try await ExistingCopyFinder(provider: provider).existingCopy(of: try local(Data()), named: "IMG_0001.HEIC", in: folder)
        XCTAssertNotNil(found)
    }

    /// An upload interrupted mid-file leaves only an unpublished partial: it is not
    /// a copy, so the next run sends the file. Once the resumed upload completes,
    /// the published file is recognised and nothing is sent twice.
    func testInterruptedUploadIsNotACopyUntilPublished() async throws {
        let provider = InMemoryProvider()
        let harness = try QueueHarness(provider: provider)
        let data = randomData(600_000, seed: 8)
        let source = try harness.temp.file("in/IMG_0002.HEIC", data)
        let job = try harness.filesJob([source])
        let first = await harness.makeQueue()
        await first.setAfterChunk { _, offset in
            if offset >= 192 * 1024 { Task { await first.suspendForBackground() } }
        }
        await first.enqueue(job)
        try await Task.sleep(for: .milliseconds(200))
        await first.waitUntilIdle()
        let paused = await first.job(job.id)
        XCTAssertEqual(paused?.state, .paused)
        XCTAssertEqual(paused?.isUnfinished, true, "a backup run waits for this job instead of sending the file again")
        let early = try await ExistingCopyFinder(provider: provider).existingCopy(of: source, named: "IMG_0002.HEIC", in: .root)
        XCTAssertNil(early, "a partial upload is never mistaken for a backed-up file")

        let relaunched = await harness.makeQueue()
        await relaunched.resumeAfterInterruption()
        await relaunched.waitUntilIdle()
        let done = await relaunched.job(job.id)
        XCTAssertEqual(done?.state, .complete)
        XCTAssertEqual(done?.isUnfinished, false)
        let found = try await ExistingCopyFinder(provider: provider).existingCopy(of: source, named: "IMG_0002.HEIC", in: .root)
        XCTAssertEqual(found, try RemotePath("IMG_0002.HEIC"))
        let names = try await provider.list(.root).map(\.name)
        XCTAssertEqual(names.filter { $0.hasPrefix("IMG_0002") }, ["IMG_0002.HEIC"], "one copy, no keep-both duplicate")
    }

    func testUserPausedJobIsNotWaitedFor() throws {
        let staged = TransferJob(connectionID: UUID(), connectionName: "Pi · Phone Backup", destination: .root, rootFolderName: nil,
                                 directories: [], items: [], verifyContents: true)
        var job = staged
        job.pauseReason = .user
        XCTAssertFalse(job.isUnfinished)
        job.pauseReason = .system
        XCTAssertEqual(job.state, .paused)
        XCTAssertTrue(job.isUnfinished)
    }
}
