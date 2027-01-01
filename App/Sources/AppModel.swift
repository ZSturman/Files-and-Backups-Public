import FileCore
import FileCoreSFTP
import FileCoreSMB
import Foundation
import HomeServicesConnection
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// App-wide state: saved destinations, the persistent transfer queue, and
/// settings. Each connection's provider is built on demand from its profile
/// and its own Keychain secret.
@MainActor
@Observable
final class AppModel {
    private(set) var connections: [ConnectionProfile] = []
    private(set) var jobs: [TransferJob] = []
    private(set) var downloads: [DownloadJob] = []
    /// Measured speed of each running transfer.
    private(set) var rates = TransferRates()
    var favorites: [SavedPlace] = AppModel.loadPlaces("favorites.v1") {
        didSet { AppModel.savePlaces(favorites, "favorites.v1") }
    }
    var recents: [SavedPlace] = AppModel.loadPlaces("recents.v1") {
        didSet { AppModel.savePlaces(recents, "recents.v1") }
    }
    /// Usage, last backup and reachability per location, for the home screen.
    var summaries: [UUID: LocationSummary] = [:]
    /// Shares locations with the owner's other devices (nil in UI tests).
    let locationSync: (any LocationSyncStore)?
    var lastSyncError: String?
    /// What happened during the last stay in the background (UI tests read it).
    private(set) var backgroundReport: String?
    private var backgroundStart: (bytes: Int64, continued: Bool)?
    var verifyByReadBack: Bool {
        didSet { AppModel.defaults.set(verifyByReadBack, forKey: "verifyByReadBack") }
    }
    var stagingQuotaGB: Int {
        didSet {
            AppModel.defaults.set(stagingQuotaGB, forKey: "stagingQuotaGB")
            staging.quotaBytes = Int64(stagingQuotaGB) << 30
        }
    }
    var homePageBackupWarnings: Int?
    var lastError: String?

    let credentials: any CredentialStore
    let connectionStore: ConnectionStore
    let staging: StagingArea
    let queue: TransferQueue
    let downloadQueue: DownloadQueue
    let appSupport: URL
    let background = BackgroundTransfers()
    #if os(iOS)
    private(set) var phoneBackup: PhoneBackupController!
    #endif
    private(set) var backups: BackupCenter!

    init(appSupport: URL? = nil, credentials: (any CredentialStore)? = nil, locationSync: (any LocationSyncStore)? = ICloudKeychainLocationSync()) {
        self.locationSync = locationSync
        let support = appSupport ?? AppModel.sharedSupportDirectory()
        self.appSupport = support
        let credentials = credentials ?? KeychainCredentialStore()
        self.credentials = credentials
        connectionStore = ConnectionStore(url: support.appendingPathComponent("connections.json"), credentials: credentials)
        let quota = AppModel.defaults.object(forKey: "stagingQuotaGB") as? Int ?? 10
        stagingQuotaGB = quota
        verifyByReadBack = AppModel.defaults.object(forKey: "verifyByReadBack") as? Bool ?? true
        staging = StagingArea(root: support.appendingPathComponent("Staging", isDirectory: true), quotaBytes: Int64(quota) << 30)
        let connectionStore = connectionStore
        queue = TransferQueue(store: TransferStore(url: support.appendingPathComponent("transfers.json")), staging: staging) { id in
            guard let profile = connectionStore.load().first(where: { $0.id == id }) else {
                throw FileCoreError.invalidConfiguration("this destination was removed")
            }
            return try ProviderFactory.make(profile: profile, secret: try credentials.secret(for: id))
        }
        downloadQueue = DownloadQueue(storeURL: support.appendingPathComponent("downloads.json"),
                                      documentsDirectory: AppModel.documentsDirectory) { id in
            guard let profile = connectionStore.load().first(where: { $0.id == id }) else {
                throw FileCoreError.invalidConfiguration("this location was removed")
            }
            return try ProviderFactory.make(profile: profile, secret: try credentials.secret(for: id))
        }
        connections = connectionStore.load()
        #if os(iOS)
        phoneBackup = PhoneBackupController(model: self)
        #endif
        backups = BackupCenter(model: self)
        observeQueue()
        background.register(model: self)
        mergeSyncedLocations()
        Task { await refreshPiPreferences() }
        let pending = TransferInbox(directory: support.appendingPathComponent("Inbox", isDirectory: true)).collect()
        Task { [staging, queue] in
            for job in pending { await queue.enqueue(job) }
            staging.removeOrphans(keeping: Set(await queue.jobs.map(\.id)), olderThan: 3600)
        }
    }

    static let appGroup = "group.com.zacharysturman.filesbackups"

    /// Settings shared with the Share Extension on iOS.
    nonisolated(unsafe) static let defaults: UserDefaults = {
        #if os(iOS)
        return UserDefaults(suiteName: appGroup) ?? .standard
        #else
        return .standard
        #endif
    }()

    /// On iOS the app and Share Extension share an App Group container; the
    /// Mac app (no extension) uses its own Application Support folder.
    static func sharedSupportDirectory() -> URL {
        #if os(iOS)
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            return group.appendingPathComponent("FilesBackupsApp", isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FilesBackupsApp", isDirectory: true)
    }

    var inbox: TransferInbox { TransferInbox(directory: appSupport.appendingPathComponent("Inbox", isDirectory: true)) }

    /// Enqueues uploads prepared by the Share Extension.
    func importInbox() {
        let jobs = inbox.collect()
        guard !jobs.isEmpty else { return }
        Task { [queue] in
            for job in jobs { await queue.enqueue(job) }
        }
    }

    private func observeQueue() {
        Task { [weak self, queue] in
            for await jobs in await queue.updates() {
                self?.jobs = jobs.sorted { $0.createdAt > $1.createdAt }
                self?.transfersChanged()
            }
        }
        Task { [weak self, downloadQueue] in
            for await jobs in await downloadQueue.updates() {
                self?.downloads = jobs.sorted { $0.createdAt > $1.createdAt }
                self?.transfersChanged()
            }
        }
    }

    private func transfersChanged() {
        rates.record(jobs.filter { $0.state == .transferring }.map { ($0.id, $0.committedBytes) }
                     + downloads.filter { $0.state == .transferring }.map { ($0.id, $0.receivedBytes) })
        background.update(uploads: jobs, downloads: downloads)
        // The job lists arrive asynchronously after enqueueing, so request
        // background time here rather than only where transfers start.
        background.workStarted()
    }

    /// The app's Documents folder; on iOS it appears in Files › On My iPhone.
    nonisolated static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    // MARK: Connections

    func refreshPiPreferences() async {
        guard AppModel.defaults.string(forKey: AppModel.piMarker) != nil else { return }
        do {
            let client = try PairingClient(expectedPreset: AppModel.piPreset, keychainService: AppModel.piKeychainService)
            guard client.credential != nil else { return }
            try await client.refresh()
            AppModel.defaults.set(client.connection?.preferences["upload_folder"], forKey: AppModel.piUploadFolderKey)
        } catch {
            // The adapter's ordinary requests report availability/auth errors.
            // Keep the last good preference during an outage.
        }
    }

    func provider(for profile: ConnectionProfile) throws -> any StorageProvider {
        try ProviderFactory.make(profile: profile, secret: try credentials.secret(for: profile.id))
    }

    func save(_ profile: ConnectionProfile, secret: String?) throws {
        try connectionStore.upsert(profile, secret: secret)
        connections = connectionStore.load()
        if profile.syncsWithICloud { publishToICloud(profile) }
    }

    func reloadConnections() {
        connections = connectionStore.load()
    }

    func remove(_ profile: ConnectionProfile) throws {
        try connectionStore.remove(profile.id)
        connections = connectionStore.load()
        summaries[profile.id] = nil
        if profile.syncsWithICloud { withdrawFromICloud(profile.id) }
    }

    // MARK: Transfers

    /// Imports picked or dropped items into staging and queues uploads to an
    /// explicit destination folder. Folders become one job each.
    func enqueueUpload(urls: [URL], connection: ConnectionProfile, destination: RemotePath) async {
        let verify = verifyByReadBack
        let staging = staging
        var folders: [URL] = []
        var files: [URL] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if scoped { url.stopAccessingSecurityScopedResource() }
            if isDirectory { folders.append(url) } else { files.append(url) }
        }
        do {
            var newJobs: [TransferJob] = []
            for folder in folders {
                let jobID = UUID()
                let staged = try await Task.detached { try staging.stage(folder: folder, jobID: jobID) }.value
                if staged.skippedSymbolicLinks > 0 {
                    lastError = "\(staged.skippedSymbolicLinks) symbolic link(s) in \(staged.rootFolderName ?? "the folder") were skipped."
                }
                newJobs.append(TransferJob(
                    id: jobID, connectionID: connection.id, connectionName: connection.name, destination: destination,
                    rootFolderName: staged.rootFolderName, directories: staged.directories, items: staged.items, verifyContents: verify
                ))
            }
            if !files.isEmpty {
                let jobID = UUID()
                let staged = try await Task.detached { try staging.stage(files: files, jobID: jobID) }.value
                newJobs.append(TransferJob(
                    id: jobID, connectionID: connection.id, connectionName: connection.name, destination: destination,
                    rootFolderName: nil, directories: [], items: staged.items, verifyContents: verify
                ))
            }
            for job in newJobs { await queue.enqueue(job) }
            if !newJobs.isEmpty { background.workStarted() }
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func pause(_ job: TransferJob) { Task { await queue.pause(job.id) } }
    func resume(_ job: TransferJob) { Task { await queue.resume(job.id) }; background.workStarted() }
    func retry(_ job: TransferJob) { Task { await queue.retry(job.id) }; background.workStarted() }
    func cancel(_ job: TransferJob) { Task { await queue.cancel(job.id) } }
    func clearFinished() { Task { await queue.removeFinished(); await downloadQueue.removeFinished() } }

    func pause(_ job: DownloadJob) { Task { await downloadQueue.pause(job.id) } }
    func resume(_ job: DownloadJob) { Task { await downloadQueue.resume(job.id) }; background.workStarted() }
    func retry(_ job: DownloadJob) { Task { await downloadQueue.retry(job.id) }; background.workStarted() }
    func cancel(_ job: DownloadJob) { Task { await downloadQueue.cancel(job.id) } }

    var activeTransferCount: Int {
        jobs.filter { $0.state.isActive }.count + downloads.filter { $0.state.isActive }.count
    }

    var stagingUsedBytes: Int64 { staging.usedBytes() }

    // MARK: Lifecycle

    /// iOS suspends sockets in the background: stop at a durable point and
    /// continue when the app becomes active again.
    private var transferredBytes: Int64 {
        jobs.reduce(0) { $0 + $1.committedBytes } + downloads.reduce(0) { $0 + $1.receivedBytes }
    }

    func didEnterBackground() {
        backgroundStart = (transferredBytes, background.keepsRunningInBackground)
        #if canImport(UIKit)
        // iOS 26+: a continued-processing task keeps transfers running with
        // system progress. Otherwise stop at a durable point.
        if background.keepsRunningInBackground { return }
        var task: UIBackgroundTaskIdentifier = .invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "Pause transfers") {
            UIApplication.shared.endBackgroundTask(task)
        }
        Task {
            await queue.suspendForBackground()
            await downloadQueue.suspendForBackground()
            UIApplication.shared.endBackgroundTask(task)
        }
        #endif
    }

    /// The system ended background time: stop at a durable point.
    func backgroundTimeExpired() async {
        await queue.suspendForBackground()
        await downloadQueue.suspendForBackground()
    }

    func didBecomeActive() {
        if let start = backgroundStart {
            backgroundReport = "continued=\(start.continued) moved=\(transferredBytes - start.bytes) \(background.diagnostics)"
                + (background.lastSubmitError.map { " submitError=\($0)" } ?? "")
            backgroundStart = nil
        }
        Task { await refreshPiPreferences() }
        connections = connectionStore.load()
        mergeSyncedLocations()
        importInbox()
        Task {
            await queue.resumeAfterInterruption()
            await downloadQueue.resumeAfterInterruption()
            background.workStarted()
        }
    }

    /// Runs while the app is open: every minute, transfers stopped by a lost connection are tried again.
    func keepRetryingLostConnections() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled, backgroundStart == nil else { continue }
            await queue.retryLostConnections()
            await downloadQueue.retryLostConnections()
        }
    }
}

enum ProviderFactory {
    static func make(profile: ConnectionProfile, secret: String?) throws -> any StorageProvider {
        switch profile.kind {
        case .smb:
            guard let secret else { throw FileCoreError.missingCredential }
            return SMBProvider(configuration: try SMBProvider.Configuration(profile: profile, password: secret))
        case .homeServices:
            guard let secret else { throw FileCoreError.missingCredential }
            guard let url = URL(string: profile.baseURL) else { throw FileCoreError.invalidConfiguration("invalid URL") }
            return try HomeServicesProvider(baseURL: url, token: secret, root: try profile.validatedRoot())
        case .localFolder:
            guard let bookmark = profile.bookmark else { throw FileCoreError.invalidConfiguration("choose the folder again") }
            var stale = false
            #if os(macOS)
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], bookmarkDataIsStale: &stale)
            #else
            let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
            #endif
            return LocalFolderProvider(rootURL: url, bookmark: bookmark)
        case .webDAV:
            guard let secret else { throw FileCoreError.missingCredential }
            guard let url = URL(string: profile.baseURL) else { throw FileCoreError.invalidConfiguration("invalid URL") }
            return try WebDAVProvider(baseURL: url, root: try profile.validatedRoot(), username: profile.username, password: secret)
        case .sftp:
            guard let secret else { throw FileCoreError.missingCredential }
            guard let pinned = profile.pinnedHostKey else {
                throw FileCoreError.invalidConfiguration("run Test Connection to record the server's host key")
            }
            return SFTPProvider(configuration: .init(
                host: profile.host, port: profile.port ?? 22, root: profile.rootPath,
                username: profile.username, password: secret, pinnedHostKey: pinned
            ))
        }
    }
}
