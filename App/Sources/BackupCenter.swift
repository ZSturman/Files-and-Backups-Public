import BackupCore
import FileCore
import SwiftUI

/// Everything the app knows about backups, wherever they run: this Mac's
/// helper, this phone, and the histories kept on servers.
struct BackupItem: Identifiable, Hashable {
    enum Kind: Hashable {
        case mac(jobID: String)
        case phone
        case server(UUID, BackupProtectionGroup)
    }

    /// Where the copy is relative to the originals, and what that is worth.
    enum Copy: Hashable {
        case otherDevice, otherDrive, sameDrive, unknown

        var explanation: String {
            switch self {
            case .otherDevice: return "On a different device, so it survives losing the original device."
            case .otherDrive: return "On a separate drive. It survives a drive failure, but not theft or fire if both are in one place."
            case .sameDrive: return "On the same drive as the originals. It helps after a mistake, not when the drive fails."
            case .unknown: return "It isn’t known whether this copy is on a separate drive."
            }
        }

        var isIndependent: Bool { self == .otherDevice || self == .otherDrive }
    }

    var id: String
    var kind: Kind
    var name: String
    /// The device whose files are backed up.
    var device: String
    var place: String
    var copy: Copy
    var health: Health
    var status: String
    /// What to do, when something is wrong.
    var advice: String?
    var enabled = true
    var isRunning = false
    var percent: Double?
    var lastSuccess: Date?
    var next: Date?
    var versions: Int?
    var bytes: Int64?
    var checkedAt: Date?
    var checkPassed: Bool?
    var canRestore = false

    var symbol: String {
        let name = name.lowercased()
        if case .phone = kind { return UIConstants.phoneSymbol }
        if name.contains("desktop") { return "menubar.dock.rectangle" }
        if name.contains("document") { return "doc.text.fill" }
        if name.contains("download") { return "arrow.down.circle.fill" }
        if name.contains("picture") || name.contains("photo") { return "photo.fill" }
        if name.contains("music") { return "music.note" }
        if name.contains("movie") || name.contains("video") { return "film.fill" }
        return "folder.fill"
    }
}

enum UIConstants {
    static var phoneSymbol: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #else
        "iphone"
        #endif
    }

    static var deviceName: String {
        #if os(macOS)
        "This Mac"
        #else
        "This \(UIDevice.current.model)"
        #endif
    }
}

@MainActor
@Observable
final class BackupCenter {
    struct Server: Identifiable {
        var connection: ConnectionProfile
        var groups: [BackupProtectionGroup] = []
        var problem: String?
        var technical: String?
        var id: UUID { connection.id }
    }

    private weak var model: AppModel?
    private(set) var servers: [Server] = []
    private(set) var loaded = false
    private(set) var checkedAt: Date?
    #if os(macOS)
    let helper = MacHelper()
    #endif

    init(model: AppModel) { self.model = model }

    // MARK: Reading

    func refresh() async {
        #if os(macOS)
        helper.reload()
        #endif
        #if DEBUG
        if BackupSample.isOn {
            servers = [Server(connection: BackupSample.server, groups: BackupSample.groups)]
            loaded = true
            checkedAt = Date()
            return
        }
        #endif
        guard let model else { return }
        var fresh: [Server] = []
        for connection in model.places where connection.kind == .homeServices {
            var server = Server(connection: connection)
            do {
                server.groups = try await withTimeout(.seconds(25)) { try await connectedHomeServices(model, connection).protection() }
            } catch is CancellationError {
                return
            } catch {
                server.problem = Friendly.message(error, place: connection.name)
                server.technical = Friendly.technical(error)
            }
            fresh.append(server)
        }
        servers = fresh
        loaded = true
        checkedAt = Date()
    }

    /// Runs while a backup screen is open. Local progress is cheap to read, so
    /// it follows closely; servers are asked once a minute.
    func watch() async {
        var last = Date.distantPast
        while !Task.isCancelled {
            if Date().timeIntervalSince(last) > 60 {
                await refresh()
                last = Date()
            }
            #if os(macOS)
            helper.reload()
            #endif
            try? await Task.sleep(for: .seconds(3))
        }
    }

    // MARK: Items

    var items: [BackupItem] {
        var items: [BackupItem] = []
        #if os(macOS)
        items += helper.jobs.map(macItem)
        #else
        if let phone = phoneItem { items.append(phone) }
        #endif
        for server in servers {
            items += server.groups.filter { !$0.retired && !$0.empty && !isLocal($0) }.map { serverItem($0, on: server.connection) }
        }
        return items
    }

    func item(_ id: String) -> BackupItem? { items.first { $0.id == id } }

    /// Items grouped by the device they protect, this one first.
    var devices: [(name: String, items: [BackupItem])] {
        let items = items
        var names: [String] = []
        for item in items where !names.contains(item.device) { names.append(item.device) }
        return names.map { name in (name, items.filter { $0.device == name }.sorted { ($0.enabled ? 0 : 1, $0.name) < ($1.enabled ? 0 : 1, $1.name) }) }
    }

    /// Old or empty histories that only take up space.
    var olderCount: Int { servers.reduce(0) { $0 + $1.groups.filter { $0.retired || $0.empty }.count } }

    private func isLocal(_ group: BackupProtectionGroup) -> Bool {
        #if os(macOS)
        helper.jobs.contains { group.tags.contains("job-\($0.id)") }
        #else
        false
        #endif
    }

    /// The user's name for the machine at `host`, or the host's own name.
    func placeName(host: String) -> String {
        let short = host.lowercased().split(separator: ".").first.map(String.init) ?? host
        let match = model?.places.first { ($0.networkHost.lowercased().split(separator: ".").first.map(String.init) ?? "") == short }
        return match?.name ?? Self.readable(host)
    }

    static func readable(_ host: String) -> String {
        let name = host.replacingOccurrences(of: ".local", with: "")
        return name.contains(" ") ? name : name.replacingOccurrences(of: "-", with: " ")
    }

    private func serverItem(_ group: BackupProtectionGroup, on connection: ConnectionProfile) -> BackupItem {
        let serverHost = connection.networkHost.lowercased().split(separator: ".").first.map(String.init) ?? ""
        let sourceHost = group.host.lowercased().split(separator: ".").first.map(String.init) ?? ""
        let same = !serverHost.isEmpty && serverHost == sourceHost
        let when = group.lastSuccess.map { When.past($0) }
        let health: Health, status: String, advice: String?
        let device = group.host.isEmpty ? connection.name : (same ? connection.name : Self.readable(group.host))
        switch group.state {
        case "current":
            (health, status, advice) = (.healthy, "Backed up \(when ?? "recently")", nil)
        case "overdue":
            (health, status, advice) = (.attention, "Overdue. Last backed up \(when ?? "at an unknown time")",
                                        "\(device) has not saved a new version in time. Check that it is on and connected to \(connection.name).")
        default:
            (health, status, advice) = (.unknown, when.map { "Last backed up \($0)" } ?? "No information", "\(connection.name) can’t tell whether this backup is on schedule.")
        }
        let folder = group.paths.first.map { ($0 as NSString).lastPathComponent } ?? group.tags.joined(separator: ", ")
        return BackupItem(id: "server-\(connection.id.uuidString)-\(group.sourceID ?? group.host + group.paths.joined())", kind: .server(connection.id, group),
                          name: folder, device: device, place: connection.name, copy: same ? .unknown : .otherDevice,
                          health: health, status: status, advice: advice, lastSuccess: group.lastSuccess,
                          versions: group.snapshotCount, bytes: group.contentsBytes, canRestore: group.snapshotCount > 0)
    }

    #if os(iOS)
    private var phoneItem: BackupItem? {
        guard let backup = model?.phoneBackup, backup.isConfigured, let destination = backup.destination else { return nil }
        let last = backup.manifest.destinationID == destination.id ? backup.manifest.lastBackup : nil
        let overdue = last.map { Date().timeIntervalSince($0) > 7 * 86_400 } ?? false
        let missed = backup.manifest.unreadable ?? 0
        let health: Health, status: String
        var advice: String?
        if backup.running {
            (health, status) = (.working, backup.status ?? "Backing up…")
        } else if let problem = backup.problem {
            (health, status, advice) = (.attention, last.map { "Last try failed. Last backed up \(When.past($0))" } ?? "Last try failed", problem)
        } else if let last {
            if overdue {
                (health, status, advice) = (.attention, "Overdue. Last backed up \(When.past(last))", "Open the app now and then, or choose Back Up Now.")
            } else if missed > 0 {
                (health, status, advice) = (.attention, "Backed up \(When.past(last)), but \(missed) item\(missed == 1 ? "" : "s") couldn’t be read", "They are tried again on the next backup.")
            } else {
                (health, status) = (.healthy, "Backed up \(When.past(last))")
            }
        } else {
            (health, status, advice) = (.attention, "Not backed up yet", "Choose Back Up Now to make the first copy.")
        }
        let what = [backup.settings.includePhotos ? "Photos and Videos" : nil] + backup.settings.folders.map { Optional($0.name) }
        return BackupItem(id: "phone", kind: .phone, name: what.compactMap { $0 }.joined(separator: ", "), device: UIConstants.deviceName,
                          place: destination.name, copy: destination.kind == .localFolder ? .unknown : .otherDevice,
                          health: health, status: status, advice: advice, isRunning: backup.running, lastSuccess: last)
    }
    #endif

    #if os(macOS)
    private func macItem(_ job: BackupJobConfiguration) -> BackupItem {
        let raw = helper.status(job.id)
        let result = BackupAssessment.evaluate(job, status: raw, helperRunning: helper.isRunning)
        let place = placeName(host: job.destination.placeName)
        let last = result.lastSuccess.map { When.past($0) }
        var item = BackupItem(id: job.id, kind: .mac(jobID: job.id), name: Self.shortName(job.name), device: "This Mac", place: place,
                              copy: { switch job.destination.independence(ofSource: job.sourcePath) { case .otherDevice: return .otherDevice; case .otherDrive: return .otherDrive; case .sameDrive: return .sameDrive } }(),
                              health: .healthy, status: "", enabled: job.enabled, lastSuccess: result.lastSuccess, next: result.next,
                              checkedAt: raw?.lastCheckAt, checkPassed: raw?.lastCheckPassed, canRestore: result.lastSuccess != nil)
        switch result.condition {
        case .off:
            (item.health, item.status) = (.unknown, "Turned off" + (last.map { ". Last backed up \($0)" } ?? ""))
        case .running(let percent):
            (item.health, item.status, item.isRunning, item.percent) = (.working, percent.map { "Backing up… \(Int($0 * 100))%" } ?? "Backing up…", true, percent)
        case .waiting:
            (item.health, item.status) = (.working, "Waiting for its turn")
            item.advice = "Another backup is using \(place). This one starts as soon as that finishes."
        case .waitingForNetwork:
            let current = result.lastSuccess.map { Date().timeIntervalSince($0) < ProtectionStatus.warningInterval } ?? false
            (item.health, item.status) = (current ? .working : .attention, "Waiting for Wi-Fi" + (last.map { ". Last backed up \($0)" } ?? ""))
            item.advice = "This Mac is on a hotspot or in Low Data Mode, so the backup waits to save data. It runs by itself on a normal network, or choose Back Up Now to run it anyway."
        case .upToDate:
            item.status = "Backed up \(last ?? "")"
        case .incomplete:
            (item.health, item.status) = (.attention, "Backed up \(last ?? ""), but some files were skipped")
            item.advice = "The Mac did not let the helper read a few files. Everything else was saved. Files that are open, or kept only in iCloud, are common causes."
        case .neverRun:
            (item.health, item.status) = (.attention, "Not backed up yet")
            item.advice = "Choose Back Up Now, or wait for \(result.next.map(When.day) ?? "its next time")."
        case .late:
            (item.health, item.status) = (.attention, "Overdue. Last backed up \(last ?? "a while ago")")
            item.advice = "A backup that was missed runs as soon as the Mac is awake and \(place) can be reached."
        case .failed(let reason):
            let (short, advice) = Self.explain(reason, place: place, folder: item.name)
            let recent = result.lastSuccess.map { Date().timeIntervalSince($0) < ProtectionStatus.warningInterval } ?? false
            item.health = recent || reason == .stopped ? .attention : .failed
            item.status = short + (last.map { ". Last backed up \($0)" } ?? "")
            item.advice = advice + (result.retriesAutomatically ? " It is tried again automatically." : "")
        case .helperStopped:
            (item.health, item.status) = (.failed, "Backups have stopped" + (last.map { ". Last backed up \($0)" } ?? ""))
            item.advice = "The backup helper on this Mac is not running, so no backup will start. Restarting the Mac usually starts it again."
        }
        if item.checkPassed == false, item.health < .failed {
            item.health = .failed
            item.advice = "The last check of this backup’s storage found a problem. Saved versions may not be readable. Keep the originals safe and open Details."
        }
        return item
    }

    static func shortName(_ name: String) -> String {
        name.replacingOccurrences(of: "This Mac — ", with: "")
    }

    private static func explain(_ reason: BackupAssessment.FailureReason, place: String, folder: String) -> (String, String) {
        switch reason {
        case .storageUnreachable: return ("\(place.prefix(1).uppercased() + place.dropFirst()) couldn’t be reached", "Check that it is on and connected to the same network, or that Tailscale is on.")
        case .wrongDrive: return ("The backup drive isn’t connected", "A different drive, or none, is attached to \(place). Nothing was written to it. Reconnect the backup drive.")
        case .folderUnreadable: return ("\(folder) couldn’t be read", "Open System Settings › Privacy & Security › Files and Folders and allow “Files & Backups Helper”.")
        case .storageFull: return ("The backup drive is full", "Free up space on \(place), or raise its backup limit under Storage & Protection.")
        case .password: return ("The backup’s password isn’t available", "Unlock this Mac’s keychain or restore the helper’s password file.")
        case .toolMissing: return ("The backup tool is missing", "Install the backup helper again. Saved versions are not affected.")
        case .interrupted: return ("The last backup was interrupted", "The Mac may have slept or restarted. Saved versions are not affected.")
        case .stopped: return ("You stopped the last backup", "The next one runs at its usual time.")
        case .other: return ("The last backup failed", "Open Details for the exact message.")
        }
    }
    #endif

    // MARK: Overview

    struct Overview {
        var health: Health
        var title: String
        var detail: String
    }

    private static func rest(_ count: Int) -> String {
        count == 0 ? "." : (count == 1 ? ". The other one is up to date." : ". The other \(count) are up to date.")
    }

    var overview: Overview {
        let items = items.filter(\.enabled)
        let unreachable = servers.filter { $0.problem != nil }
        guard loaded || !items.isEmpty else { return Overview(health: .working, title: "Checking your backups", detail: "This takes a few seconds.") }
        let failed = items.filter { $0.health == .failed }, attention = items.filter { $0.health == .attention }
        if items.isEmpty {
            return unreachable.isEmpty
                ? Overview(health: .attention, title: "Nothing is backed up yet", detail: "Set up a backup so a lost or broken device does not take your files with it.")
                : Overview(health: .unknown, title: "Backups can’t be checked", detail: unreachable[0].problem ?? "")
        }
        let troubled = failed.count + attention.count
        if troubled > 0 {
            let names = (failed + attention).prefix(3).map(\.name).joined(separator: ", ")
            return Overview(health: failed.isEmpty ? .attention : .failed,
                            title: troubled == 1 ? "1 backup needs attention" : "\(troubled) backups need attention",
                            detail: names + (troubled > 3 ? " and \(troubled - 3) more" : "") + Self.rest(items.count - troubled))
        }
        if let server = unreachable.first {
            return Overview(health: .unknown, title: "Some backups can’t be checked", detail: server.problem ?? "")
        }
        if let running = items.first(where: \.isRunning) {
            return Overview(health: .working, title: "Backing up \(running.name)", detail: "You can keep using your \(DownloadFlow.deviceName). Earlier versions stay available.")
        }
        if items.contains(where: { $0.health == .unknown }) {
            return Overview(health: .unknown, title: "Some backups can’t be checked", detail: "Open a backup below to see what is known.")
        }
        let newest = items.compactMap(\.lastSuccess).max()
        return Overview(health: .healthy, title: "Everything set up is backed up",
                        detail: newest.map { "Latest backup \(When.past($0))." } ?? "")
    }
}

// MARK: Restoring

/// Reads saved versions, whichever side keeps them.
struct RestoreSource {
    var root: String
    var versions: @MainActor () async throws -> [BackupVersion]
    var entries: @MainActor (_ version: String, _ path: String) async throws -> [BackupEntry]
}

extension BackupCenter {
    func restoreSource(_ item: BackupItem) -> RestoreSource? {
        #if DEBUG
        if BackupSample.isOn {
            return RestoreSource(root: BackupSample.root(item.name), versions: { BackupSample.versions }, entries: { _, path in BackupSample.entries(path) })
        }
        #endif
        switch item.kind {
        case .phone: return nil
        case .mac(let id):
            #if os(macOS)
            guard let job = helper.jobs.first(where: { $0.id == id }) else { return nil }
            let helper = helper
            return RestoreSource(
                root: job.sourcePath,
                versions: { try await helper.ask(.listVersions(jobID: id)).versions ?? [] },
                entries: { version, path in try await helper.ask(.listFolder(jobID: id, versionID: version, path: path)).entries ?? [] })
            #else
            return nil
            #endif
        case .server(let connectionID, let group):
            guard let model, let connection = model.connection(connectionID) else { return nil }
            return RestoreSource(
                root: group.paths.first ?? "/",
                versions: {
                    try await connectedHomeServices(model, connection).snapshots()
                        .filter { $0.host == group.host && $0.paths == group.paths }
                        .sorted { $0.time > $1.time }.map { BackupVersion(id: $0.id, date: $0.time) }
                },
                entries: { version, path in
                    try await connectedHomeServices(model, connection).snapshotEntries(version, path: path)
                        .map { BackupEntry(path: $0.path, name: $0.name, isFolder: $0.isDirectory, size: $0.size, modified: $0.modified) }
                })
        }
    }
}
