#if os(iOS)
import FileCore
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A photo or video from the Photos picker, copied to a temporary file.
struct PickedMediaFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoImport/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: target)
            return PickedMediaFile(url: target)
        }
    }
}

enum PhotoImport {
    /// Copies picked photos/videos and queues them as one upload.
    @MainActor
    static func upload(_ items: [PhotosPickerItem], to connection: ConnectionProfile, folder: RemotePath, model: AppModel) async {
        var urls: [URL] = []
        for item in items {
            do {
                if let file = try await item.loadTransferable(type: PickedMediaFile.self) { urls.append(file.url) }
            } catch {
                model.lastError = "A photo could not be read: \(error.localizedDescription)"
            }
        }
        guard !urls.isEmpty else { return }
        await model.enqueueUpload(urls: urls, connection: connection, destination: folder)
        for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }
}

/// What this iPhone/iPad backs up and where. Stored in the App Group defaults.
struct PhoneBackupSettings: Codable, Equatable {
    struct Folder: Codable, Equatable, Identifiable {
        var id = UUID()
        var name: String
        var bookmark: Data
    }

    var destinationID: UUID?
    var deviceName: String = UIDevice.current.model
    var includePhotos = false
    var folders: [Folder] = []
    var automatic = true
}

/// Records what has already been copied, so each run sends only new items.
struct PhoneBackupManifest: Codable {
    struct FileRecord: Codable, Equatable {
        var size: Int64
        var modified: Date?
    }

    var destinationID: UUID?
    var assets: Set<String> = []
    var files: [String: FileRecord] = [:]
    var lastBackup: Date?
    var lastItemCount = 0
    /// Items the last run could not read. Optional: records saved before build 10 lack it.
    var unreadable: Int?
}

/// Copies new photos/videos and new or changed files from chosen folders
/// into `Device Backups/<device name>/` on one location, in batches through
/// the normal upload queue (verified, keep-both, resumable).
///
/// This is a copy, not a versioned snapshot: a changed file is kept as a new
/// copy ("Notes (2).txt"), and deleting on the phone deletes nothing in the
/// backup. When the location's Backups limit is full the run stops; it
/// never removes older photos to make room.
@MainActor
@Observable
final class PhoneBackupController {
    private weak var model: AppModel?
    private let settingsKey = AppModel.testScoped("phoneBackup.settings.v1")
    private let manifestStore: JSONFileStore<PhoneBackupManifest>

    var settings: PhoneBackupSettings {
        didSet { if let data = try? JSONEncoder().encode(settings) { AppModel.defaults.set(data, forKey: settingsKey) } }
    }
    private(set) var manifest: PhoneBackupManifest
    private(set) var running = false
    private(set) var status: String?
    private(set) var problem: String?
    private var runTask: Task<Void, Never>?
    /// UI tests only: back up just this many of the newest photos.
    var testPhotoLimit: Int?
    /// Identical copies already on the destination (size and SHA-256), for this run.
    private var copies: ExistingCopyFinder?
    /// Items this run could not read and left for the next one.
    private var skipped = UnreadableItems()
    /// Marks the transfer jobs Phone Backup queues.
    static let jobLabel = " · Phone Backup"

    static let batchBytes: Int64 = 1_500_000_000
    static let batchItems = 150

    init(model: AppModel) {
        self.model = model
        manifestStore = JSONFileStore(url: model.appSupport.appendingPathComponent("PhoneBackup/manifest.json"))
        manifest = manifestStore.load() ?? PhoneBackupManifest()
        settings = AppModel.defaults.data(forKey: settingsKey).flatMap { try? JSONDecoder().decode(PhoneBackupSettings.self, from: $0) } ?? PhoneBackupSettings()
    }

    var destination: ConnectionProfile? { model?.connections.first { $0.id == settings.destinationID } }
    var isConfigured: Bool { destination != nil && (settings.includePhotos || !settings.folders.isEmpty) }

    func lastBackup(for connectionID: UUID) -> BackupMoment? {
        guard manifest.destinationID == connectionID, let date = manifest.lastBackup else { return nil }
        let what = [settings.includePhotos ? "Photos" : nil, settings.folders.isEmpty ? nil : "\(settings.folders.count) folder\(settings.folders.count == 1 ? "" : "s")"]
            .compactMap { $0 }.joined(separator: " & ")
        return BackupMoment(date: date, source: "\(settings.deviceName)\(what.isEmpty ? "" : " · " + what)", overdue: Date().timeIntervalSince(date) > 7 * 86_400)
    }

    var remoteRoot: RemotePath {
        let name = settings.deviceName.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
        return (try? RemotePath(components: ["Device Backups", name.isEmpty ? "iPhone" : name])) ?? .root
    }

    /// Runs when the app opens if automatic backup is on and a day has passed.
    func backUpIfDue() {
        guard settings.automatic, isConfigured, !running else { return }
        if let last = manifest.lastBackup, Date().timeIntervalSince(last) < 86_400 { return }
        backUpNow()
    }

    func backUpNow() {
        guard !running else { return }
        // Set before the task starts so a second call (the automatic run at
        // launch and a tap on Back Up Now) cannot start a concurrent run.
        running = true
        runTask = Task { await run() }
    }

    func stop() {
        runTask?.cancel()
    }

    /// UI tests: a disposable folder (two files, one nested) as the only source.
    func useTestFixture(destination: UUID?) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneBackupFixture-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("Nested"), withIntermediateDirectories: true)
        try? Data("phone backup fixture\n".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        try? Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 13) }).write(to: folder.appendingPathComponent("Nested/data.bin"))
        if ProcessInfo.processInfo.environment["FB_UITEST_PHONE_BACKUP_UNREADABLE"] == "1" {
            // Sorted first, so a run that stops at it would copy nothing.
            let locked = folder.appendingPathComponent("0-locked.txt")
            try? Data("unreadable\n".utf8).write(to: locked)
            try? FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        }
        guard let bookmark = try? folder.bookmarkData() else { return }
        settings = PhoneBackupSettings(destinationID: destination, deviceName: "UITest \(UIDevice.current.model)", includePhotos: false,
                                       folders: [.init(name: folder.lastPathComponent, bookmark: bookmark)], automatic: false)
        manifest = PhoneBackupManifest()
    }

    /// UI tests: the newest `limit` photos from the real library (read only) as the only source.
    func useTestPhotos(destination: UUID?, limit: Int) {
        settings = PhoneBackupSettings(destinationID: destination, deviceName: "UITest Photos", includePhotos: true, folders: [], automatic: false)
        testPhotoLimit = limit
        manifest = PhoneBackupManifest()
    }

    private func run() async {
        defer { running = false; runTask = nil }
        guard let model, let destination else { return }
        problem = nil
        skipped = UnreadableItems()
        if manifest.destinationID != destination.id {
            // A new destination starts a fresh copy there.
            manifest = PhoneBackupManifest(destinationID: destination.id)
        }
        var sent = 0
        var found = 0
        do {
            try await finishEarlierBatches(destination, model: model)
            status = "Preparing \(destination.name)…"
            let provider = try model.provider(for: destination)
            try await provider.connect()
            defer { Task { await provider.disconnect() } }
            try await forgetMissingCopies(using: provider)
            try await ensureFolder(remoteRoot, on: destination)
            copies = ExistingCopyFinder(provider: provider)
            defer { copies = nil }
            if settings.includePhotos {
                let result = try await backUpPhotos(model: model, destination: destination)
                sent += result.sent
                found += result.found
            }
            for folder in settings.folders {
                let result = try await backUpFolder(folder, model: model, destination: destination)
                sent += result.sent
                found += result.found
            }
            manifest.lastBackup = Date()
            manifest.lastItemCount = sent
            manifest.unreadable = skipped.names.count
            problem = skipped.summary
            try? manifestStore.save(manifest)
            let already = found == 0 ? "" : " \(found) item\(found == 1 ? " was" : "s were") already on \(destination.name)."
            status = sent == 0
                ? (problem == nil ? "Up to date." : "Everything else is up to date.") + (already.isEmpty ? " Nothing new to back up." : already)
                : "Backed up \(sent) new item\(sent == 1 ? "" : "s")." + already
            await model.refreshSummary(destination)
        } catch is CancellationError {
            status = "Stopped. \(sent) item\(sent == 1 ? "" : "s") backed up; the rest continue next time."
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            status = nil
        }
        try? manifestStore.save(manifest)
    }

    /// The record of what was copied is only true while the copies exist. When
    /// the location no longer has the Photos folder or a chosen folder, its
    /// items count as not backed up and are sent again, instead of the app
    /// reporting "Up to date" for a backup that is gone. An unreachable
    /// location throws and changes nothing.
    private func forgetMissingCopies(using provider: any StorageProvider) async throws {
        var missing = false
        if !manifest.assets.isEmpty, try await provider.item(at: remoteRoot.appending("Photos")) == nil {
            manifest.assets = []
            missing = true
        }
        for folder in settings.folders {
            let prefix = "\(folder.id.uuidString)/"
            guard manifest.files.keys.contains(where: { $0.hasPrefix(prefix) }),
                  try await provider.item(at: remoteRoot.appending("Folders").appending(folder.name)) == nil else { continue }
            manifest.files = manifest.files.filter { !$0.key.hasPrefix(prefix) }
            missing = true
        }
        guard missing else { return }
        manifest.lastBackup = nil
        try? manifestStore.save(manifest)
    }

    /// A batch queued by an earlier run (the app was closed or the device
    /// restarted mid-backup) stays in the transfer queue and resumes from its
    /// last verified offset. Let it finish first, so its files are on the
    /// location before this run looks for them instead of being sent twice.
    private func finishEarlierBatches(_ destination: ConnectionProfile, model: AppModel) async throws {
        var resumed = Set<UUID>()
        while true {
            let pending = await model.queue.jobs.filter {
                $0.connectionID == destination.id && $0.connectionName.hasSuffix(Self.jobLabel) && $0.isUnfinished
            }
            guard !pending.isEmpty else { return }
            for job in pending where job.state == .paused {
                guard resumed.insert(job.id).inserted else {
                    throw FileCoreError.unreachable("the previous backup to \(destination.name) has not finished; it continues the next time Files & Backups is open and connected")
                }
                await model.queue.resume(job.id)
            }
            status = "Finishing the previous backup…"
            try await Task.sleep(for: .seconds(1))
        }
    }

    private func ensureFolder(_ path: RemotePath, on connection: ConnectionProfile) async throws {
        guard let model else { return }
        let provider = try model.provider(for: connection)
        try await provider.connect()
        defer { Task { await provider.disconnect() } }
        var current = RemotePath.root
        for component in path.components {
            current = try current.appending(component)
            if let existing = try await provider.item(at: current) {
                guard existing.isDirectory else { throw FileCoreError.notADirectory(current) }
            } else {
                do { try await provider.createDirectory(current) } catch FileCoreError.alreadyExists {}
            }
        }
    }

    /// True when an identical copy (same size and SHA-256) of the local file is
    /// already in `folder` under its name or a keep-both name such as
    /// "IMG_0001 (2).HEIC": sent by an earlier run whose record was lost (app
    /// reinstalled, run interrupted), so it is recorded instead of sent again.
    /// A different file that only shares the name and size is still sent.
    private func alreadyBackedUp(_ localURL: URL, named name: String, in folder: RemotePath) async throws -> Bool {
        guard let copies else { return false }
        return try await copies.existingCopy(of: localURL, named: name, in: folder) != nil
    }

    // MARK: Photos

    private func backUpPhotos(model: AppModel, destination: ConnectionProfile) async throws -> (sent: Int, found: Int) {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw FileCoreError.permissionDenied("allow Photos access for Files & Backups in Settings to back up photos")
        }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: testPhotoLimit == nil)]
        if let testPhotoLimit {
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            options.fetchLimit = testPhotoLimit
        }
        let result = PHAsset.fetchAssets(with: options)
        var pending: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in
            if !self.manifest.assets.contains(asset.localIdentifier) { pending.append(asset) }
        }
        if testPhotoLimit != nil { pending.reverse() }
        let folder = try remoteRoot.appending("Photos")
        try await ensureFolder(folder, on: destination)
        var sent = 0
        var found = 0
        var index = 0
        while index < pending.count {
            try Task.checkCancellation()
            let exportFolder = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneBackup/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: exportFolder) }
            var entries: [(url: URL, relativePath: String)] = []
            var batchAssets: [String] = []
            var batchBytes: Int64 = 0
            // Ends when the batch is full; unreadable items don't count towards it.
            while index < pending.count, batchAssets.count < Self.batchItems, batchBytes < Self.batchBytes {
                let asset = pending[index]
                index += 1
                self.status = "Copying photos and videos (\(index) of \(pending.count))…"
                var missing: [(URL, String)] = []
                let files: [(URL, String)]
                do {
                    files = try await export(asset, into: exportFolder)
                    skipped.read()
                } catch {
                    try Task.checkCancellation()
                    let name = PHAssetResource.assetResources(for: asset).first?.originalFilename
                    try skipped.skip(name ?? "a photo", because: error)
                    continue
                }
                for (url, relative) in files {
                    let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    let path = folder.appending(try RemotePath(relative))
                    if try await !alreadyBackedUp(url, named: path.name, in: path.parent ?? folder) {
                        missing.append((url, relative))
                        batchBytes += size
                    }
                }
                if missing.isEmpty { found += 1 } else { sent += 1 }
                entries += missing
                batchAssets.append(asset.localIdentifier)
            }
            try await upload(entries, to: folder, destination: destination, model: model)
            manifest.assets.formUnion(batchAssets)
            try? manifestStore.save(manifest)
        }
        return (sent, found)
    }

    /// The original photo or video (plus a Live Photo's video) as files,
    /// placed under "YYYY/MM/".
    private func export(_ asset: PHAsset, into folder: URL) async throws -> [(URL, String)] {
        let resources = PHAssetResource.assetResources(for: asset)
        let wanted = resources.filter { [.photo, .video, .audio, .pairedVideo, .fullSizePhoto, .fullSizeVideo].contains($0.type) }
        let originals = wanted.filter { [.photo, .video, .audio, .pairedVideo].contains($0.type) }
        let chosen = originals.isEmpty ? Array(wanted.prefix(1)) : originals
        let date = asset.creationDate ?? Date()
        let calendar = Calendar(identifier: .gregorian)
        let prefix = String(format: "%04d/%02d", calendar.component(.year, from: date), calendar.component(.month, from: date))
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        var files: [(URL, String)] = []
        for resource in chosen {
            let name = resource.originalFilename.isEmpty ? "\(UUID().uuidString).dat" : resource.originalFilename
            let url = folder.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
            files.append((url, "\(prefix)/\(name)"))
        }
        return files
    }

    // MARK: Folders

    private func backUpFolder(_ folder: PhoneBackupSettings.Folder, model: AppModel, destination: ConnectionProfile) async throws -> (sent: Int, found: Int) {
        var stale = false
        let root = try URL(resolvingBookmarkData: folder.bookmark, bookmarkDataIsStale: &stale)
        guard root.startAccessingSecurityScopedResource() else {
            throw FileCoreError.permissionDenied("choose “\(folder.name)” again in Phone Backup; access to it ended")
        }
        defer { root.stopAccessingSecurityScopedResource() }
        let known = manifest.files
        let changed = Self.changedFiles(in: root, folderID: folder.id, known: known)
        guard !changed.isEmpty else { return (0, 0) }
        let target = try remoteRoot.appending("Folders").appending(folder.name)
        try await ensureFolder(target, on: destination)
        var sent = 0
        var found = 0
        var index = 0
        while index < changed.count {
            try Task.checkCancellation()
            var batch: [(URL, String, PhoneBackupManifest.FileRecord)] = []
            var recorded: [(String, PhoneBackupManifest.FileRecord)] = []
            var bytes: Int64 = 0
            while index < changed.count, batch.count < Self.batchItems, bytes < Self.batchBytes {
                let file = changed[index]
                index += 1
                do {
                    try FileHandle(forReadingFrom: file.0).close()
                    skipped.read()
                } catch {
                    try skipped.skip(file.0.lastPathComponent, because: error)
                    continue
                }
                // A file this device has no record of may already be there from
                // before a reinstall; a changed file is always sent as a new copy.
                let path = target.appending(try RemotePath(file.1))
                if known["\(folder.id.uuidString)/\(file.1)"] == nil,
                   try await alreadyBackedUp(file.0, named: path.name, in: path.parent ?? target) {
                    recorded.append((file.1, file.2))
                    continue
                }
                batch.append(file)
                bytes += file.2.size
            }
            status = "Copying \(folder.name) (\(index) of \(changed.count))…"
            try await upload(batch.map { ($0.0, $0.1) }, to: target, destination: destination, model: model)
            for (_, relative, record) in batch { manifest.files["\(folder.id.uuidString)/\(relative)"] = record }
            for (relative, record) in recorded { manifest.files["\(folder.id.uuidString)/\(relative)"] = record }
            try? manifestStore.save(manifest)
            sent += batch.count
            found += recorded.count
        }
        return (sent, found)
    }

    /// New or changed regular files below `root` (hidden files skipped).
    nonisolated static func changedFiles(in root: URL, folderID: UUID, known: [String: PhoneBackupManifest.FileRecord])
        -> [(URL, String, PhoneBackupManifest.FileRecord)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let base = root.standardizedFileURL.path
        var changed: [(URL, String, PhoneBackupManifest.FileRecord)] = []
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let relative = String(url.standardizedFileURL.path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let record = PhoneBackupManifest.FileRecord(size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate)
            if known["\(folderID.uuidString)/\(relative)"] != record { changed.append((url, relative, record)) }
        }
        return changed
    }

    // MARK: Upload

    /// Stages one batch, queues it, and waits until the queue finishes it.
    private func upload(_ entries: [(url: URL, relativePath: String)], to folder: RemotePath, destination: ConnectionProfile, model: AppModel) async throws {
        guard !entries.isEmpty else { return }
        let jobID = UUID()
        let staging = model.staging
        let staged = try await Task.detached { try staging.stage(entries: entries, jobID: jobID) }.value
        let job = TransferJob(id: jobID, connectionID: destination.id, connectionName: destination.name + Self.jobLabel,
                              destination: folder, rootFolderName: nil, directories: staged.directories, items: staged.items,
                              verifyContents: model.verifyByReadBack)
        await model.queue.enqueue(job)
        model.background.workStarted()
        while true {
            try await Task.sleep(for: .seconds(1))
            guard let current = model.jobs.first(where: { $0.id == jobID }) else { continue }
            switch current.state {
            case .complete: return
            case .failed: throw FileCoreError.protocolError(current.failureReason ?? "the backup upload failed")
            case .cancelled: throw CancellationError()
            case .paused where current.pauseReason == .user: throw CancellationError()
            default: continue
            }
        }
    }
}

/// Offered until this device has a backup.
struct PhoneBackupRow: View {
    var body: some View {
        RowLabel(symbol: UIConstants.phoneSymbol, title: "Back Up \(UIConstants.deviceName)") {
            Text("Copy your photos and folders to one of your locations").font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// What, where and when for this iPhone or iPad, on one short form.
struct PhoneBackupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var choosingFolder = false

    var body: some View {
        let backup = model.phoneBackup!
        @Bindable var controller = backup
        NavigationStack {
            Form {
                Section("1. What to Back Up") {
                    Toggle("Photos and Videos", isOn: $controller.settings.includePhotos)
                    ForEach(backup.settings.folders) { folder in
                        Label(folder.name, systemImage: "folder")
                    }
                    .onDelete { controller.settings.folders.remove(atOffsets: $0) }
                    Button("Add a Folder…", systemImage: "folder.badge.plus") { choosingFolder = true }
                    if ProcessInfo.processInfo.environment["FB_UITEST_PHONE_BACKUP_FIXTURE"] == "1" {
                        Button("Use Test Folder") { controller.useTestFixture(destination: model.connections.first?.id) }
                            .accessibilityIdentifier("phoneBackupUseTestFolder")
                    }
                    if ProcessInfo.processInfo.environment["FB_UITEST_PHONE_BACKUP_PHOTOS"] == "1" {
                        Button("Use Newest Photos (Test)") {
                            controller.useTestPhotos(destination: model.connections.first?.id,
                                                     limit: Int(ProcessInfo.processInfo.environment["FB_UITEST_PHOTOS_LIMIT"] ?? "") ?? 3)
                        }
                        .accessibilityIdentifier("phoneBackupUsePhotos")
                        Button("Include Two More Photos (Test)") { controller.testPhotoLimit = (controller.testPhotoLimit ?? 0) + 2 }
                            .accessibilityIdentifier("phoneBackupMorePhotos")
                    }
                }
                Section {
                    if model.places.isEmpty {
                        Text("Add a location in Files first, such as a shared drive or a server.").foregroundStyle(.secondary)
                    } else {
                        Picker("Location", selection: $controller.settings.destinationID) {
                            Text("Choose").tag(UUID?.none)
                            ForEach(model.places) { Text($0.name).tag(Optional($0.id)) }
                        }
                        .accessibilityIdentifier("phoneBackupDestination")
                    }
                } header: {
                    Text("2. Where the Copies Go")
                } footer: {
                    if backup.destination?.kind == .localFolder {
                        Text("This is a folder on this device. Unless it is on a separate USB drive, a copy there doesn’t help if the device is lost or broken.")
                            .foregroundStyle(.orange)
                    } else if let destination = backup.destination {
                        Text("Kept as ordinary files in Device Backups › \(backup.settings.deviceName) on \(destination.name).")
                    }
                }
                Section {
                    Toggle("Once a day, when I open the app", isOn: $controller.settings.automatic)
                } header: {
                    Text("3. When")
                } footer: {
                    Text("Only new photos and changed files are sent. Deleting something on this \(UIDevice.current.model) never deletes the copy.")
                }
                Section {
                    if backup.running {
                        HStack { ProgressView(); Text(backup.status ?? "Backing up…") }
                        Button("Stop", role: .destructive) { backup.stop() }
                    } else {
                        Button { backup.backUpNow() } label: { Text("Back Up Now").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!backup.isConfigured)
                            .accessibilityIdentifier("phoneBackupNow")
                        if let status = backup.status {
                            Text(status).foregroundStyle(.secondary).accessibilityIdentifier("phoneBackupStatus")
                        }
                    }
                    if let problem = backup.problem {
                        Label(problem, systemImage: Health.attention.symbol).foregroundStyle(.orange)
                            .accessibilityIdentifier("phoneBackupProblem")
                    }
                } footer: {
                    Text(TransfersView.backgroundNote)
                }
                Section {
                    DisclosureGroup("Details") {
                        HStack {
                            Text("Folder name")
                            TextField("Name", text: $controller.settings.deviceName).multilineTextAlignment(.trailing)
                        }
                        if let last = backup.manifest.lastBackup {
                            LabeledContent("Last backup", value: last.formatted(date: .abbreviated, time: .shortened))
                        }
                        LabeledContent("Photos and videos copied", value: "\(backup.manifest.assets.count)")
                        Text("A changed file is saved next to the older copy. If the location’s backup space is full, the backup stops and says so; it never removes older photos.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Back Up \(UIConstants.deviceName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let bookmark = try? url.bookmarkData() {
                    controller.settings.folders.append(.init(name: url.lastPathComponent, bookmark: bookmark))
                }
            }
            .onAppear {
                if controller.settings.destinationID == nil, model.places.count == 1 { controller.settings.destinationID = model.places.first?.id }
            }
        }
    }
}
#endif
