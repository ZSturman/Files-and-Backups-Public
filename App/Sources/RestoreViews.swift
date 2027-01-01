import BackupCore
import FileCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// A folder inside one saved version.
struct RestoreLocation: Hashable {
    var backupID: String
    var version: BackupVersion
    var path: String
}

/// Step 1: which backup.
struct RestoreHome: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator

    var body: some View {
        let center = model.backups!
        let items = center.items.filter(\.canRestore)
        List {
            Section {
                Text("Get back a file or folder as it was on an earlier day. Restoring makes a copy; nothing you have now is replaced.")
                    .foregroundStyle(.secondary)
            }
            if !items.isEmpty {
                Section("Restore from") {
                    ForEach(items) { item in
                        NavigationLink(value: BackupRoute.restoreFrom(item.id)) {
                            RowLabel(symbol: item.symbol, title: item.name) {
                                Text("\(item.device) · \(item.lastSuccess.map { "newest version \(When.past($0))" } ?? "")")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("restoreFrom-\(item.name)")
                    }
                }
            }
            #if os(iOS)
            if let destination = model.phoneBackup.destination, model.phoneBackup.manifest.lastBackup != nil {
                Section {
                    Button { navigator.show(destination, model.phoneBackup.remoteRoot) } label: {
                        RowLabel(symbol: UIConstants.phoneSymbol, title: "Photos and files from \(UIConstants.deviceName.lowercased())") {
                            Text("These are ordinary files on \(destination.name). Open the folder and download what you need.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            #endif
        }
        .overlay {
            if items.isEmpty {
                if center.loaded {
                    ContentUnavailableView("Nothing to Restore Yet", systemImage: "arrow.counterclockwise.circle",
                                           description: Text("Once a backup has run, its saved versions appear here."))
                } else { ProgressView() }
            }
        }
        .navigationTitle("Restore Files")
        .task { await center.watch() }
    }
}

/// Step 2: which day.
struct RestoreVersions: View {
    @Environment(AppModel.self) private var model
    let id: String
    @State private var versions: [BackupVersion] = []
    @State private var loading = true
    @State private var problem: String?

    private var item: BackupItem? { model.backups.item(id) }

    var body: some View {
        List {
            if let problem {
                ProblemRow(message: problem) { Task { await load() } }
            }
            #if os(macOS)
            if needsAccess { HelperAccessRow { Task { await load() } } }
            #endif
            ForEach(months, id: \.0) { month, versions in
                Section(month) {
                    ForEach(versions) { version in
                        NavigationLink(value: BackupRoute.browse(RestoreLocation(backupID: id, version: version, path: root))) {
                            HStack {
                                Text(Self.title(version.date))
                                if version.id == self.versions.first?.id {
                                    Text("Newest").font(.caption.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 2)
                                        .background(.tint.opacity(0.15), in: Capsule())
                                }
                            }
                        }
                        .accessibilityIdentifier("version")
                    }
                }
            }
        }
        .overlay {
            if loading, versions.isEmpty { ProgressView("Looking for saved versions…") }
            else if versions.isEmpty, problem == nil, !needsAccess {
                ContentUnavailableView("No Saved Versions", systemImage: "clock", description: Text("This backup has not saved anything yet."))
            }
        }
        .navigationTitle(item.map { "Choose a Day: \($0.name)" } ?? "Choose a Day")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: item?.id) { await load() }
    }

    private var root: String { item.flatMap { model.backups.restoreSource($0)?.root } ?? "/" }

    private var needsAccess: Bool {
        #if os(macOS)
        if case .mac = item?.kind { return !model.backups.helper.isAllowed }
        #endif
        return false
    }

    private var months: [(String, [BackupVersion])] {
        var result: [(String, [BackupVersion])] = []
        for version in versions {
            let month = version.date.formatted(.dateTime.month(.wide).year())
            if result.last?.0 == month { result[result.count - 1].1.append(version) } else { result.append((month, [version])) }
        }
        return result
    }

    static func title(_ date: Date) -> String {
        let text = When.day(date)
        let day = Calendar.current.isDateInToday(date) || Calendar.current.isDateInYesterday(date) ? "" : date.formatted(.dateTime.weekday(.wide)) + ", "
        return day + text.capitalizedFirst
    }

    private func load() async {
        if item == nil { await model.backups.refresh() }
        guard let item, !needsAccess, let source = model.backups.restoreSource(item) else { loading = false; return }
        loading = true
        defer { loading = false }
        do {
            versions = try await source.versions()
            problem = nil
        } catch is CancellationError {
        } catch { problem = Friendly.message(error, place: item.place) }
    }
}

#if os(macOS)
/// Shown wherever a helper request is needed before the user allowed it.
struct HelperAccessRow: View {
    @Environment(AppModel.self) private var model
    let allowed: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Allow Files & Backups to use its backup helper", systemImage: "hand.raised").font(.headline)
            Text("The helper reads your backups and runs them even when this app is closed. macOS asks you to confirm its folder once.")
                .foregroundStyle(.secondary)
            Button("Allow…") { if model.backups.helper.requestAccess() { allowed() } }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("allowHelper")
        }
        .padding(.vertical, 6)
    }
}
#endif

/// Step 3: which files.
struct RestoreBrowser: View {
    @Environment(AppModel.self) private var model
    let location: RestoreLocation
    @State private var entries: [BackupEntry] = []
    @State private var selection: Set<String> = []
    @State private var loading = true
    @State private var problem: String?
    @State private var search = ""
    @State private var restoring: RestoreRequest?

    struct RestoreRequest: Identifiable {
        let id = UUID()
        var location: RestoreLocation
        var entries: [BackupEntry]
    }

    private var item: BackupItem? { model.backups.item(location.backupID) }
    private var root: String { item.flatMap { model.backups.restoreSource($0)?.root } ?? location.path }
    private var shown: [BackupEntry] { search.isEmpty ? entries : entries.filter { $0.name.localizedStandardContains(search) } }

    var body: some View {
        List {
            Section {
                if let problem { ProblemRow(message: problem) { Task { await load() } } }
                ForEach(shown) { entry in row(entry) }
            } header: {
                Text("As it was \(When.day(location.version.date))")
            }
        }
        .overlay {
            if loading { ProgressView() }
            else if entries.isEmpty, problem == nil { ContentUnavailableView("This Folder Was Empty", systemImage: "folder") }
            else if shown.isEmpty, problem == nil { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search, prompt: "Search this folder")
        .safeAreaInset(edge: .bottom) {
            if selection.isEmpty {
                Text("Select the files and folders you want back")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding().background(.bar)
            } else {
                Button {
                    restoring = RestoreRequest(location: location, entries: entries.filter { selection.contains($0.id) })
                } label: {
                    Text("Restore \(selection.count) Item\(selection.count == 1 ? "" : "s")…").frame(maxWidth: 420)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("restoreSelected")
                .frame(maxWidth: .infinity)
                .padding()
                .background(.bar)
            }
        }
        .navigationTitle((location.path as NSString).lastPathComponent)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem {
                Button(selection.count == entries.count && !entries.isEmpty ? "Deselect All" : "Select All") {
                    selection = selection.count == entries.count ? [] : Set(entries.map(\.id))
                }
                .disabled(entries.isEmpty)
            }
        }
        .sheet(item: $restoring) { request in
            if let item { RestoreSheet(item: item, request: request) }
        }
        .task { await load() }
    }

    private func row(_ entry: BackupEntry) -> some View {
        HStack(spacing: 12) {
            Button { toggle(entry) } label: {
                Image(systemName: selection.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selection.contains(entry.id) ? Color.accentColor : .secondary)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Select \(entry.name)")
            .accessibilityAddTraits(selection.contains(entry.id) ? .isSelected : [])
            .accessibilityIdentifier("check-\(entry.name)")
            if entry.isFolder {
                NavigationLink(value: BackupRoute.browse(RestoreLocation(backupID: location.backupID, version: location.version, path: entry.path))) { label(entry) }
                    .accessibilityIdentifier("version-item-\(entry.name)")
            } else {
                Button { toggle(entry) } label: { label(entry) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("version-item-\(entry.name)")
            }
        }
    }

    private func label(_ entry: BackupEntry) -> some View {
        HStack(spacing: 10) {
            RowIcon(symbol: entry.isFolder ? "folder.fill" : FileIcon.symbol(for: entry.name), tint: entry.isFolder ? .accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                let detail = [entry.isFolder ? nil : entry.size.map(Format.bytes), entry.modified.map { $0.formatted(date: .abbreviated, time: .omitted) }].compactMap { $0 }
                if !detail.isEmpty { Text(detail.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private func toggle(_ entry: BackupEntry) {
        if selection.contains(entry.id) { selection.remove(entry.id) } else { selection.insert(entry.id) }
    }

    private func load() async {
        guard entries.isEmpty, let item, let source = model.backups.restoreSource(item) else { loading = false; return }
        loading = true
        defer { loading = false }
        do {
            entries = try await source.entries(location.version.id, location.path).sorted {
                $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            problem = nil
        } catch is CancellationError {
        } catch { problem = Friendly.message(error, place: item.place) }
    }
}

/// Step 4: where the copies go, then progress and the result.
struct RestoreSheet: View {
    enum Phase: Equatable { case ready, working(Double?), done(String), failed(String) }

    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    @Environment(\.dismiss) private var dismiss
    let item: BackupItem
    let request: RestoreBrowser.RestoreRequest
    @State private var phase = Phase.ready
    @State private var previewURL: URL?
    @State private var result: (folder: String, path: RemotePath?)?
    #if os(macOS)
    @State private var folder = (getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()) + "/Downloads"
    #endif

    private var what: String { request.entries.count == 1 ? "“\(request.entries[0].name)”" : "\(request.entries.count) items" }
    private var isMac: Bool { if case .mac = item.kind { return true }; return false }

    var body: some View {
        NavigationStack {
            Form {
                Section("What") {
                    LabeledContent(request.entries.count == 1 ? "Item" : "Items", value: request.entries.count == 1 ? request.entries[0].name : "\(request.entries.count)")
                    LabeledContent("As it was", value: When.day(request.location.version.date).capitalizedFirst)
                }
                Section {
                    destination
                } header: {
                    Text("Where the Copy Goes")
                } footer: {
                    Text("A new folder is made for the restored copy, so nothing you have now is replaced. Move the files where you want them afterward.")
                }
                switch phase {
                case .ready: EmptyView()
                case .working(let value):
                    Section {
                        if let value, value > 0 { ProgressView("Restoring \(what)…", value: value) } else { HStack { ProgressView().controlSize(.small); Text("Restoring \(what)…") } }
                    }
                case .done(let message):
                    Section {
                        StatusText(health: .healthy, text: message).accessibilityIdentifier("restoreDone")
                        doneButton
                    }
                case .failed(let message):
                    Section { ProblemRow(message: message) { start() } }
                }
                if case .server = item.kind, request.entries.count == 1, !request.entries[0].isFolder {
                    Section {
                        Button("Open or Save on \(UIConstants.deviceName)", systemImage: "arrow.down.circle") { Task { await open(request.entries[0]) } }
                            .disabled(isWorking)
                            .accessibilityIdentifier("openVersionFile")
                    } footer: {
                        Text("Gets just this file, without making a copy on \(item.place).")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Restore \(request.entries.count == 1 ? "1 Item" : "\(request.entries.count) Items")")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !isDone { Button(isWorking ? "Close" : "Cancel") { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isDone { Button("Done") { dismiss() } } else {
                        Button("Restore") { start() }.disabled(isWorking).accessibilityIdentifier("confirmRestore")
                    }
                }
            }
            .filePreview($previewURL)
        }
        #if os(macOS)
        .frame(width: 480, height: 460)
        #endif
    }

    private var isWorking: Bool { if case .working = phase { return true }; return false }
    private var isDone: Bool { if case .done = phase { return true }; return false }

    #if os(macOS)
    /// "Downloads" for a folder in the home folder, the whole path otherwise.
    private static func short(_ path: String) -> String {
        let home = (getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()) + "/"
        return path.hasPrefix(home) ? String(path.dropFirst(home.count)) : path
    }
    #endif

    @ViewBuilder
    private var destination: some View {
        #if os(macOS)
        if isMac {
            LabeledContent("Folder", value: Self.short(folder))
            Button("Choose Another Folder…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.prompt = "Restore Here"
                panel.directoryURL = URL(fileURLWithPath: folder)
                if panel.runModal() == .OK, let url = panel.url { folder = url.path }
            }
            .disabled(isWorking || isDone)
        } else {
            LabeledContent("Folder", value: "\(item.place) › Restores")
        }
        #else
        LabeledContent("Folder", value: "\(item.place) › Restores")
        #endif
    }

    @ViewBuilder
    private var doneButton: some View {
        if let result {
            #if os(macOS)
            if isMac {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: result.folder)]) }
            }
            #endif
            if let path = result.path, case .server(let id, _) = item.kind, let connection = model.connection(id) {
                Button("Show in Files") { dismiss(); navigator.show(connection, path) }
            }
        }
    }

    private func start() {
        phase = .working(nil)
        Task {
            do {
                switch item.kind {
                case .phone: break
                case .mac(let jobID):
                    #if os(macOS)
                    let response = try await model.backups.helper.ask(
                        .restore(jobID: jobID, versionID: request.location.version.id, folder: request.location.path, names: request.entries.map(\.name), into: folder)
                    ) { phase = .working($0) }
                    let files = response.restoredFiles ?? 0
                    let target = response.restoredTo ?? folder
                    result = (target, nil)
                    phase = .done("Restored \(files) file\(files == 1 ? "" : "s") to “\((target as NSString).lastPathComponent)”")
                    #else
                    _ = jobID
                    #endif
                case .server(let id, _):
                    try await restoreOnServer(id)
                }
            } catch {
                phase = .failed(Friendly.message(error, place: item.place))
            }
        }
    }

    private func restoreOnServer(_ id: UUID) async throws {
        #if DEBUG
        if BackupSample.isOn {
            try await Task.sleep(for: .milliseconds(500))
            phase = .done("Restored \(request.entries.count) file\(request.entries.count == 1 ? "" : "s") to “Restores”")
            return
        }
        #endif
        guard let connection = model.connection(id) else { return }
        let provider = try await connectedHomeServices(model, connection)
        let job = try await provider.startRestore(snapshotID: request.location.version.id, include: request.entries.map(\.path),
                                                  idempotencyKey: "app-restore-\(request.id.uuidString.lowercased())")
        while true {
            let status = try await provider.restoreJob(job)
            guard status.isFinished else {
                try await Task.sleep(for: .seconds(2))
                continue
            }
            guard status.state == "succeeded" else { throw FileCoreError.protocolError(status.error ?? "the restore \(status.state)") }
            let destination = status.destination ?? "Restores"
            result = (destination, try? RemotePath(destination))
            let count = status.filesRestored.map { "\($0) file\($0 == 1 ? "" : "s")" } ?? what
            phase = .done("Restored \(count) to “\((destination as NSString).lastPathComponent)” on \(connection.name)")
            return
        }
    }

    private func open(_ entry: BackupEntry) async {
        guard case .server(let id, _) = item.kind, let connection = model.connection(id) else { return }
        phase = .working(nil)
        do {
            let target = try PreviewFile.location(for: entry.name)
            try await connectedHomeServices(model, connection).downloadSnapshotFile(request.location.version.id, path: entry.path, to: target)
            phase = .ready
            previewURL = target
        } catch {
            phase = .failed(Friendly.message(error, place: item.place))
        }
    }
}
