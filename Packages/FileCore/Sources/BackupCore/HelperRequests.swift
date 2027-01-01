import Foundation

/// What the app can ask the Mac helper to do. The app is sandboxed and may
/// only drop a request file into the helper's `requests` folder (after the
/// user allowed that folder once); the helper validates every request and
/// writes one response file the app can read. No request can carry a
/// password, delete a saved version, or write into existing files.
public struct HelperRequest: Codable, Hashable, Sendable, Identifiable {
    public enum Action: Codable, Hashable, Sendable {
        case backUpNow(jobID: String)
        case stopBackup(jobID: String)
        case setSchedule(jobID: String, hour: Int, minute: Int)
        case setEnabled(jobID: String, enabled: Bool)
        case addBackup(name: String, sourcePath: String, storage: Storage, hour: Int, minute: Int)
        case listVersions(jobID: String)
        case listFolder(jobID: String, versionID: String, path: String)
        /// Copies items of one folder into a new folder inside `into`.
        case restore(jobID: String, versionID: String, folder: String, names: [String], into: String)
    }

    public enum Storage: Codable, Hashable, Sendable {
        /// The storage another backup already uses.
        case sameAs(jobID: String)
        /// A folder on this Mac or an attached drive: new, empty, or already
        /// created by the helper.
        case folder(path: String)
    }

    public var id: UUID
    public var createdAt: Date
    public var action: Action

    public init(_ action: Action, id: UUID = UUID(), createdAt: Date = Date()) {
        self.id = id
        self.createdAt = createdAt
        self.action = action
    }
}

public struct BackupVersion: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var date: Date

    public init(id: String, date: Date) {
        self.id = id
        self.date = date
    }
}

public struct BackupEntry: Codable, Hashable, Sendable, Identifiable {
    public var path: String
    public var name: String
    public var isFolder: Bool
    public var size: Int64?
    public var modified: Date?
    public var id: String { path }

    public init(path: String, name: String, isFolder: Bool, size: Int64?, modified: Date?) {
        self.path = path
        self.name = name
        self.isFolder = isFolder
        self.size = size
        self.modified = modified
    }
}

public struct HelperResponse: Codable, Hashable, Sendable {
    public enum State: String, Codable, Sendable { case working, done, failed }
    public var id: UUID
    public var state: State
    public var updatedAt: Date
    public var message: String?
    public var progress: Double?
    public var jobID: String?
    public var versions: [BackupVersion]?
    public var entries: [BackupEntry]?
    public var restoredTo: String?
    public var restoredFiles: Int?

    public init(id: UUID, state: State, updatedAt: Date) {
        self.id = id
        self.state = state
        self.updatedAt = updatedAt
    }
}

extension AgentPaths {
    public var requestsDirectory: URL { home.appendingPathComponent("requests", isDirectory: true) }
    public var responsesDirectory: URL { home.appendingPathComponent("responses", isDirectory: true) }

    public func loadResponse(_ id: UUID) -> HelperResponse? {
        guard let data = try? Data(contentsOf: responsesDirectory.appendingPathComponent("\(id.uuidString).json")) else { return nil }
        return try? JSONDecoder.backup.decode(HelperResponse.self, from: data)
    }

    /// Written by the app. `folder` is the requests folder it may write to.
    public static func write(_ request: HelperRequest, into folder: URL) throws {
        let data = try JSONEncoder.backup.encode(request)
        try data.write(to: folder.appendingPathComponent("\(request.id.uuidString).json"), options: .atomic)
    }
}

#if os(macOS)
import Security

/// Carries out request files. Runs in its own short-lived launchd job, so
/// browsing and restoring stay quick while the nightly backup is running.
public final class HelperRequestService: @unchecked Sendable {
    let paths: AgentPaths
    let logger: AgentLogger
    /// Tests inject a runner with a fake clock or restic.
    public var makeRunner: @Sendable (AgentConfiguration) -> BackupRunner
    /// Updates launchd after a schedule change; nil in tests.
    public var schedulesChanged: (@Sendable () -> Void)?
    /// Keeps a recovery copy of a generated password in the Keychain.
    public var storeRecoveryCopy: @Sendable (_ secret: String, _ id: String) throws -> Void = { _, _ in }
    private let configurationLock = NSLock()

    public static let maximumAge: TimeInterval = 3600
    static let maximumSize = 64 * 1024

    public init(paths: AgentPaths) {
        self.paths = paths
        self.logger = AgentLogger(paths: paths)
        self.makeRunner = { BackupRunner(paths: paths, configuration: $0) }
    }

    /// Serves requests until none has arrived for `idle` seconds.
    public func serve(idle: TimeInterval = 90, poll: TimeInterval = 0.2) async {
        try? prepare()
        removeOldResponses()
        await withTaskGroup(of: Void.self) { group in
            var last = Date()
            let active = Counter()
            while Date().timeIntervalSince(last) < idle || active.value > 0 {
                for request in takeRequests() {
                    last = Date()
                    active.add(1)
                    group.addTask { await self.handle(request); active.add(-1) }
                }
                try? await Task.sleep(for: .seconds(poll))
            }
        }
    }

    func prepare() throws {
        try paths.prepare()
        for folder in [paths.requestsDirectory, paths.responsesDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }

    private func removeOldResponses() {
        let files = (try? FileManager.default.contentsOfDirectory(at: paths.responsesDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(modified) > 86_400 { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Reads and removes the waiting request files. Anything that is not a
    /// small regular file of this user with a matching name is dropped.
    func takeRequests() -> [HelperRequest] {
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(at: paths.requestsDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }.compactMap { file in
            defer { try? manager.removeItem(at: file) }
            guard let attributes = try? manager.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  ((attributes[.size] as? NSNumber)?.intValue ?? .max) <= Self.maximumSize,
                  let data = try? Data(contentsOf: file),
                  let request = try? JSONDecoder.backup.decode(HelperRequest.self, from: data),
                  request.id.uuidString == file.deletingPathExtension().lastPathComponent,
                  // An old "Back Up Now" must not fire days later.
                  abs(Date().timeIntervalSince(request.createdAt)) < Self.maximumAge else {
                logger.log("request ignored: not valid or too old")
                return nil
            }
            return request
        }.sorted { $0.createdAt < $1.createdAt }
    }

    func respond(_ response: HelperResponse) {
        var response = response
        response.updatedAt = Date()
        guard let data = try? JSONEncoder.backup.encode(response) else { return }
        try? writePrivate(data, to: paths.responsesDirectory.appendingPathComponent("\(response.id.uuidString).json"))
    }

    public func handle(_ request: HelperRequest) async {
        var response = HelperResponse(id: request.id, state: .working, updatedAt: Date())
        respond(response)
        do {
            try await perform(request.action, response: &response)
            response.state = .done
        } catch {
            response.state = .failed
            response.message = redact((error as? LocalizedError)?.errorDescription ?? "\(error)", sourcePath: nil)
        }
        response.progress = nil
        respond(response)
    }

    private func perform(_ action: HelperRequest.Action, response: inout HelperResponse) async throws {
        let configuration = try paths.loadConfiguration()
        let runner = makeRunner(configuration)
        switch action {
        case .backUpNow(let id):
            response.jobID = id
            logger.log("request: back up \(try runner.job(id).id) now")
            try? FileManager.default.removeItem(at: paths.cancelFile(for: id))
            _ = try await runner.run(try runner.job(id), reason: .manual)
        case .stopBackup(let id):
            let job = try runner.job(id)
            guard runner.isLocked(job) else { throw BackupError.invalidConfiguration("this backup is not running") }
            FileManager.default.createFile(atPath: paths.cancelFile(for: id).path, contents: nil, attributes: [.posixPermissions: 0o600])
        case .setSchedule(let id, let hour, let minute):
            guard (0...23).contains(hour), (0...59).contains(minute) else { throw BackupError.invalidConfiguration("the time is not valid") }
            try edit(id) { $0.schedule = DailySchedule(hour: hour, minute: minute) }
            try markChanged(id, hour: hour, minute: minute)
            schedulesChanged?()
        case .setEnabled(let id, let enabled):
            try edit(id) { $0.enabled = enabled }
            schedulesChanged?()
        case .addBackup(let name, let source, let storage, let hour, let minute):
            response.jobID = try await addBackup(name: name, sourcePath: source, storage: storage, hour: hour, minute: minute)
            schedulesChanged?()
        case .listVersions(let id):
            response.versions = try await runner.snapshots(try runner.job(id)).sorted { $0.time > $1.time }.map { BackupVersion(id: $0.id, date: $0.time) }
        case .listFolder(let id, let version, let path):
            response.entries = try await runner.list(try runner.job(id), versionID: version, folder: path)
        case .restore(let id, let version, let folder, let names, let into):
            let job = try runner.job(id)
            let started = response
            let result = try await runner.restoreItems(job, versionID: version, folder: folder, names: names, into: into) { [self] value in
                var progress = started
                progress.progress = value
                respond(progress)
            }
            response.restoredTo = result.folder
            response.restoredFiles = result.files
        }
    }

    private func edit(_ id: String, _ change: (inout BackupJobConfiguration) -> Void) throws {
        try configurationLock.withLock {
            var configuration = try paths.loadConfiguration()
            guard let index = configuration.jobs.firstIndex(where: { $0.id == id }) else { throw BackupError.invalidConfiguration("no backup named \(id)") }
            change(&configuration.jobs[index])
            try paths.saveConfiguration(configuration)
        }
    }

    /// Moving a backup to a time earlier today must not start one right away.
    private func markChanged(_ id: String, hour: Int, minute: Int) throws {
        guard let job = try paths.loadConfiguration().jobs.first(where: { $0.id == id }) else { return }
        let store = StatusStore(paths: paths)
        var status = store.load(job)
        guard status.state != .running else { return }
        let slot = job.schedule.mostRecentSlot(atOrBefore: Date(), calendar: .current)
        if let success = status.scheduler.lastScheduledSuccessAt, Date().timeIntervalSince(success) < Scheduler.catchUpInterval {
            status.scheduler.lastHandledSlot = max(slot, status.scheduler.lastHandledSlot ?? slot)
        }
        status.nextScheduledAt = job.schedule.nextSlot(after: Date(), calendar: .current)
        store.save(status)
    }

    /// Adds a backup after proving that its storage works. The password is
    /// shared with an existing backup, or generated on the first one.
    func addBackup(name: String, sourcePath: String, storage: HelperRequest.Storage, hour: Int, minute: Int) async throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80 else { throw BackupError.invalidConfiguration("the backup needs a name") }
        guard (0...23).contains(hour), (0...59).contains(minute) else { throw BackupError.invalidConfiguration("the time is not valid") }
        let source = URL(fileURLWithPath: sourcePath).standardizedFileURL.path
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source, isDirectory: &isFolder), isFolder.boolValue, source != "/" else {
            throw BackupError.sourceUnavailable("the chosen folder does not exist")
        }
        var configuration = try paths.loadConfiguration()
        let id = Self.newID(name, existing: Set(configuration.jobs.map(\.id)))
        var password: PasswordSource
        let destination: BackupDestination
        var create = false
        switch storage {
        case .sameAs(let other):
            guard let job = configuration.jobs.first(where: { $0.id == other }) else { throw BackupError.invalidConfiguration("the chosen storage is no longer used by a backup") }
            destination = job.destination
            password = job.password
        case .folder(let path):
            let folder = URL(fileURLWithPath: path).standardizedFileURL.path
            guard folder != source, !folder.hasPrefix(source + "/") else { throw BackupError.invalidConfiguration("a backup cannot be stored inside the folder it protects") }
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            destination = .localRepository(path: folder, volumeUUID: try VolumeIdentity.of(path: folder).uuid)
            let contents = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0 != ".DS_Store" }
            create = contents.isEmpty
            if let existing = configuration.jobs.first(where: { $0.destination == destination }) ?? configuration.jobs.first(where: \.enabled) ?? configuration.jobs.first {
                password = existing.password
            } else {
                password = try generatePassword(id: id)
            }
        }
        guard !configuration.jobs.contains(where: { $0.sourcePath == source && $0.destination == destination && $0.enabled }) else {
            throw BackupError.invalidConfiguration("this folder is already backed up there")
        }
        var job = BackupJobConfiguration(id: id, name: name, sourcePath: source, destination: destination, password: password,
                                         schedule: DailySchedule(hour: hour, minute: minute), excludes: [".DS_Store", "node_modules", ".Trash"])
        job.excludeCaches = true
        let runner = makeRunner(AgentConfiguration(jobs: [job], resticPath: configuration.resticPath))
        if create { try await runner.initializeRepository(job) } else { _ = try await runner.snapshots(job) }
        try configurationLock.withLock {
            configuration = try paths.loadConfiguration()
            configuration.jobs.append(job)
            try paths.saveConfiguration(configuration)
        }
        logger.log("request: added job \(id)")
        return id
    }

    static func newID(_ name: String, existing: Set<String>) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var base = ""
        for scalar in folded.unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) { base.unicodeScalars.append(scalar) } else if !base.isEmpty, !base.hasSuffix("-") { base += "-" }
        }
        base = String(base.prefix(36)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if base.isEmpty { base = "backup" }
        var id = base, n = 2
        while existing.contains(id) { id = "\(base)-\(n)"; n += 1 }
        return id
    }

    private func generatePassword(id: String) throws -> PasswordSource {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw BackupError.passwordUnavailable("could not generate a password") }
        let secret = bytes.map { String(format: "%02x", $0) }.joined()
        try storeRecoveryCopy(secret, id)
        try writePrivate(Data((secret + "\n").utf8), to: paths.secretsDirectory.appendingPathComponent("\(id).password"))
        return .privateFile("\(id).password")
    }
}

private final class Counter: @unchecked Sendable {
    private var count = 0
    private let lock = NSLock()
    var value: Int { lock.withLock { count } }
    func add(_ n: Int) { lock.withLock { count += n } }
}

extension BackupRunner {
    /// The contents of one folder in a saved version.
    public func list(_ job: BackupJobConfiguration, versionID: String, folder: String) async throws -> [BackupEntry] {
        let folder = try Self.validate(folder: folder)
        let data = try await runCapturing(["ls", "--json", try ResticCommand.validateSnapshotID(versionID), folder], job: job)
        return ResticOutput.parseEntries(data, in: folder)
    }

    /// Copies items into a new, dated folder inside `into`. Nothing that
    /// already exists is changed, whatever the names are.
    func restoreItems(_ job: BackupJobConfiguration, versionID: String, folder: String, names: [String], into: String,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> (folder: String, files: Int) {
        let id = try ResticCommand.validateSnapshotID(versionID)
        let folder = try Self.validate(folder: folder)
        guard names.allSatisfy({ !$0.isEmpty && !$0.contains("/") && $0 != "." && $0 != ".." }) else {
            throw BackupError.invalidConfiguration("an item name is not valid")
        }
        let parent = URL(fileURLWithPath: into).standardizedFileURL
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let target = parent.appendingPathComponent("Restored \(formatter.string(from: Date()))", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        // Refuses an existing folder, so two restores never mix.
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var arguments = ResticCommand.backendOptions(job) + ["restore", "\(id):\(folder)", "--target", target.path, "--json"]
        for name in names { arguments += ["--include", "/" + Self.escapePattern(name)] }
        let repository = try validateDestination(job)
        var scratch = JobStatus(jobID: job.id, jobName: job.name)
        let result = try await execute(arguments, environment: try resticEnvironment(job, repository: repository), job: job, status: &scratch,
                                       guardVolume: false, recordsStatus: false, onProgress: progress)
        let files = Self.countFiles(target)
        guard result.code == 0 else {
            if files == 0 { try? FileManager.default.removeItem(at: target) }
            throw BackupError.resticFailed(code: result.code, message: redact(result.tail, sourcePath: job.sourcePath))
        }
        guard files > 0 || !Self.isEmpty(target) else {
            try? FileManager.default.removeItem(at: target)
            throw BackupError.invalidConfiguration("the chosen items are not in this saved version")
        }
        logger.log("job \(job.id): restored \(files) file(s) from \(id.prefix(8)) into a new folder")
        return (target.path, files)
    }

    static func isEmpty(_ url: URL) -> Bool { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).isEmpty }

    static func countFiles(_ url: URL) -> Int {
        var count = 0
        for case let file as URL in FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]) ?? .init()
        where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { count += 1 }
        return count
    }

    static func validate(folder: String) throws -> String {
        guard folder.hasPrefix("/"), !folder.split(separator: "/").contains("..") else { throw BackupError.invalidConfiguration("the folder is not valid") }
        return folder
    }

    /// restic treats `* ? [ \` in `--include` as patterns; names are literal.
    static func escapePattern(_ name: String) -> String {
        name.reduce(into: "") { result, character in
            if "\\*?[]".contains(character) { result.append("\\") }
            result.append(character)
        }
    }
}
#endif

extension ResticOutput {
    /// `restic ls --json <version> <folder>`: direct children, folders first.
    static func parseEntries(_ data: Data, in folder: String) -> [BackupEntry] {
        let prefix = folder == "/" ? "/" : folder + "/"
        return data.split(separator: UInt8(ascii: "\n")).compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let path = object["path"] as? String, let type = object["type"] as? String,
                  path.hasPrefix(prefix), path != folder, !path.dropFirst(prefix.count).contains("/") else { return nil }
            return BackupEntry(path: path, name: object["name"] as? String ?? (path as NSString).lastPathComponent, isFolder: type == "dir",
                               size: (object["size"] as? NSNumber)?.int64Value, modified: (object["mtime"] as? String).flatMap(parseDate))
        }
        .sorted { ($0.isFolder ? 0 : 1, $0.name.localizedLowercase) < ($1.isFolder ? 0 : 1, $1.name.localizedLowercase) }
    }
}
