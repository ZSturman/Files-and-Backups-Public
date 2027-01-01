import Foundation

/// One answer to "how is this backup doing?", derived from the records the
/// helper writes. Kept free of UI so it can be tested without a Mac window.
public struct BackupAssessment: Equatable, Sendable {
    public enum Condition: Equatable, Sendable {
        /// Turned off by the user. Saved versions stay.
        case off
        case running(percent: Double?)
        /// Due, but another backup is using the same storage.
        case waiting(since: Date)
        /// Due, but the Mac is on a hotspot or in Low Data Mode.
        case waitingForNetwork
        case upToDate
        /// A version was saved, but some files were left out.
        case incomplete
        case neverRun
        case late
        case failed(reason: FailureReason)
        /// The helper that runs backups has stopped; nothing will start.
        case helperStopped
    }

    /// Coarse causes the apps can explain and act on.
    public enum FailureReason: String, Equatable, Sendable {
        case storageUnreachable, wrongDrive, folderUnreadable, storageFull, password, toolMissing, interrupted, stopped, other
    }

    public var condition: Condition
    public var lastSuccess: Date?
    public var next: Date?
    /// An automatic retry follows a failed run.
    public var retriesAutomatically = false

    /// The helper checks every 15 minutes. Two missed checks are normal right
    /// after the Mac wakes, so it takes a longer silence to call it stopped.
    public static let helperSilence: TimeInterval = 60 * 60

    public static func helperIsRunning(_ agent: AgentState?, statuses: [JobStatus], now: Date) -> Bool {
        if statuses.contains(where: { $0.normalized(now: now).state == .running }) { return true }
        guard let agent else { return false }
        // Saved-version checks can take hours without another scheduler pass.
        if agent.activity != nil, let started = agent.activityStartedAt, now.timeIntervalSince(started) < 12 * 3600 { return true }
        guard let tick = agent.lastTickAt else { return false }
        return now.timeIntervalSince(tick) < helperSilence
    }

    public static func evaluate(_ job: BackupJobConfiguration, status raw: JobStatus?, helperRunning: Bool, now: Date = Date()) -> BackupAssessment {
        let status = raw?.normalized(now: now)
        let success = status?.scheduler.lastSuccessAt
        func result(_ condition: Condition, retries: Bool = false) -> BackupAssessment {
            BackupAssessment(condition: condition, lastSuccess: success, next: job.enabled ? status?.nextScheduledAt : nil, retriesAutomatically: retries)
        }
        if status?.state == .running { return result(.running(percent: status?.progress?.percentDone)) }
        guard job.enabled else { return result(.off) }
        guard helperRunning else { return result(.helperStopped) }
        if let since = status?.queuedAt { return result(.waiting(since: since)) }
        if status?.isWaitingForNetwork == true { return result(.waitingForNetwork) }
        switch status?.state {
        case .failed, .blocked: return result(.failed(reason: reason(status?.message)), retries: true)
        case .interrupted:
            let stopped = reason(status?.message) == .stopped
            return result(.failed(reason: stopped ? .stopped : .interrupted), retries: !stopped)
        default: break
        }
        switch ProtectionStatus.evaluate(lastSuccess: success, now: now) {
        case .unprotected: return result(.neverRun)
        case .overdue: return result(.late)
        case .current: return result(status?.message?.contains("could not be read") == true ? .incomplete : .upToDate)
        }
    }

    public static func reason(_ message: String?) -> FailureReason {
        let text = (message ?? "").lowercased()
        func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        if has("you stopped") { return .stopped }
        if has("different disk", "wrong disk", "volume uuid") { return .wrongDrive }
        if has("no space", "disk is full", "quota") { return .storageFull }
        if has("source unavailable", "operation not permitted", "access to") { return .folderUnreadable }
        if has("password") { return .password }
        if has("restic was not found") { return .toolMissing }
        if has("destination unavailable", "waiting for the backup destination", "not mounted", "unreachable", "could not resolve", "timed out", "connection", "network", "offline") { return .storageUnreachable }
        if has("heartbeat", "interrupted") { return .interrupted }
        return .other
    }
}

extension BackupDestination {
    /// Where a copy lives relative to the original, which decides what it protects against.
    public enum Independence: String, Sendable {
        /// Another computer: survives losing this Mac or its drive.
        case otherDevice
        /// Another drive on this Mac: survives a drive failure, not theft or fire.
        case otherDrive
        /// The same physical drive: protects against mistakes only.
        case sameDrive
    }

    /// Whether a run sends data over a network.
    var usesNetwork: Bool { if case .localRepository = self { return false }; return true }

    public func independence(ofSource source: String) -> Independence {
        switch self {
        case .sftpRepository, .homeServices: return .otherDevice
        case .localRepository(let path, _): return Self.drive(path) == Self.drive(source) ? .sameDrive : .otherDrive
        }
    }

    /// "/Volumes/NAME" for an attached drive, "/" for the built-in one.
    private static func drive(_ path: String) -> String {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        return parts.count > 2 && parts[1] == "Volumes" ? "/Volumes/" + parts[2] : "/"
    }

    /// The other computer's name, or the drive or folder name on this Mac.
    public var placeName: String {
        switch self {
        case .sftpRepository(_, let host, _, _, _): return host.split(separator: ".").first.map(String.init) ?? host
        case .homeServices(let url): return URLComponents(string: url)?.host?.split(separator: ".").first.map(String.init) ?? url
        case .localRepository(let path, _):
            let drive = Self.drive(path)
            return drive == "/" ? (path as NSString).lastPathComponent : (drive as NSString).lastPathComponent
        }
    }
}
