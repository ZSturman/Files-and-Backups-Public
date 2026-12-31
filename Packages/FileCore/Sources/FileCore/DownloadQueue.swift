import Foundation

/// Where downloaded files are saved on this device.
public enum DownloadDestination: Codable, Hashable, Sendable {
    /// A folder inside the app's Documents directory, stored relative to it
    /// because the container path can change between app updates. On iOS it
    /// appears in Files › On My iPhone › Files & Backups.
    case documents(String)
    /// A folder the app may write: the Mac's Downloads folder or a folder the
    /// user chose (with its security-scoped bookmark).
    case folder(path: String, bookmark: Data?)

    public var displayName: String {
        switch self {
        case .documents(let relative): return relative.isEmpty ? "Files & Backups" : "Files & Backups › \(relative)"
        case .folder(let path, _): return (path as NSString).lastPathComponent
        }
    }
}

public struct DownloadItem: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var remotePath: RemotePath
    /// Path below the job's local folder ("Day 1/photo.jpg"); empty when the
    /// job is a single file.
    public var relativePath: String
    public var size: Int64
    public var state: TransferItemState
    public var bytesReceived: Int64
    public var lastError: String?

    public init(id: UUID = UUID(), remotePath: RemotePath, relativePath: String, size: Int64) {
        self.id = id
        self.remotePath = remotePath
        self.relativePath = relativePath
        self.size = size
        self.state = .queued
        self.bytesReceived = 0
    }
}

public struct DownloadJob: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var connectionID: UUID
    public var connectionName: String
    /// The remote file or folder being downloaded.
    public var source: RemotePath
    public var isFolder: Bool
    public var destination: DownloadDestination
    /// The non-colliding local name actually used ("Report (2).pdf").
    public var resolvedName: String?
    /// Folders below the job's local folder, including empty ones.
    public var directories: [String]
    public var items: [DownloadItem]
    /// False until a folder's contents have been listed.
    public var listed: Bool
    public var createdAt: Date
    public var pauseReason: TransferPauseReason?
    public var failureReason: String?
    public var cancelled: Bool

    public init(
        id: UUID = UUID(), connectionID: UUID, connectionName: String, source: RemotePath, isFolder: Bool,
        destination: DownloadDestination, directories: [String] = [], items: [DownloadItem] = [], listed: Bool = false, createdAt: Date = Date()
    ) {
        self.id = id
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.source = source
        self.isFolder = isFolder
        self.destination = destination
        self.directories = directories
        self.items = items
        self.listed = listed
        self.createdAt = createdAt
        self.cancelled = false
    }

    public var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }
    public var receivedBytes: Int64 {
        items.reduce(0) { $0 + ($1.state == .complete ? $1.size : min($1.bytesReceived, $1.size)) }
    }

    public var displayName: String { resolvedName ?? source.name }

    public var state: TransferJobState {
        if cancelled { return .cancelled }
        if items.contains(where: { $0.state == .transferring }) { return .transferring }
        if pauseReason != nil { return .paused }
        if failureReason != nil { return .failed }
        if listed && items.allSatisfy({ $0.state == .complete || $0.state == .cancelled }) { return .complete }
        if !listed || items.contains(where: { $0.state == .queued || $0.state == .paused }) { return .queued }
        return .failed
    }

    public var isRunnable: Bool {
        !cancelled && pauseReason == nil && failureReason == nil
            && (!listed || items.contains(where: { $0.state == .queued || $0.state == .paused || $0.state == .transferring }))
    }
}

/// Lists what a download will fetch, so the app can check the size first.
public enum DownloadPlanner {
    public struct Plan: Sendable {
        public var directories: [String]
        public var items: [DownloadItem]
        public var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }
    }

    public static func plan(_ item: RemoteItem, provider: any StorageProvider, maxItems: Int = 200_000) async throws -> Plan {
        guard item.isDirectory else {
            return Plan(directories: [], items: [DownloadItem(remotePath: item.path, relativePath: "", size: item.size ?? 0)])
        }
        var directories: [String] = []
        var items: [DownloadItem] = []
        var pending: [(RemotePath, [String])] = [(item.path, [])]
        while let (folder, prefix) = pending.popLast() {
            try Task.checkCancellation()
            for child in try await provider.list(folder) where !child.name.hasPrefix(TempFileUploadSink.tempPrefix) {
                let relative = prefix + [child.name]
                if child.isDirectory {
                    directories.append(relative.joined(separator: "/"))
                    pending.append((child.path, relative))
                } else {
                    items.append(DownloadItem(remotePath: child.path, relativePath: relative.joined(separator: "/"), size: child.size ?? 0))
                }
                guard items.count + directories.count <= maxItems else {
                    throw FileCoreError.unsupported("folders with more than \(maxItems) items; download smaller folders")
                }
            }
        }
        return Plan(directories: directories.sorted(), items: items.sorted { $0.relativePath < $1.relativePath })
    }
}

/// Free space on the volume holding `url`, as iOS reports it for user-requested data.
public func localAvailableBytes(at url: URL) -> Int64 {
    var probe = url
    while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
    let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
    return Int64(values?.volumeAvailableCapacity ?? 0)
}

/// Serial, persistent download queue. Files are written to a hidden partial
/// file next to their final name, resumed from the last persisted offset
/// after an interruption, size-checked, and only then renamed into place.
/// Existing local files are never replaced: the job's top-level name gets a
/// keep-both suffix instead.
public actor DownloadQueue {
    public typealias ProviderFactory = @Sendable (UUID) async throws -> any StorageProvider

    public private(set) var jobs: [DownloadJob]
    private let store: JSONFileStore<[DownloadJob]>
    private let documentsDirectory: URL
    private let providerFactory: ProviderFactory
    private var runner: Task<Void, Never>?
    private var currentJobID: UUID?
    private var currentTask: Task<Void, any Error>?
    private var observers: [UUID: AsyncStream<[DownloadJob]>.Continuation] = [:]
    private var lastPersist = Date.distantPast

    public var chunkSize = 4 << 20
    public var retryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]
    /// Space always left free on this device.
    public var localReserveBytes: Int64 = 500_000_000
    /// Test hook invoked after each chunk is written.
    public var afterChunk: (@Sendable (UUID, Int64) async -> Void)?

    public static let partialSuffix = ".fbdownload"

    public init(storeURL: URL, documentsDirectory: URL, providerFactory: @escaping ProviderFactory) {
        store = JSONFileStore(url: storeURL)
        self.documentsDirectory = documentsDirectory
        self.providerFactory = providerFactory
        var loaded = store.load() ?? []
        for jobIndex in loaded.indices {
            var interrupted = false
            for itemIndex in loaded[jobIndex].items.indices where loaded[jobIndex].items[itemIndex].state == .transferring {
                loaded[jobIndex].items[itemIndex].state = .paused
                interrupted = true
            }
            if interrupted, loaded[jobIndex].pauseReason == nil { loaded[jobIndex].pauseReason = .system }
        }
        jobs = loaded
    }

    public func setChunkSize(_ size: Int) { chunkSize = size }
    public func setRetryDelays(_ delays: [Duration]) { retryDelays = delays }
    public func setLocalReserve(_ bytes: Int64) { localReserveBytes = bytes }
    public func setAfterChunk(_ hook: (@Sendable (UUID, Int64) async -> Void)?) { afterChunk = hook }

    // MARK: Observation

    public func updates() -> AsyncStream<[DownloadJob]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[DownloadJob]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.yield(jobs)
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    private func persist(force: Bool = true) {
        let now = Date()
        if force || now.timeIntervalSince(lastPersist) >= 1 {
            lastPersist = now
            try? store.save(jobs)
        }
        for continuation in observers.values { continuation.yield(jobs) }
    }

    // MARK: Requests

    public func enqueue(_ job: DownloadJob) {
        guard !jobs.contains(where: { $0.id == job.id }) else { return }
        jobs.append(job)
        persist()
        kick()
    }

    public func pause(_ jobID: UUID) {
        guard let index = index(of: jobID), !jobs[index].cancelled else { return }
        jobs[index].pauseReason = .user
        persist()
        if currentJobID == jobID { currentTask?.cancel() }
    }

    public func resume(_ jobID: UUID) {
        guard let index = index(of: jobID), !jobs[index].cancelled else { return }
        jobs[index].pauseReason = nil
        persist()
        kick()
    }

    public func retry(_ jobID: UUID) {
        guard let index = index(of: jobID), !jobs[index].cancelled else { return }
        jobs[index].failureReason = nil
        jobs[index].pauseReason = nil
        for itemIndex in jobs[index].items.indices where jobs[index].items[itemIndex].state == .failed {
            jobs[index].items[itemIndex].state = .queued
            jobs[index].items[itemIndex].lastError = nil
        }
        persist()
        kick()
    }

    /// Stops the job and removes its partial files. Files already saved stay.
    public func cancel(_ jobID: UUID) async {
        guard let index = index(of: jobID), !jobs[index].cancelled else { return }
        jobs[index].cancelled = true
        for itemIndex in jobs[index].items.indices where jobs[index].items[itemIndex].state != .complete {
            jobs[index].items[itemIndex].state = .cancelled
        }
        persist()
        if currentJobID == jobID {
            currentTask?.cancel()
            _ = await currentTask?.result
        }
        let job = jobs[index]
        if let root = try? jobRoot(job) {
            withAccess(job.destination) {
                for item in job.items where item.state != .complete {
                    try? FileManager.default.removeItem(at: partialURL(finalURL(item, job: job, root: root)))
                }
            }
        }
    }

    public func removeFinished() {
        jobs.removeAll { $0.state == .complete || $0.state == .cancelled }
        persist()
    }

    public func suspendForBackground() async {
        guard let jobID = currentJobID, let index = index(of: jobID) else { return }
        if jobs[index].pauseReason == nil { jobs[index].pauseReason = .system }
        persist()
        currentTask?.cancel()
        _ = await currentTask?.result
    }

    public func resumeAfterInterruption() {
        for index in jobs.indices where jobs[index].pauseReason == .system || jobs[index].pauseReason == .connectionLost {
            jobs[index].pauseReason = nil
        }
        persist()
        kick()
    }

    /// Tries again the transfers that gave up because the server was away. Called every minute while the
    /// app is open, so a server that returns is noticed without the user. Transfers the user paused stay paused.
    public func retryLostConnections() {
        let lost = jobs.indices.filter { jobs[$0].pauseReason == .connectionLost }
        guard !lost.isEmpty else { return }
        for index in lost { jobs[index].pauseReason = nil }
        persist()
        kick()
    }

    public func waitUntilIdle() async {
        while let runner { await runner.value }
    }

    public var isRunning: Bool { runner != nil }

    /// Where a finished job's file or folder is on this device.
    public func savedURL(_ jobID: UUID) -> URL? {
        guard let job = jobs.first(where: { $0.id == jobID }), let root = try? jobRoot(job) else { return nil }
        return root
    }

    // MARK: Engine

    private func index(of jobID: UUID) -> Int? { jobs.firstIndex { $0.id == jobID } }

    private func kick() {
        guard runner == nil else { return }
        runner = Task { await self.runLoop() }
    }

    private func runLoop() async {
        while let job = jobs.first(where: \.isRunnable) {
            currentJobID = job.id
            let task = Task { try await self.runJob(job.id) }
            currentTask = task
            _ = await task.result
            currentTask = nil
            currentJobID = nil
            persist()
            if Task.isCancelled { break }
        }
        runner = nil
    }

    private func runJob(_ jobID: UUID) async throws {
        var attempt = 0
        while true {
            guard let index = index(of: jobID), jobs[index].isRunnable else { return }
            do {
                let provider = try await providerFactory(jobs[index].connectionID)
                defer { Task { await provider.disconnect() } }
                try await provider.connect()
                try await prepare(jobID, provider: provider)
                try await downloadPendingItems(jobID, provider: provider)
                return
            } catch is CancellationError {
                markInFlightPaused(jobID)
                return
            } catch FileCoreError.cancelled {
                markInFlightPaused(jobID)
                return
            } catch let error as FileCoreError where error.isTransient {
                markInFlightPaused(jobID)
                guard attempt < retryDelays.count else {
                    if let index = self.index(of: jobID) { jobs[index].pauseReason = .connectionLost }
                    persist()
                    return
                }
                let delay = retryDelays[attempt]
                attempt += 1
                persist()
                do { try await Task.sleep(for: delay) } catch { return }
            } catch {
                markInFlightPaused(jobID)
                if let index = self.index(of: jobID) {
                    jobs[index].failureReason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                }
                persist()
                return
            }
        }
    }

    private func markInFlightPaused(_ jobID: UUID) {
        guard let index = index(of: jobID) else { return }
        for itemIndex in jobs[index].items.indices where jobs[index].items[itemIndex].state == .transferring {
            jobs[index].items[itemIndex].state = jobs[index].cancelled ? .cancelled : .paused
        }
        persist()
    }

    private func destinationURL(_ destination: DownloadDestination) throws -> URL {
        switch destination {
        case .documents(let relative):
            return relative.isEmpty ? documentsDirectory : documentsDirectory.appendingPathComponent(relative, isDirectory: true)
        case .folder(let path, let bookmark):
            guard let bookmark else { return URL(fileURLWithPath: path, isDirectory: true) }
            var stale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            return (try? URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale)) ?? URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    private nonisolated func withAccess<T>(_ destination: DownloadDestination, _ body: () throws -> T) rethrows -> T {
        let scope = Self.startAccess(destination)
        defer { scope?.stopAccessingSecurityScopedResource() }
        return try body()
    }

    /// Starts security-scoped access to a bookmarked folder; nil when none is needed.
    private nonisolated static func startAccess(_ destination: DownloadDestination) -> URL? {
        guard case .folder(_, let bookmark?) = destination else { return nil }
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale) else { return nil }
        return url.startAccessingSecurityScopedResource() ? url : nil
    }

    private func jobRoot(_ job: DownloadJob) throws -> URL {
        guard let name = job.resolvedName else { throw FileCoreError.invalidConfiguration("the download has not started") }
        return try destinationURL(job.destination).appendingPathComponent(name, isDirectory: job.isFolder)
    }

    private nonisolated func finalURL(_ item: DownloadItem, job: DownloadJob, root: URL) -> URL {
        item.relativePath.isEmpty ? root : root.appendingPathComponent(item.relativePath, isDirectory: false)
    }

    private nonisolated func partialURL(_ final: URL) -> URL {
        final.deletingLastPathComponent().appendingPathComponent(".\(final.lastPathComponent)\(Self.partialSuffix)")
    }

    private func prepare(_ jobID: UUID, provider: any StorageProvider) async throws {
        guard var index = index(of: jobID) else { return }
        if !jobs[index].listed {
            let source = jobs[index].source
            let item: RemoteItem
            if jobs[index].isFolder {
                item = RemoteItem(path: source, isDirectory: true, size: nil, modified: nil)
            } else {
                guard let found = try await provider.item(at: source) else { throw FileCoreError.notFound(source) }
                item = found
            }
            let plan = try await DownloadPlanner.plan(item, provider: provider)
            guard let refreshed = self.index(of: jobID) else { return }
            index = refreshed
            jobs[index].directories = plan.directories
            jobs[index].items = plan.items
            jobs[index].listed = true
            persist()
        }
        let job = jobs[index]
        let base = try destinationURL(job.destination)
        try withAccess(job.destination) {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let needed = job.items.filter { $0.state != .complete }.reduce(Int64(0)) { $0 + max(0, $1.size - $1.bytesReceived) }
            let available = localAvailableBytes(at: base)
            guard needed + localReserveBytes <= available else {
                throw FileCoreError.insufficientLocalSpace(needed: needed, available: max(0, available - localReserveBytes))
            }
        }
        if job.resolvedName == nil {
            let name = job.source.isRoot ? job.connectionName : job.source.name
            jobs[index].resolvedName = Self.firstAvailableLocalName(name, in: base)
            persist()
        }
        let root = try jobRoot(jobs[index])
        try withAccess(job.destination) {
            if job.isFolder {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                for directory in job.directories {
                    try FileManager.default.createDirectory(at: root.appendingPathComponent(directory, isDirectory: true), withIntermediateDirectories: true)
                }
            }
        }
    }

    /// "Report.pdf" → "Report (2).pdf" when a file or folder already has the name.
    public static func firstAvailableLocalName(_ name: String, in folder: URL) -> String {
        for attempt in 1...9_999 {
            let candidate = CollisionNaming.candidate(for: name, attempt: attempt)
            let url = folder.appendingPathComponent(candidate)
            if !FileManager.default.fileExists(atPath: url.path),
               !FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(".\(candidate)\(partialSuffix)").path) {
                return candidate
            }
        }
        return "\(name) \(UUID().uuidString.prefix(8))"
    }

    private func downloadPendingItems(_ jobID: UUID, provider: any StorageProvider) async throws {
        guard let jobIndex = index(of: jobID) else { return }
        let itemIDs = jobs[jobIndex].items.filter { !$0.state.isFinished && $0.state != .failed }.map(\.id)
        for itemID in itemIDs {
            try Task.checkCancellation()
            guard let jobIndex = index(of: jobID), jobs[jobIndex].isRunnable else { return }
            do {
                try await downloadItem(jobID: jobID, itemID: itemID, provider: provider)
            } catch let error as FileCoreError {
                switch error {
                case .cancelled, .unreachable, .protocolError, .authenticationFailed, .missingCredential, .insufficientLocalSpace:
                    throw error
                default:
                    setItemFailed(jobID, itemID, error)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
                throw FileCoreError.insufficientLocalSpace(needed: 0, available: 0)
            } catch {
                setItemFailed(jobID, itemID, error)
            }
        }
        if let jobIndex = index(of: jobID), jobs[jobIndex].items.contains(where: { $0.state == .failed }) {
            jobs[jobIndex].failureReason = "\(jobs[jobIndex].items.filter { $0.state == .failed }.count) file(s) could not be downloaded."
            persist()
        }
    }

    private func setItemFailed(_ jobID: UUID, _ itemID: UUID, _ error: any Error) {
        mutateItem(jobID, itemID) {
            $0.state = .failed
            $0.lastError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        persist()
    }

    private func mutateItem(_ jobID: UUID, _ itemID: UUID, _ body: (inout DownloadItem) -> Void) {
        guard let jobIndex = index(of: jobID),
              let itemIndex = jobs[jobIndex].items.firstIndex(where: { $0.id == itemID }) else { return }
        body(&jobs[jobIndex].items[itemIndex])
    }

    private func downloadItem(jobID: UUID, itemID: UUID, provider: any StorageProvider) async throws {
        guard let job = jobs.first(where: { $0.id == jobID }), let item = job.items.first(where: { $0.id == itemID }) else { return }
        let final = finalURL(item, job: job, root: try jobRoot(job))
        let partial = partialURL(final)
        let scope = Self.startAccess(job.destination)
        defer { scope?.stopAccessingSecurityScopedResource() }

        let manager = FileManager.default
        try manager.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        var offset: Int64 = 0
        if manager.fileExists(atPath: partial.path) {
            let existing = Int64((try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            offset = min(existing, item.bytesReceived)
        } else if manager.fileExists(atPath: final.path), item.bytesReceived >= item.size,
                  Int64((try? final.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1) == item.size {
            // Renamed into place just before the process ended.
            mutateItem(jobID, itemID) { $0.state = .complete }
            persist()
            return
        } else {
            guard manager.createFile(atPath: partial.path, contents: nil) else {
                throw FileCoreError.permissionDenied("cannot write to \(final.deletingLastPathComponent().lastPathComponent)")
            }
        }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(offset))
        try handle.seek(toOffset: UInt64(offset))

        mutateItem(jobID, itemID) {
            $0.state = .transferring
            $0.bytesReceived = offset
            $0.lastError = nil
        }
        persist()

        while offset < item.size {
            try Task.checkCancellation()
            let length = Int(min(Int64(chunkSize), item.size - offset))
            let data = try await provider.read(item.remotePath, offset: offset, length: length)
            guard !data.isEmpty else { break }
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            mutateItem(jobID, itemID) { $0.bytesReceived = offset }
            persist(force: false)
            if let afterChunk { await afterChunk(itemID, offset) }
        }
        try handle.synchronize()
        try handle.close()
        guard offset == item.size else {
            throw FileCoreError.verificationFailed("\(item.remotePath) changed on the server during the download (\(offset) of \(item.size) bytes)")
        }
        var target = final
        if manager.fileExists(atPath: target.path) {
            target = final.deletingLastPathComponent().appendingPathComponent(
                Self.firstAvailableLocalName(final.lastPathComponent, in: final.deletingLastPathComponent()))
        }
        try manager.moveItem(at: partial, to: target)
        mutateItem(jobID, itemID) {
            $0.state = .complete
            $0.bytesReceived = $0.size
        }
        persist()
    }
}

/// One Codable value in a JSON file, written atomically.
public final class JSONFileStore<Value: Codable>: @unchecked Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.fileCore.decode(Value.self, from: data)
    }

    public func save(_ value: Value) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder.fileCore.encode(value)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }
}
