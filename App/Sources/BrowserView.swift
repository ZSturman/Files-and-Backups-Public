import FileCore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

/// Browses one folder of one location like a file manager: upload into the
/// folder being viewed, download files or whole folders, select several
/// items, rename, move and delete. Uploads always target this folder, so the
/// destination is explicit.
struct BrowserView: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionProfile
    let path: RemotePath
    var navigateToAncestor: ((RemotePath) -> Void)? = nil

    @State private var items: [RemoteItem] = []
    @State private var capacity: StorageCapacity?
    @State private var capabilities: ProviderCapabilities?
    @State private var loading = true
    @State private var error: String?
    @State private var importing = false
    @State private var importKind: UTType = .item
    @State private var selecting = false
    @State private var selection: Set<RemotePath> = []
    @State private var deletingSelection = false
    @State private var downloadFlow = DownloadFlow()
    #if os(iOS)
    @State private var choosingPhotos = false
    @State private var photoSelection: [PhotosPickerItem] = []
    #endif
    @State private var newFolderName = ""
    @State private var showingNewFolder = false
    @State private var renaming: RemoteItem?
    @State private var renameText = ""
    @State private var deleting: RemoteItem?
    @State private var previewURL: URL?
    @State private var downloading: RemotePath?
    @State private var dropTargeted = false
    @State private var showingTrash = false
    @State private var moving: RemoteItem?

    /// Uploads still running into this exact folder (top level).
    private var activeUploads: [TransferJob] {
        model.jobs.filter { $0.connectionID == connection.id && $0.destination == path && [.queued, .transferring, .verifying, .paused].contains($0.state) }
    }

    private var completedUploadIDs: [UUID] {
        model.jobs.filter { $0.connectionID == connection.id && $0.destination == path && $0.state == .complete }.map(\.id)
    }

    /// Downloads of items in this folder that are still running.
    private var activeDownloads: [DownloadJob] {
        model.downloads.filter { $0.connectionID == connection.id && $0.source.parent == path && [.queued, .transferring, .paused].contains($0.state) }
    }

    private var selectedItems: [RemoteItem] { items.filter { selection.contains($0.path) } }

    var body: some View {
        List {
            if !path.isRoot && navigateToAncestor == nil {
                NavigationLink("Browse Files Root", value: BrowseLocation(connection: connection, path: .root))
            }
            if !activeUploads.isEmpty || !activeDownloads.isEmpty {
                Section {
                    ForEach(activeUploads) { job in
                        progressRow("Uploading \(job.displayName)", paused: job.state == .paused, done: job.committedBytes, total: job.totalBytes)
                    }
                    ForEach(activeDownloads) { job in
                        progressRow("Downloading \(job.displayName)", paused: job.state == .paused, done: job.receivedBytes, total: job.totalBytes)
                    }
                } footer: {
                    Text(TransfersView.backgroundNote)
                }
            }
            if let message = downloadFlow.message {
                Section {
                    Label(message, systemImage: "arrow.down.circle")
                        .font(.footnote)
                        .accessibilityIdentifier("browserDownloadStatus")
                }
            }
            if let problem = downloadFlow.problem {
                Section {
                    Label(problem, systemImage: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("browserDownloadError")
                }
            }
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("browserError")
                    Button("Try Again") { Task { await reload() } }
                }
            }
            Section {
                ForEach(items) { item in
                    if selecting { selectableRow(item) } else { row(item) }
                }
            } footer: {
                if path.isRoot {
                    Text("Capacity: " + (capacity.map { "\(Format.bytes($0.availableBytes)) free of \(Format.bytes($0.totalBytes))" } ?? "unknown"))
                }
            }
        }
        .overlay {
            if loading && items.isEmpty {
                ProgressView()
            } else if !loading && items.isEmpty && error == nil {
                ContentUnavailableView("Empty Folder", systemImage: "folder")
            }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12).stroke(.tint, lineWidth: 3).padding(4)
            }
            if downloadFlow.preparing {
                ProgressView("Checking size…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        #if os(macOS)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let navigateToAncestor { pathBar(navigate: navigateToAncestor) }
        }
        #endif
        .safeAreaInset(edge: .bottom) {
            if selecting {
                HStack {
                    Button("Download \(selection.isEmpty ? "" : "(\(selection.count))")", systemImage: "arrow.down.circle") {
                        let chosen = selectedItems
                        Task { await downloadFlow.start(chosen, from: connection, model: model) }
                        selecting = false
                        selection = []
                    }
                    .disabled(selection.isEmpty || downloadFlow.isBusy)
                    Spacer()
                    Button(capabilities?.restorableTrash.isSupported == true ? "Move to Trash" : "Delete", systemImage: "trash", role: .destructive) {
                        deletingSelection = true
                    }
                    .disabled(selection.isEmpty)
                }
                .padding()
                .background(.bar)
            }
        }
        .downloadConfirmation(downloadFlow, model: model)
        .navigationTitle(path.isRoot ? connection.name : path.name)
        .refreshable { await reload() }
        // Reload on every appearance: returning from a file's detail screen
        // reflects its rename, move, or deletion.
        .onAppear { Task { await reload() } }
        // Show uploaded files as soon as their transfer completes.
        .onChange(of: completedUploadIDs) { Task { await reload() } }
        .sheet(isPresented: $showingTrash) {
            TrashView(connection: connection) { Task { await reload() } }
        }
        .sheet(item: $moving) { item in
            FolderPickerView(connection: connection, moving: item) { destination in
                Task { await move(item, to: destination) }
            }
        }
        .toolbar { toolbar }
        // One importer: SwiftUI honors only one `.fileImporter` per view.
        .fileImporter(isPresented: $importing, allowedContentTypes: [importKind], allowsMultipleSelection: importKind != .folder) { result in
            upload(result)
        }
        #if os(iOS)
        .photosPicker(isPresented: $choosingPhotos, selection: $photoSelection, matching: .any(of: [.images, .videos]), photoLibrary: .shared())
        .onChange(of: photoSelection) { _, picked in
            guard !picked.isEmpty else { return }
            photoSelection = []
            Task { await PhotoImport.upload(picked, to: connection, folder: path, model: model) }
        }
        #endif
        .confirmationDialog(selection.count == 1 ? "Delete 1 item?" : "Delete \(selection.count) items?", isPresented: $deletingSelection, titleVisibility: .visible) {
            Button(capabilities?.restorableTrash.isSupported == true ? "Move to Trash" : "Delete Permanently", role: .destructive) {
                let chosen = selectedItems
                Task { await delete(chosen) }
            }
        } message: {
            Text(capabilities?.restorableTrash.isSupported == true
                 ? "The server keeps deleted items in its managed Trash for 7 days."
                 : "This location has no restorable Trash. The items will be permanently deleted.")
        }
        .dropDestination(for: URL.self) { urls, _ in
            Task { await model.enqueueUpload(urls: urls, connection: connection, destination: path) }
            return !urls.isEmpty
        } isTargeted: { dropTargeted = $0 }
        .alert("New Folder", isPresented: $showingNewFolder) {
            TextField("Name", text: $newFolderName)
                .autocorrectionDisabled()
            Button("Create") { Task { await createFolder() } }
            Button("Cancel", role: .cancel) {}
        }
        // `presenting:` hands the item to the action: dismissing the dialog
        // clears the state before an async action would run.
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { item in
            TextField("Name", text: $renameText)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Button("Rename") {
                let name = renameText
                Task { await rename(item, to: name) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { item in
            Button(capabilities?.restorableTrash.isSupported == true ? "Move to Trash" : "Delete Permanently", role: .destructive) {
                Task { await delete(item) }
            }
        } message: { _ in
            Text(capabilities?.restorableTrash.isSupported == true
                 ? "The server keeps deleted items in its managed Trash."
                 : "This server has no restorable Trash. The item will be permanently deleted.")
        }
        .filePreview($previewURL)
    }

    private var deleteTitle: String { "Delete “\(deleting?.name ?? "")”?" }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        #if os(macOS)
        ToolbarItem {
            Button("Reload Folder", systemImage: "arrow.clockwise") { Task { await reload() } }
                .disabled(loading)
        }
        #endif
        ToolbarItem {
            Button(selecting ? "Done" : "Select") {
                selecting.toggle()
                selection = []
            }
            .disabled(items.isEmpty && !selecting)
            .accessibilityIdentifier("browserSelect")
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("Upload Files…", systemImage: "doc.badge.arrow.up") { importKind = .item; importing = true }
                    .accessibilityIdentifier("uploadFiles")
                Button("Upload Folder…", systemImage: "folder.badge.plus") { importKind = .folder; importing = true }
                    .accessibilityIdentifier("uploadFolder")
                #if os(iOS)
                Button("Upload Photos or Videos…", systemImage: "photo.on.rectangle") { choosingPhotos = true }
                    .accessibilityIdentifier("uploadPhotos")
                #endif
                if ProcessInfo.processInfo.environment["FB_UITEST_FIXTURE_UPLOAD"] == "1" {
                    Button("Upload Test Fixture") { Task { await uploadFixture() } }
                        .accessibilityIdentifier("uploadFixture")
                }
                Divider()
                Button("New Folder", systemImage: "folder") {
                    newFolderName = ""
                    showingNewFolder = true
                }
                .disabled(capabilities?.createFolder.isSupported != true)
                if capabilities?.restorableTrash.isSupported == true {
                    Button("Trash", systemImage: "trash") { showingTrash = true }
                        .accessibilityIdentifier("openTrash")
                }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .accessibilityIdentifier("browserAdd")
        }
    }

    #if os(macOS)
    private func pathBar(navigate: @escaping (RemotePath) -> Void) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if path.isRoot {
                    Label(connection.name, systemImage: "externaldrive").fontWeight(.semibold)
                } else {
                    Button { navigate(.root) } label: { Label(connection.name, systemImage: "externaldrive") }
                        .accessibilityIdentifier("browseRoot")
                }
                ForEach(path.components.indices, id: \.self) { index in
                    let name = path.components[index]
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.secondary).accessibilityHidden(true)
                    if index == path.components.count - 1 {
                        Text(name).fontWeight(.semibold)
                    } else if let ancestor = try? RemotePath(components: Array(path.components.prefix(index + 1))) {
                        Button(name) { navigate(ancestor) }
                            .accessibilityIdentifier("browseAncestor-\(ancestor.string)")
                    }
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .defaultScrollAnchor(.trailing)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
    #endif

    private func progressRow(_ title: String, paused: Bool, done: Int64, total: Int64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                Text(paused ? "Paused" : "\(Int(Double(done) / Double(max(total, 1)) * 100))% · \(Format.bytes(done)) of \(Format.bytes(total))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ProgressView(value: Double(done), total: Double(max(total, 1)))
        }
    }

    private func selectableRow(_ item: RemoteItem) -> some View {
        Button {
            if selection.contains(item.path) { selection.remove(item.path) } else { selection.insert(item.path) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selection.contains(item.path) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(item.path) ? Color.accentColor : .secondary)
                itemLabel(item)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("select-\(item.name)")
    }

    private func itemLabel(_ item: RemoteItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.isDirectory ? "folder.fill" : icon(for: item.name))
                .foregroundStyle(item.isDirectory ? Color.accentColor : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                HStack(spacing: 6) {
                    if let size = item.size { Text(Format.bytes(size)) }
                    if let modified = item.modified { Text(modified, style: .date) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    @ViewBuilder
    private func row(_ item: RemoteItem) -> some View {
        let label = HStack(spacing: 12) {
            itemLabel(item)
            if downloading == item.path { ProgressView() }
        }
        let link = Group {
            if item.isDirectory {
                NavigationLink(value: BrowseLocation(connection: connection, path: item.path)) { label.contentShape(Rectangle()) }
            } else {
                NavigationLink { FileDetailView(connection: connection, item: item) } label: { label.contentShape(Rectangle()) }
            }
        }
        .accessibilityIdentifier("item-\(item.name)")
        HStack {
            link
            #if os(macOS)
            Button {
                Task { await downloadFlow.start([item], from: connection, model: model) }
            } label: {
                Image(systemName: "arrow.down.circle")
            }
            .buttonStyle(.borderless)
            .disabled(downloadFlow.isBusy)
            .help(item.isDirectory ? "Download Folder" : "Download File")
            .accessibilityLabel("Download \(item.name)")
            .accessibilityIdentifier("download-\(item.name)")
            #endif
        }
        .swipeActions {
            Button(capabilities?.restorableTrash.isSupported == true ? "Trash" : "Delete", role: .destructive) { deleting = item }
            Button("Move") { moving = item }.tint(.indigo)
            Button("Rename") {
                renameText = item.name
                renaming = item
            }
        }
        .swipeActions(edge: .leading) {
            Button("Download", systemImage: "arrow.down.circle") { Task { await downloadFlow.start([item], from: connection, model: model) } }
                .disabled(downloadFlow.isBusy)
                .tint(.blue)
        }
        .contextMenu {
            Button(item.isDirectory ? "Download Folder" : "Download", systemImage: "arrow.down.circle") {
                Task { await downloadFlow.start([item], from: connection, model: model) }
            }
            .disabled(downloadFlow.isBusy)
            if !item.isDirectory {
                Button("Preview", systemImage: "eye") { Task { await preview(item) } }
            }
            Button("Rename", systemImage: "pencil") {
                renameText = item.name
                renaming = item
            }
            .disabled(capabilities?.rename.isSupported != true)
            Button("Move…", systemImage: "folder") { moving = item }
                .disabled(capabilities?.rename.isSupported != true)
            Button(capabilities?.restorableTrash.isSupported == true ? "Move to Trash" : "Delete", systemImage: "trash", role: .destructive) { deleting = item }
        }
    }

    private func icon(for name: String) -> String {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "archivebox" }
        return "doc"
    }

    // MARK: Actions

    private func withProvider<T>(_ body: (any StorageProvider) async throws -> T) async throws -> T {
        let provider = try model.provider(for: connection)
        try await provider.connect()
        capabilities = provider.capabilities
        do {
            let result = try await body(provider)
            await provider.disconnect()
            return result
        } catch {
            await provider.disconnect()
            throw error
        }
    }

    private func report(_ error: any Error) {
        self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let isRoot = path.isRoot
            let (listing, capacity) = try await withProvider { provider in
                (try await provider.list(path), isRoot ? try? await provider.capacity() : nil)
            }
            items = listing.filter { !$0.name.hasPrefix(TempFileUploadSink.tempPrefix) }
            self.capacity = capacity
            error = nil
        } catch {
            report(error)
        }
    }

    private func upload(_ result: Result<[URL], any Error>) {
        switch result {
        case .success(let urls):
            Task { await model.enqueueUpload(urls: urls, connection: connection, destination: path) }
        case .failure(let error):
            report(error)
        }
    }


    private func createFolder() async {
        do {
            let target = try path.appending(newFolderName.trimmingCharacters(in: .whitespaces))
            try await withProvider { try await $0.createDirectory(target) }
            await reload()
        } catch {
            report(error)
        }
    }

    private func rename(_ item: RemoteItem, to name: String) async {
        guard let parent = item.path.parent else { return }
        do {
            let target = try parent.appending(name.trimmingCharacters(in: .whitespaces))
            try await withProvider { try await $0.move(item.path, to: target) }
            await reload()
        } catch {
            report(error)
        }
        renaming = nil
    }

    private func move(_ item: RemoteItem, to directory: RemotePath) async {
        do {
            let target = try directory.appending(item.name)
            try await withProvider { try await $0.move(item.path, to: target) }
            await reload()
        } catch {
            report(error)
        }
    }

    private func delete(_ item: RemoteItem) async {
        do {
            try await withProvider { try await $0.delete(item.path) }
            await reload()
        } catch {
            report(error)
        }
        deleting = nil
    }

    private func delete(_ chosen: [RemoteItem]) async {
        do {
            try await withProvider { provider in
                for item in chosen { try await provider.delete(item.path) }
            }
        } catch {
            report(error)
        }
        selecting = false
        selection = []
        await reload()
    }

    private func preview(_ item: RemoteItem) async {
        downloading = item.path
        defer { downloading = nil }
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Previews/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(item.name)
            try await withProvider { try await $0.download(item.path, to: destination) { _ in } }
            previewURL = destination
        } catch {
            report(error)
        }
    }

    /// UI-test-only: builds a disposable nested folder and uploads it.
    private func uploadFixture() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-\(UUID().uuidString)/FB Acceptance", isDirectory: true)
        let files: [String: Data] = [
            "notes.txt": Data("Files & Backups acceptance fixture\n".utf8),
            "Day 1/photo.bin": Data((0..<750_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }),
            "Day 1/Café ☕️/menu.txt": Data("crème brûlée\n".utf8),
            "Day 2/empty.dat": Data(),
        ]
        var all = files
        if let megabytes = Int(ProcessInfo.processInfo.environment["FB_UITEST_FIXTURE_MB"] ?? ""), megabytes > 0 {
            all["Day 2/large.bin"] = Data((0..<(megabytes << 20)).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 11)) })
        }
        for (relative, data) in all {
            let url = root.appendingPathComponent(relative)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url)
        }
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("Empty Folder"), withIntermediateDirectories: true)
        await model.enqueueUpload(urls: [root], connection: connection, destination: path)
    }
}
