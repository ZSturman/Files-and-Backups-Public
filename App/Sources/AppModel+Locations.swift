import BackupCore
import FileCore
import Foundation

/// The most recent successful backup stored at a location.
struct BackupMoment: Hashable {
    var date: Date
    /// What was backed up, e.g. "This Mac · Workspace" or "iPhone · Photos".
    var source: String
    var overdue: Bool
}

/// What the home screen shows for one location.
struct LocationSummary {
    var usage: StorageUsage?
    var lastBackup: BackupMoment?
    var backupSeriesCount = 0
    /// In plain words, with the exact error kept for Details.
    var problem: String?
    var technical: String?
    var supportsAllocations = false
    var checkedAt = Date()
}

/// A download sized and checked against this device's free space.
struct DownloadRequest: Identifiable {
    let id = UUID()
    var connection: ConnectionProfile
    var entries: [(item: RemoteItem, plan: DownloadPlanner.Plan)]
    var availableBytes: Int64
    var destination: DownloadDestination

    var totalBytes: Int64 { entries.reduce(0) { $0 + $1.plan.totalBytes } }
    var fileCount: Int { entries.reduce(0) { $0 + $1.plan.items.count } }
    var fits: Bool { totalBytes + 500_000_000 <= availableBytes }
    /// Large downloads (1 GB or a fifth of the free space) are confirmed first.
    var needsConfirmation: Bool { totalBytes >= 1_000_000_000 || totalBytes * 5 >= availableBytes }
    var title: String { entries.count == 1 ? entries[0].item.name : "\(entries.count) items" }
}

extension AppModel {
    // MARK: Location summaries

    func refreshSummaries() async {
        await withTaskGroup(of: (UUID, LocationSummary).self) { group in
            for connection in places {
                group.addTask { @MainActor in (connection.id, await self.loadSummary(connection)) }
            }
            for await (id, summary) in group where connections.contains(where: { $0.id == id }) {
                summaries[id] = summary
            }
        }
    }

    func refreshSummary(_ connection: ConnectionProfile) async {
        summaries[connection.id] = await loadSummary(connection)
    }

    private func loadSummary(_ connection: ConnectionProfile) async -> LocationSummary {
        var summary = LocationSummary()
        var moments: [BackupMoment] = []
        do {
            let provider = try provider(for: connection)
            try await withTimeout(.seconds(20)) { try await provider.connect() }
            defer { Task { await provider.disconnect() } }
            if let homeServices = provider as? HomeServicesProvider {
                summary.usage = try? await homeServices.usage()
                summary.supportsAllocations = homeServices.supportsAllocations
                if provider.capabilities.versionedBackups.isSupported, let groups = try? await homeServices.protection() {
                    // Only this app's backups (the Mac companion tags every
                    // snapshot "files-backups"); other apps' series are listed
                    // in Backups, not presented as this location's last backup.
                    let active = groups.filter { !$0.retired && !$0.empty && $0.tags.contains("files-backups") }
                    summary.backupSeriesCount = active.count
                    moments += active.compactMap { group in
                        group.lastSuccess.map { BackupMoment(date: $0, source: group.displayName, overdue: group.state == "overdue") }
                    }
                }
            } else if let capacity = try? await provider.capacity() {
                summary.usage = StorageUsage(capacity: capacity)
            }
        } catch {
            summary.problem = Friendly.message(error, place: connection.name)
            summary.technical = Friendly.technical(error)
        }
        #if os(macOS)
        moments += macCompanionMoments(for: connection)
        #endif
        #if os(iOS)
        if let moment = phoneBackup.lastBackup(for: connection.id) { moments.append(moment) }
        #endif
        summary.lastBackup = moments.max { $0.date < $1.date }
        summary.checkedAt = Date()
        return summary
    }

    #if os(macOS)
    /// The Mac companion's jobs, read-only from the user's real home folder
    /// (the sandboxed app has a temporary read-only exception for it).
    func macCompanion() -> (jobs: [BackupJobConfiguration], statuses: [JobStatus])? {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        let paths = AgentPaths(home: URL(fileURLWithPath: String(cString: home)).appendingPathComponent("Library/Application Support/FilesBackups"))
        guard let configuration = try? paths.loadConfiguration() else { return nil }
        return (configuration.jobs, StatusStore(paths: paths).loadAll())
    }

    /// Companion backups whose destination is the same machine as `connection`.
    func macCompanionMoments(for connection: ConnectionProfile) -> [BackupMoment] {
        guard let companion = macCompanion() else { return [] }
        let host = connection.networkHost.lowercased().split(separator: ".").first.map(String.init) ?? ""
        guard !host.isEmpty else { return [] }
        return companion.jobs.filter { $0.enabled && $0.destination.summary.lowercased().contains(host) }.compactMap { job in
            let status = companion.statuses.first { $0.jobID == job.id }?.normalized(now: Date())
            switch status?.protection {
            case .current(let date): return BackupMoment(date: date, source: job.name, overdue: false)
            case .overdue(let date, _): return BackupMoment(date: date, source: job.name, overdue: true)
            default: return nil
            }
        }
    }
    #endif

    // MARK: iCloud

    private static let seenSyncedKey = AppModel.testScoped("locationSync.seen.v1")
    /// Locations this device shared itself; never deleted because they vanish from iCloud.
    private static let publishedKey = AppModel.testScoped("locationSync.published.v1")

    private static func idSet(_ key: String) -> Set<UUID> {
        Set((AppModel.defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:)))
    }

    private static func saveIDs(_ ids: Set<UUID>, _ key: String) {
        AppModel.defaults.set(ids.map(\.uuidString).sorted(), forKey: key)
    }

    /// Applies locations added, changed or removed on the owner's other devices.
    func mergeSyncedLocations() {
        guard let locationSync else { return }
        do {
            let remote = try locationSync.fetchAll()
            let seen = Self.idSet(Self.seenSyncedKey)
            var published = Self.idSet(Self.publishedKey)
            let plan = LocationSyncMerge.plan(local: connectionStore.load(), localSecrets: { try? self.credentials.secret(for: $0) },
                                              remote: remote, previouslySeen: seen, sharedFromHere: published)
            for item in plan.add + plan.update {
                var profile = item.profile
                profile.iCloudSync = true
                try connectionStore.upsert(profile, secret: item.secret)
            }
            for id in plan.remove { try connectionStore.remove(id) }
            for id in plan.unshare {
                guard var profile = connectionStore.load().first(where: { $0.id == id }) else { continue }
                profile.iCloudSync = false
                try connectionStore.upsert(profile, secret: nil)
                published.remove(id)
            }
            Self.saveIDs(published, Self.publishedKey)
            Self.saveIDs(seen.union(remote.map(\.profile.id)).subtracting(plan.unshare), Self.seenSyncedKey)
            reloadConnections()
            lastSyncError = nil
        } catch {
            lastSyncError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Turns sharing through iCloud Keychain on or off for one location.
    func setICloudSync(_ enabled: Bool, for profile: ConnectionProfile) {
        var updated = profile
        updated.iCloudSync = enabled
        do {
            try connectionStore.upsert(updated, secret: nil)
            reloadConnections()
            if enabled { publishToICloud(updated) } else { withdrawFromICloud(updated.id) }
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func publishToICloud(_ profile: ConnectionProfile) {
        guard let locationSync, ICloudKeychainLocationSync.syncable(profile) else { return }
        do {
            try locationSync.publish(profile, secret: try credentials.secret(for: profile.id))
            Self.saveIDs(Self.idSet(Self.seenSyncedKey).union([profile.id]), Self.seenSyncedKey)
            Self.saveIDs(Self.idSet(Self.publishedKey).union([profile.id]), Self.publishedKey)
            lastSyncError = nil
        } catch {
            lastSyncError = "Could not share \(profile.name) through iCloud Keychain: " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    func withdrawFromICloud(_ id: UUID) {
        Self.saveIDs(Self.idSet(Self.publishedKey).subtracting([id]), Self.publishedKey)
        do { try locationSync?.withdraw(id) } catch {
            lastSyncError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: Downloads

    nonisolated static let downloadFolderKey = "downloadFolderBookmark.v1"

    /// Mac: the Downloads folder (or a folder chosen in Settings). iPhone and
    /// iPad: Files › On My iPhone › Files & Backups › Downloads.
    var downloadDestination: DownloadDestination {
        // UI tests never write into the owner's Downloads or Files folders.
        if AppModel.isUITestState {
            return .folder(path: FileManager.default.temporaryDirectory.appendingPathComponent("UITest/Downloads").path, bookmark: nil)
        }
        #if os(macOS)
        if let bookmark = AppModel.defaults.data(forKey: Self.downloadFolderKey) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], bookmarkDataIsStale: &stale) {
                return .folder(path: url.path, bookmark: bookmark)
            }
        }
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return .folder(path: home + "/Downloads", bookmark: nil)
        #else
        return .documents("Downloads")
        #endif
    }

    func localURL(for destination: DownloadDestination) -> URL {
        switch destination {
        case .documents(let relative): return AppModel.documentsDirectory.appendingPathComponent(relative, isDirectory: true)
        case .folder(let path, _): return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    /// Lists what the download will fetch and checks this device's free space.
    func prepareDownload(_ items: [RemoteItem], from connection: ConnectionProfile) async throws -> DownloadRequest {
        let provider = try provider(for: connection)
        try await provider.connect()
        defer { Task { await provider.disconnect() } }
        var entries: [(RemoteItem, DownloadPlanner.Plan)] = []
        for item in items {
            entries.append((item, try await DownloadPlanner.plan(item, provider: provider)))
        }
        let destination = downloadDestination
        return DownloadRequest(connection: connection, entries: entries,
                               availableBytes: localAvailableBytes(at: localURL(for: destination)), destination: destination)
    }

    func startDownload(_ request: DownloadRequest) {
        Task {
            for (item, plan) in request.entries {
                await downloadQueue.enqueue(DownloadJob(
                    connectionID: request.connection.id, connectionName: request.connection.name, source: item.path,
                    isFolder: item.isDirectory, destination: request.destination,
                    directories: plan.directories, items: plan.items, listed: true))
            }
            background.workStarted()
        }
    }

    func savedURL(for job: DownloadJob) async -> URL? {
        await downloadQueue.savedURL(job.id)
    }
}

extension BackupProtectionGroup {
    var retired: Bool { retiredReason != nil }

    /// "Example Mac · Workspace" from the series' host and paths.
    var displayName: String {
        let folder = paths.first.map { ($0 as NSString).lastPathComponent } ?? tags.joined(separator: ", ")
        return host.isEmpty ? folder : "\(host) · \(folder)"
    }
}

/// Runs `body`, failing with `.unreachable` if it takes longer than `limit`.
func withTimeout<T: Sendable>(_ limit: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw FileCoreError.unreachable("no response after \(limit.components.seconds) s")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
