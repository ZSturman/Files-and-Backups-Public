#if DEBUG
import BackupCore
import FileCore
import Foundation

/// Made-up backups for UI tests and screenshots (`-FBUITestBackupSample YES`
/// with isolated state). Nothing here is real, and none of it ships.
@MainActor
enum BackupSample {
    static let isOn = AppModel.isUITestState && ProcessInfo.processInfo.arguments.contains("-FBUITestBackupSample")

    /// Everything is fine: for store and README pictures (`-FBUITestStore YES`).
    static let isHealthy = ProcessInfo.processInfo.arguments.contains("-FBUITestStore")

    static let destination = BackupDestination.sftpRepository(user: "sam", host: "home-server", path: "/backups", mountPoint: "/", volumeUUID: "SAMPLE")
    static let server = ConnectionProfile(kind: .homeServices, name: "Home Server", baseURL: "https://home-server.local")

    private static func hours(_ n: Double) -> Date { Date().addingTimeInterval(-n * 3600) }

    static let jobs: [BackupJobConfiguration] = [
        job("documents", "Documents", root("Documents"), 2), job("pictures", "Pictures", root("Pictures"), 2),
        job("desktop", "Desktop", root("Desktop"), 3),
    ]

    private static func job(_ id: String, _ name: String, _ path: String, _ hour: Int) -> BackupJobConfiguration {
        BackupJobConfiguration(id: id, name: name, sourcePath: path, destination: destination, password: .privateFile("x"), schedule: DailySchedule(hour: hour, minute: 0))
    }

    static let statuses: [JobStatus] = jobs.enumerated().map { index, job in
        var status = JobStatus(jobID: job.id, jobName: job.name)
        let success = hours(index == 2 && !isHealthy ? 50 : 8)
        status.state = index == 2 && !isHealthy ? .blocked : .succeeded
        status.message = index == 2 && !isHealthy ? "Backup destination unavailable: home-server timed out." : nil
        status.scheduler.lastSuccessAt = success
        status.nextScheduledAt = job.schedule.nextSlot(after: Date(), calendar: .current)
        status.lastCheckAt = hours(70)
        status.lastCheckPassed = true
        status.history = (0..<4).map { day in
            RunRecord(startedAt: success.addingTimeInterval(Double(-day) * 86_400 - 120), finishedAt: success.addingTimeInterval(Double(-day) * 86_400), reason: .scheduled, state: .succeeded)
        }
        return status
    }

    static var agent: AgentState {
        var state = AgentState()
        state.lastTickAt = Date()
        state.version = AgentState.currentVersion
        return state
    }

    static let groups = [
        BackupProtectionGroup(host: "Sam’s Laptop", paths: ["/Users/sam/Projects"], tags: ["files-backups"], state: "current", lastSuccess: hours(5), snapshotCount: 41, sourceID: "a"),
        BackupProtectionGroup(host: "Sam’s Laptop", paths: ["/Users/sam/Music"], tags: ["files-backups"], state: isHealthy ? "current" : "overdue", lastSuccess: hours(isHealthy ? 6 : 80), snapshotCount: 12, sourceID: "b"),
    ]

    static let versions: [BackupVersion] = (0..<12).map { BackupVersion(id: "sample\($0)", date: hours(8 + Double($0) * 24)) }

    static func root(_ name: String) -> String {
        // The real home folder on a Mac, so "not backed up" agrees with the made-up backups.
        (getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? "/Users/sam") + "/" + name
    }

    static func entries(_ path: String) -> [BackupEntry] {
        let depth = path.split(separator: "/").count
        let folders = depth > 3 ? [] : ["Household", "Recipes", "Travel"]
        let files: [(String, Int64)] = [("Budget.xlsx", 84_000), ("Garden plan.pdf", 2_400_000), ("Letter to the landlord.docx", 31_000), ("Packing list.txt", 1_200)]
        return folders.map { BackupEntry(path: path + "/" + $0, name: $0, isFolder: true, size: nil, modified: hours(90)) }
            + files.map { BackupEntry(path: path + "/" + $0.0, name: $0.0, isFolder: false, size: $0.1, modified: hours(120)) }
    }
}

/// Made-up files in a temporary folder, saved as a location
/// (`-FBUITestSampleFiles YES` with isolated state).
@MainActor
enum SampleFiles {
    static func installIfAsked(_ model: AppModel) {
        guard AppModel.isUITestState, ProcessInfo.processInfo.arguments.contains("-FBUITestSampleFiles"), model.connections.isEmpty else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FilesBackupsUITest-Sample-\(UUID().uuidString)", isDirectory: true)
        let files: [String: Int] = [
            "Household/Appliance manuals/Dishwasher.pdf": 1_900_000, "Household/Insurance letter.pdf": 240_000, "Household/Paint colors.txt": 800,
            "Photos/2026/Lake/Sunrise.jpg": 2_300_000, "Photos/2026/Lake/Canoe.jpg": 1_700_000, "Photos/2026/Birthday.mov": 5_200_000,
            "Recipes/Bread.txt": 1_400, "Recipes/Soup.txt": 900, "Recipes/Tomato sauce.txt": 1_100,
            "Budget.xlsx": 84_000, "Garden plan.pdf": 2_400_000, "Packing list.txt": 1_200,
        ]
        for (name, size) in files {
            let url = root.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = name.hasSuffix(".txt") ? Data(String(repeating: "A made-up sample file. ", count: size / 23 + 1).utf8) : Data(count: size)
            try? data.write(to: url)
        }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = []
        #endif
        if let bookmark = try? root.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil) {
            try? model.save(ConnectionProfile(kind: .localFolder, name: "Family Drive", bookmark: bookmark), secret: nil)
        }
        guard !BackupSample.isHealthy else { return }
        try? model.save(ConnectionProfile(kind: .smb, name: "Old NAS", host: "127.0.0.1", port: 9, share: "files", username: "sam"), secret: "x")
    }
}
#endif
