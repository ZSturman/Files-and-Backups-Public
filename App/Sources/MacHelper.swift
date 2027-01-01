#if os(macOS)
import AppKit
import BackupCore
import Foundation

/// This Mac's backup helper as seen from the sandboxed app: its records are
/// read directly, and changes are asked for through its requests folder, which
/// the user allows once.
@MainActor
@Observable
final class MacHelper {
    enum Problem: LocalizedError {
        case notAllowed, notInstalled, noAnswer, refused(String)
        var errorDescription: String? {
            switch self {
            case .notAllowed: return "Files & Backups isn’t allowed to control backups yet."
            case .notInstalled: return "The backup helper on this Mac needs to be installed or updated first."
            case .noAnswer: return "The backup helper didn’t answer. Restarting the Mac usually starts it again."
            case .refused(let message): return message
            }
        }
    }

    let paths: AgentPaths
    private(set) var jobs: [BackupJobConfiguration] = []
    private(set) var statuses: [JobStatus] = []
    private(set) var agent: AgentState?
    private(set) var accessFolder: URL?
    private static let bookmarkKey = AppModel.testScoped("helperRequests.bookmark.v1")

    init() {
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        paths = AgentPaths(home: URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/FilesBackups"))
        if let data = AppModel.defaults.data(forKey: Self.bookmarkKey) {
            var stale = false
            accessFolder = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], bookmarkDataIsStale: &stale)
        }
        reload()
    }

    var isInstalled: Bool { !jobs.isEmpty || agent != nil }
    /// Helpers from before version 2 take no requests.
    var acceptsRequests: Bool { (agent?.version ?? 0) >= 2 }
    var isAllowed: Bool {
        #if DEBUG
        if BackupSample.isOn { return true }
        #endif
        return accessFolder != nil
    }
    var isRunning: Bool { BackupAssessment.helperIsRunning(agent, statuses: statuses, now: Date()) }
    var isChecking: Bool { agent?.activity == "checking" }

    func status(_ id: String) -> JobStatus? { statuses.first { $0.jobID == id } }

    func reload() {
        #if DEBUG
        if BackupSample.isOn {
            if jobs.isEmpty { (jobs, statuses) = (BackupSample.jobs, BackupSample.statuses) }
            agent = BackupSample.agent
            return
        }
        #endif
        // Assign only what changed, so open screens do not redraw every time.
        let configuration = (try? paths.loadConfiguration())?.jobs ?? []
        if configuration != jobs { jobs = configuration }
        let fresh = StatusStore(paths: paths).loadAll()
        if fresh != statuses { statuses = fresh }
        let state = paths.loadAgentState()
        if state != agent { agent = state }
    }

    /// The system's folder panel is how a sandboxed app is given one folder.
    func requestAccess() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = paths.requestsDirectory
        panel.message = "To start, change and restore backups, Files & Backups hands instructions to its backup helper through this folder. Choose Allow."
        panel.prompt = "Allow"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        guard url.standardizedFileURL.path == paths.requestsDirectory.standardizedFileURL.path,
              let data = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) else { return false }
        AppModel.defaults.set(data, forKey: Self.bookmarkKey)
        accessFolder = url
        return true
    }

    /// Hands one request to the helper and waits for its answer.
    @discardableResult
    func ask(_ action: HelperRequest.Action, untilStarted: Bool = false, progress: (@MainActor (Double) -> Void)? = nil) async throws -> HelperResponse {
        #if DEBUG
        if BackupSample.isOn { return try await sampleAnswer(action, progress: progress) }
        #endif
        guard acceptsRequests else { throw Problem.notInstalled }
        guard let folder = accessFolder else { throw Problem.notAllowed }
        let request = HelperRequest(action)
        let scoped = folder.startAccessingSecurityScopedResource()
        do {
            try AgentPaths.write(request, into: folder)
        } catch {
            if scoped { folder.stopAccessingSecurityScopedResource() }
            accessFolder = nil
            throw Problem.notAllowed
        }
        if scoped { folder.stopAccessingSecurityScopedResource() }
        let sent = Date()
        while true {
            try await Task.sleep(for: .milliseconds(250))
            guard let response = paths.loadResponse(request.id) else {
                if Date().timeIntervalSince(sent) > 40 { throw Problem.noAnswer }
                continue
            }
            switch response.state {
            case .done:
                reload()
                return response
            case .failed: throw Problem.refused(response.message ?? "The backup helper could not do this.")
            case .working:
                if let value = response.progress { progress?(value) }
                // A backup can take hours; its progress is in the status records.
                if untilStarted, Date().timeIntervalSince(response.updatedAt) > 2 || Date().timeIntervalSince(sent) > 3 {
                    reload()
                    return response
                }
            }
        }
    }

    #if DEBUG
    private func sampleAnswer(_ action: HelperRequest.Action, progress: (@MainActor (Double) -> Void)?) async throws -> HelperResponse {
        try await Task.sleep(for: .milliseconds(300))
        var response = HelperResponse(id: UUID(), state: .done, updatedAt: Date())
        func edit(_ id: String, _ change: (inout BackupJobConfiguration) -> Void) {
            if let index = jobs.firstIndex(where: { $0.id == id }) { change(&jobs[index]) }
        }
        func editStatus(_ id: String, _ change: (inout JobStatus) -> Void) {
            if let index = statuses.firstIndex(where: { $0.jobID == id }) { change(&statuses[index]) }
        }
        switch action {
        case .backUpNow(let id):
            editStatus(id) { $0.state = .running; $0.heartbeatAt = Date(); $0.progress = JobProgress(percentDone: 0.1); $0.message = nil }
        case .stopBackup(let id):
            editStatus(id) { $0.state = .interrupted; $0.message = BackupError.stopped.errorDescription }
        case .setSchedule(let id, let hour, let minute):
            edit(id) { $0.schedule = DailySchedule(hour: hour, minute: minute) }
            editStatus(id) { $0.nextScheduledAt = DailySchedule(hour: hour, minute: minute).nextSlot(after: Date(), calendar: .current) }
        case .setEnabled(let id, let enabled): edit(id) { $0.enabled = enabled }
        case .addBackup(let name, let source, _, let hour, let minute):
            let id = "sample-\(jobs.count)"
            jobs.append(BackupJobConfiguration(id: id, name: name, sourcePath: source, destination: BackupSample.destination, password: .privateFile("x"), schedule: DailySchedule(hour: hour, minute: minute)))
            var status = JobStatus(jobID: id, jobName: name)
            status.nextScheduledAt = DailySchedule(hour: hour, minute: minute).nextSlot(after: Date(), calendar: .current)
            statuses.append(status)
            response.jobID = id
        case .restore(_, _, _, let names, let into):
            progress?(0.5)
            try await Task.sleep(for: .milliseconds(500))
            response.restoredTo = into + "/Restored"
            response.restoredFiles = max(1, names.count)
        case .listVersions, .listFolder: break
        }
        return response
    }
    #endif
}
#endif
