#if os(macOS)
import FileCore
import Foundation
import XCTest

/// Most USB drives are exFAT, which cannot rename exclusively. Uses a small
/// disk image, never a real drive.
final class ExFATDiskTests: XCTestCase {
    private var folder: URL!
    private var mount: URL { folder.appendingPathComponent("disk", isDirectory: true) }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("fb-exfat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let image = folder.appendingPathComponent("disk.dmg").path
        guard hdiutil(["create", "-size", "40m", "-fs", "ExFAT", "-volname", "FBTEST", image]),
              hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount.path]) else { throw XCTSkip("disk images are not available here") }
    }

    override func tearDown() {
        _ = hdiutil(["detach", mount.path, "-force"])
        try? FileManager.default.removeItem(at: folder)
    }

    func testUploadsFinishAndNeverReplaceFiles() async throws {
        let provider = LocalFolderProvider(rootURL: mount)
        try await provider.connect()
        let harness = try QueueHarness(provider: provider)
        let (source, files) = try makeNestedFixture(in: harness.temp)
        let queue = await harness.makeQueue()
        for _ in 0..<2 {
            let job = try harness.folderJob(source)
            await queue.enqueue(job)
            await queue.waitUntilIdle()
            let finished = await queue.job(job.id)
            XCTAssertEqual(finished?.state, .complete, finished?.items.compactMap(\.lastError).joined(separator: "; ") ?? "")
        }
        for name in ["Trip", "Trip (2)"] {
            for (path, data) in files {
                let copy = try await provider.read(RemotePath(path.replacingOccurrences(of: "Trip/", with: name + "/")), offset: 0, length: data.count + 1)
                XCTAssertEqual(copy, data, "\(name): \(path)")
            }
        }
        try await provider.writeChunk(Data("one".utf8), to: RemotePath("one.txt"), at: 0)
        try await provider.writeChunk(Data("two".utf8), to: RemotePath("two.txt"), at: 0)
        do {
            try await provider.move(RemotePath("one.txt"), to: RemotePath("two.txt"))
            XCTFail("must not replace a file")
        } catch FileCoreError.alreadyExists {}
        let kept = try await provider.read(RemotePath("two.txt"), offset: 0, length: 10)
        XCTAssertEqual(kept, Data("two".utf8))
    }

    private func hdiutil(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
#endif
