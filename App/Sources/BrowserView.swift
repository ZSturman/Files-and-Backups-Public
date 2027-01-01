import FileCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

enum FolderSort: String, CaseIterable, Identifiable {
    case name = "Name", date = "Date Modified", size = "Size", kind = "Kind"
    var id: String { rawValue }

    /// Folders first, then by this order; names break ties.
    func sorted(_ items: [RemoteItem], ascending: Bool) -> [RemoteItem] {
        items.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let order: ComparisonResult
            switch self {
            case .name: order = .orderedSame
            case .date: order = Self.compare(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case .size: order = Self.compare(a.size ?? -1, b.size ?? -1)
            case .kind: order = FileIcon.kind(of: a).localizedStandardCompare(FileIcon.kind(of: b))
            }
            if order != .orderedSame { return (order == .orderedAscending) == ascending }
            let names = a.name.localizedStandardCompare(b.name)
            return self == .name ? (names == .orderedAscending) == ascending && names != .orderedSame : names == .orderedAscending
        }
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult { a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending) }
}

/// One folder of one location, like a file manager: open, search, sort,
/// select, upload into the folder being viewed, download, rename, move and
/// delete. Uploads always go to the folder on screen.
struct BrowserView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    let connection: ConnectionProfile
    let path: RemotePath

    @AppStorage("browser.sort") private var sort = FolderSort.name
    @AppStorage("browser.ascending") private var ascending = true
    @AppStorage("browser.grid") private var grid = false
    @State private var items: [RemoteItem] = []
    @State private var capabilities: ProviderCapabilities?
    @State private var loading = true
    @State private var problem: (message: String, technical: String)?
    @State private var importing = false
    @State private var importKind: UTType = .item
    @State private var selecting = false
    @State private var selection: Set<RemotePath> = []
    @State private var deleting: [RemoteItem] = []
    @State private var moving: MoveRequest?
    @State private var downloadFlow = DownloadFlow()
    #if os(iOS)
    @State private var choosingPhotos = false
    @State private var photoSelection: [PhotosPickerItem] = []
    #endif
    @State private var newFolderName = ""
    @State private var showingNewFolder = false
    @State private var renaming: RemoteItem?
    @State private var renameText = ""
    @State private var previewURL: URL?
    @State private var opening: RemotePath?
    @State private var dropTargeted = false
    @State private var showingTrash = false
    @State private var search = FolderSearch()

    struct MoveRequest: Identifiable {
        let id = UUID()
        var items: [RemoteItem]
    }

    /// Uploads still running into this exact folder (top level).
    private var activeUploads: [TransferJob] {
        model.jobs.filter { $0.connectionID == connection.id && $0.destination == path && $0.state.isActive }
    }

    private var completedUploadIDs: [UUID] {
        model.jobs.filter { $0.connectionID == connection.id && $0.destination == path && $0.state == .complete }.map(\.id)
    }

    private var activeDownloads: [DownloadJob] {
        model.downloads.filter { $0.connectionID == connection.id && $0.source.parent == path && $0.state.isActive }
    }

    private var shown: [RemoteItem] {
        if search.isDeep { return sort.sorted(search.results, ascending: ascending) }
        let matches = search.text.isEmpty ? items : items.filter { $0.name.localizedStandardContains(search.text) }
        return sort.sorted(matches, ascending: ascending)
    }

    private var selectedItems: [RemoteItem] { shown.filter { selection.contains($0.path) } }
    private var hasTrash: Bool { capabilities?.restorableTrash.isSupported == true }
    private var canRename: Bool { capabilities?.rename.isSupported == true }

    var body: some View {
        Group {
            if grid { gridView } else { listView }
        }
        .overlay { emptyState }
        .overlay {
            if dropTargeted { RoundedRectangle(cornerRadius: 12).stroke(.tint, lineWidth: 3).padding(4) }
            if downloadFlow.preparing {
                ProgressView("Checking size…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            } else if opening != nil {
                ProgressView("Opening…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !navigator.isCompact { PathBar(connection: connection, path: path) { navigator.show(connection, $0) } }
        }
        .safeAreaInset(edge: .bottom) { if selecting { selectionBar } }
        .navigationTitle(path.isRoot ? connection.name : path.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(AncestorMenu(connection: connection, ancestors: navigator.isCompact ? ancestors.reversed() : []) { navigator.show(connection, $0) })
        #endif
        .searchable(text: $search.text, prompt: "Search \(path.isRoot ? connection.name : path.name)")
        .searchScopes($search.scope) {
            Text("This Folder").tag(FolderSearch.Scope.folder)
            Text("Folders Inside").tag(FolderSearch.Scope.inside)
        }
        .task(id: search.key) { await search.run(from: path) { try model.provider(for: connection) } }
        .refreshable { await reload() }
        // Reload on every appearance: returning from a file's screen reflects
        // its rename, move, or deletion.
        .onAppear { Task { await reload() } }
        .onChange(of: completedUploadIDs) { Task { await reload() } }
        .toolbar { toolbar }
        .downloadConfirmation(downloadFlow, model: model)
        .sheet(isPresented: $showingTrash) { TrashView(connection: connection) { Task { await reload() } } }
        .sheet(item: $moving) { request in
            FolderPickerView(connection: connection, moving: request.items) { destination in
                Task { await move(request.items, to: destination) }
            }
        }
        // One importer: SwiftUI honors only one `.fileImporter` per view.
        .fileImporter(isPresented: $importing, allowedContentTypes: [importKind], allowsMultipleSelection: importKind != .folder) { result in
            switch result {
            case .success(let urls): upload(urls)
            case .failure(let error): report(error)
            }
        }
        #if os(iOS)
        .photosPicker(isPresented: $choosingPhotos, selection: $photoSelection, matching: .any(of: [.images, .videos]), photoLibrary: .shared())
        .onChange(of: photoSelection) { _, picked in
            guard !picked.isEmpty else { return }
            photoSelection = []
            Task { await PhotoImport.upload(picked, to: connection, folder: path, model: model) }
        }
        #endif
        .dropDestination(for: URL.self) { urls, _ in
            upload(urls)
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
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } }), titleVisibility: .visible, presenting: deleting) { chosen in
            Button(hasTrash ? "Move to Trash" : "Delete Permanently", role: .destructive) { Task { await delete(chosen) } }
        } message: { _ in
            Text(hasTrash ? "You can restore it from this location’s Trash for 7 days."
                 : "\(connection.name) has no Trash. This can’t be undone.")
        }
        .filePreview($previewURL)
    }

    private var ancestors: [RemotePath] {
        (0..<path.components.count).compactMap { try? RemotePath(components: Array(path.components.prefix($0))) }
    }

    private var deleteTitle: String {
        deleting.count == 1 ? "Delete “\(deleting[0].name)”?" : "Delete \(deleting.count) items?"
    }

    // MARK: Content

    @ViewBuilder
    private var notices: some View {
        ForEach(activeUploads) { job in
            progressRow("Uploading \(job.displayName)", paused: job.state == .paused, done: job.committedBytes, total: job.totalBytes)
        }
        ForEach(activeDownloads) { job in
            progressRow("Downloading \(job.displayName)", paused: job.state == .paused, done: job.receivedBytes, total: job.totalBytes)
        }
        if let message = downloadFlow.message {
            Label(message, systemImage: "arrow.down.circle")
                .font(.subheadline)
                .accessibilityIdentifier("browserDownloadStatus")
        }
        if let problem = downloadFlow.problem {
            Label(problem, systemImage: Health.attention.symbol)
                .font(.subheadline)
                .foregroundStyle(.orange)
                .accessibilityIdentifier("browserDownloadError")
        }
        if let problem {
            ProblemRow(message: problem.message, technical: problem.technical) { Task { await reload() } }
                .accessibilityIdentifier("browserError")
        }
        if search.isDeep, search.running || search.note != nil {
            HStack(spacing: 8) {
                if search.running { ProgressView().controlSize(.small) }
                Text(search.note ?? "Searching…").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private var hasNotices: Bool {
        !activeUploads.isEmpty || !activeDownloads.isEmpty || downloadFlow.message != nil || downloadFlow.problem != nil
            || problem != nil || (search.isDeep && (search.running || search.note != nil))
    }

    private var summary: String {
        "\(shown.count) item\(shown.count == 1 ? "" : "s"), sorted by \(sort.rawValue.lowercased())"
    }

    private var listView: some View {
        List {
            if hasNotices { Section { notices } }
            Section {
                ForEach(shown) { item in
                    if selecting { selectableRow(item) } else { row(item) }
                }
            } header: {
                // Also keeps the first row clear of the navigation bar: iOS
                // takes touches just below the bar, so the swipe buttons of a
                // row that touches it did nothing.
                if !shown.isEmpty { Text(summary).textCase(nil).accessibilityIdentifier("folderSummary") }
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #else
        .listStyle(.plain)
        #endif
    }

    private var gridView: some View {
        ScrollView {
            if hasNotices { VStack(alignment: .leading, spacing: 12) { notices }.padding([.horizontal, .top]) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 150), spacing: 12, alignment: .top)], spacing: 16) {
                ForEach(shown) { item in
                    if selecting {
                        Button { toggle(item) } label: { tile(item) }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selection.contains(item.path) ? .isSelected : [])
                            .accessibilityIdentifier("select-\(item.name)")
                    } else {
                        link(item) { tile(item) }
                            .buttonStyle(.plain)
                            .contextMenu { itemMenu(item) }
                    }
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if shown.isEmpty, problem == nil {
            if !search.text.isEmpty {
                if !search.running { ContentUnavailableView.search(text: search.text) }
            } else if loading {
                ProgressView()
            } else {
                ContentUnavailableView {
                    Label("This Folder Is Empty", systemImage: "folder")
                } description: {
                    #if os(macOS)
                    Text("Drag files here, or choose Upload.")
                    #else
                    Text("Files you upload here appear in this folder.")
                    #endif
                } actions: {
                    Button("Upload Files…") { importKind = .item; importing = true }.buttonStyle(.bordered)
                }
            }
        }
    }

    private func progressRow(_ title: String, paused: Bool, done: Int64, total: Int64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                Text(paused ? "Paused" : "\(Int(Double(done) / Double(max(total, 1)) * 100))%")
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            ProgressView(value: Double(done), total: Double(max(total, 1)))
        }
        .accessibilityElement(children: .combine)
    }

    private func selectableRow(_ item: RemoteItem) -> some View {
        Button { toggle(item) } label: {
            HStack(spacing: 12) {
                Image(systemName: selection.contains(item.path) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(item.path) ? Color.accentColor : .secondary)
                ItemLabel(item: item, location: search.isDeep ? path : nil)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection.contains(item.path) ? .isSelected : [])
        .accessibilityIdentifier("select-\(item.name)")
    }

    private func toggle(_ item: RemoteItem) {
        if selection.contains(item.path) { selection.remove(item.path) } else { selection.insert(item.path) }
    }

    private func tile(_ item: RemoteItem) -> some View {
        VStack(spacing: 6) {
            Image(systemName: item.isDirectory ? "folder.fill" : FileIcon.symbol(for: item.name))
                .font(.system(size: 44))
                .foregroundStyle(item.isDirectory ? Color.accentColor : .secondary)
                .frame(height: 56)
                .overlay(alignment: .bottomTrailing) {
                    if selecting {
                        Image(systemName: selection.contains(item.path) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selection.contains(item.path) ? Color.accentColor : .secondary)
                            .background(Circle().fill(.background))
                            .offset(x: 8)
                    }
                }
            Text(item.name).font(.subheadline).lineLimit(2).multilineTextAlignment(.center).truncationMode(.middle)
            if let size = item.size, !item.isDirectory { Text(Format.bytes(size)).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    private func link<Content: View>(_ item: RemoteItem, @ViewBuilder label: () -> Content) -> some View {
        Group {
            if item.isDirectory {
                NavigationLink(value: BrowseLocation(connection: connection, path: item.path), label: label)
            } else {
                NavigationLink(value: FileLocation(connection: connection, item: item), label: label)
            }
        }
        .accessibilityIdentifier("item-\(item.name)")
    }

    private func row(_ item: RemoteItem) -> some View {
        HStack {
            link(item) { ItemLabel(item: item, location: search.isDeep ? path : nil).contentShape(Rectangle()) }
            #if os(macOS)
            Button { download([item]) } label: { Image(systemName: "arrow.down.circle") }
                .buttonStyle(.borderless)
                .disabled(downloadFlow.isBusy)
                .help(item.isDirectory ? "Download Folder" : "Download File")
                .accessibilityLabel("Download \(item.name)")
                .accessibilityIdentifier("download-\(item.name)")
            #endif
        }
        .swipeActions {
            Button(hasTrash ? "Trash" : "Delete", role: .destructive) { deleting = [item] }
            if canRename {
                Button("Move") { moving = MoveRequest(items: [item]) }.tint(.indigo)
                Button("Rename") { startRename(item) }
            }
        }
        .swipeActions(edge: .leading) {
            Button("Download", systemImage: "arrow.down.circle") { download([item]) }
                .disabled(downloadFlow.isBusy)
                .tint(.blue)
        }
        .contextMenu { itemMenu(item) }
    }

    @ViewBuilder
    private func itemMenu(_ item: RemoteItem) -> some View {
        if !item.isDirectory {
            Button("Quick Look", systemImage: "eye") { Task { await preview(item) } }
        }
        Button("Download", systemImage: "arrow.down.circle") { download([item]) }
            .disabled(downloadFlow.isBusy)
        if search.isDeep {
            Button("Show in Folder", systemImage: "folder") { navigator.show(connection, item.path.parent ?? .root) }
        }
        if item.isDirectory {
            let favorite = model.isFavorite(connection, item.path)
            Button(favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: favorite ? "star.slash" : "star") {
                model.toggleFavorite(connection, item.path)
            }
        }
        Divider()
        if canRename {
            Button("Rename", systemImage: "pencil") { startRename(item) }
            Button("Move…", systemImage: "folder") { moving = MoveRequest(items: [item]) }
        }
        Button(hasTrash ? "Move to Trash" : "Delete", systemImage: "trash", role: .destructive) { deleting = [item] }
    }

    // MARK: Bars

    private var selectionBar: some View {
        VStack(spacing: 8) {
            Text(selection.isEmpty ? "Select items" : "\(selection.count) selected").font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Button("Download", systemImage: "arrow.down.circle") {
                    download(selectedItems)
                    endSelecting()
                }
                .disabled(selection.isEmpty || downloadFlow.isBusy)
                Spacer()
                Button("Move", systemImage: "folder") { moving = MoveRequest(items: selectedItems) }
                    .disabled(selection.isEmpty || !canRename)
                Spacer()
                Button(hasTrash ? "Trash" : "Delete", systemImage: "trash", role: .destructive) { deleting = selectedItems }
                    .disabled(selection.isEmpty)
            }
        }
        .padding()
        .background(.bar)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if selecting {
            ToolbarItem {
                Button(selection.count == shown.count ? "Deselect All" : "Select All") {
                    selection = selection.count == shown.count ? [] : Set(shown.map(\.path))
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Done") { endSelecting() }.accessibilityIdentifier("browserSelect")
            }
        } else {
            #if os(macOS)
            ToolbarItem {
                Picker("View", selection: $grid) {
                    Label("List", systemImage: "list.bullet").tag(false)
                    Label("Icons", systemImage: "square.grid.2x2").tag(true)
                }
                .pickerStyle(.segmented)
                .help("Show as a list or as icons")
            }
            #endif
            ToolbarItem {
                Menu {
                    Button("Select", systemImage: "checkmark.circle") { selecting = true; selection = [] }
                        .disabled(shown.isEmpty)
                        .accessibilityIdentifier("browserSelect")
                    #if os(iOS)
                    Picker("View", selection: $grid) {
                        Label("List", systemImage: "list.bullet").tag(false)
                        Label("Icons", systemImage: "square.grid.2x2").tag(true)
                    }
                    .pickerStyle(.inline)
                    #endif
                    Picker("Sort By", selection: Binding(get: { sort }, set: { new in
                        if new == sort { ascending.toggle() } else { sort = new; ascending = new == .name || new == .kind }
                    })) {
                        ForEach(FolderSort.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Button(ascending ? "Reverse Order" : "Normal Order", systemImage: "arrow.up.arrow.down") { ascending.toggle() }
                    Divider()
                    if !path.isRoot {
                        let favorite = model.isFavorite(connection, path)
                        Button(favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: favorite ? "star.slash" : "star") {
                            model.toggleFavorite(connection, path)
                        }
                        .accessibilityIdentifier("toggleFavorite")
                    }
                    #if os(macOS)
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
                        .keyboardShortcut("r")
                    #endif
                    if hasTrash {
                        Button("Show Trash", systemImage: "trash") { showingTrash = true }
                            .accessibilityIdentifier("openTrash")
                    }
                } label: {
                    Label("View Options", systemImage: "ellipsis.circle")
                }
                .accessibilityIdentifier("browserMore")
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
                    .accessibilityIdentifier("newFolder")
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .help("Upload files or make a folder here")
                .accessibilityIdentifier("browserAdd")
            }
        }
    }

    // MARK: Actions

    private func endSelecting() {
        selecting = false
        selection = []
    }

    private func startRename(_ item: RemoteItem) {
        renameText = item.name
        renaming = item
    }

    private func download(_ chosen: [RemoteItem]) {
        for item in chosen where !item.isDirectory { model.noteOpened(connection, item.path, isFolder: false) }
        Task { await downloadFlow.start(chosen, from: connection, model: model) }
    }

    private func upload(_ urls: [URL]) {
        model.noteOpened(connection, path, isFolder: true)
        Task { await model.enqueueUpload(urls: urls, connection: connection, destination: path) }
    }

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
        problem = (Friendly.message(error, place: connection.name), Friendly.technical(error))
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let listing = try await withProvider { try await $0.list(path) }
            items = listing.filter { !$0.name.hasPrefix(TempFileUploadSink.tempPrefix) }
            problem = nil
        } catch is CancellationError {
        } catch {
            report(error)
        }
    }

    /// Runs one change, then shows the folder as it is now.
    private func change(_ body: (any StorageProvider) async throws -> Void) async {
        do {
            try await withProvider(body)
            await reload()
        } catch {
            await reload()
            report(error)
        }
    }

    private func createFolder() async {
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        await change { try await $0.createDirectory(try path.appending(name)) }
    }

    private func rename(_ item: RemoteItem, to name: String) async {
        guard let parent = item.path.parent else { return }
        await change { try await $0.move(item.path, to: try parent.appending(name.trimmingCharacters(in: .whitespaces))) }
        renaming = nil
    }

    private func move(_ chosen: [RemoteItem], to directory: RemotePath) async {
        endSelecting()
        await change { provider in
            for item in chosen { try await provider.move(item.path, to: try directory.appending(item.name)) }
        }
    }

    private func delete(_ chosen: [RemoteItem]) async {
        endSelecting()
        await change { provider in
            for item in chosen { try await provider.delete(item.path) }
        }
        deleting = []
    }

    private func preview(_ item: RemoteItem) async {
        opening = item.path
        defer { opening = nil }
        do {
            let destination = try PreviewFile.location(for: item.name)
            try await withProvider { try await $0.download(item.path, to: destination) { _ in } }
            model.noteOpened(connection, item.path, isFolder: false)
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

/// Icon, name, size and date. Wide windows line the details up in columns.
struct ItemLabel: View {
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @Environment(\.dynamicTypeSize) private var typeSize
    let item: RemoteItem
    /// Search results also show which folder below this one holds them.
    var location: RemotePath?

    private var wide: Bool {
        #if os(iOS)
        sizeClass == .regular && !typeSize.isAccessibilitySize
        #else
        true
        #endif
    }

    private var folder: String? {
        guard let location, let parent = item.path.parent else { return nil }
        let inside = parent.components.dropFirst(location.components.count)
        return inside.isEmpty ? nil : inside.joined(separator: " › ")
    }

    private var size: String { item.size.map { item.isDirectory ? "" : Format.bytes($0) } ?? "" }

    var body: some View {
        HStack(spacing: 12) {
            RowIcon(symbol: item.isDirectory ? "folder.fill" : FileIcon.symbol(for: item.name), tint: item.isDirectory ? .accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                if let folder { Text("In \(folder)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
                if !wide, !(detail.isEmpty) { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            if wide {
                Group {
                    Text(item.modified?.formatted(date: .abbreviated, time: .shortened) ?? "").frame(width: 170, alignment: .leading)
                    Text(size).frame(width: 80, alignment: .trailing)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        [size, item.modified?.formatted(date: .abbreviated, time: .omitted) ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

#if os(iOS)
/// On iPhone the title opens the folders above this one.
private struct AncestorMenu: ViewModifier {
    let connection: ConnectionProfile
    let ancestors: [RemotePath]
    let navigate: (RemotePath) -> Void

    func body(content: Content) -> some View {
        if ancestors.isEmpty { content } else {
            content.toolbarTitleMenu {
                ForEach(ancestors, id: \.string) { ancestor in
                    Button(ancestor.isRoot ? connection.name : ancestor.name, systemImage: ancestor.isRoot ? ConnectionRow.icon(for: connection.kind) : "folder") { navigate(ancestor) }
                }
            }
        }
    }
}
#endif

/// Location › Folder › Folder, each one a way back.
struct PathBar: View {
    let connection: ConnectionProfile
    let path: RemotePath
    let navigate: (RemotePath) -> Void

    var body: some View {
        // A long path scrolls, showing its end; a short one starts at the left.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { crumbs; Spacer(minLength: 0) }
            ScrollView(.horizontal) { crumbs }
                .scrollIndicators(.hidden)
                .defaultScrollAnchor(.trailing)
        }
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var crumbs: some View {
        HStack(spacing: 8) {
            if path.isRoot {
                Label(connection.name, systemImage: ConnectionRow.icon(for: connection.kind)).fontWeight(.semibold)
            } else {
                Button { navigate(.root) } label: { Label(connection.name, systemImage: ConnectionRow.icon(for: connection.kind)) }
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
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

/// Filters the folder on screen, or walks the folders inside it.
@MainActor
@Observable
final class FolderSearch {
    enum Scope { case folder, inside }
    var text = ""
    var scope = Scope.folder
    private(set) var results: [RemoteItem] = []
    private(set) var running = false
    private(set) var note: String?

    var isDeep: Bool { scope == .inside && !text.trimmingCharacters(in: .whitespaces).isEmpty }
    var key: String { isDeep ? text : "" }

    private static let folderLimit = 3_000
    private static let resultLimit = 500

    func run(from root: RemotePath, provider make: () throws -> any StorageProvider) async {
        results = []
        note = nil
        running = false
        guard isDeep else { return }
        let wanted = text.trimmingCharacters(in: .whitespaces)
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        running = true
        var visited = 0, unreadable = 0
        do {
            let provider = try make()
            try await provider.connect()
            defer { Task { await provider.disconnect() } }
            var pending = [root]
            while !pending.isEmpty, visited < Self.folderLimit, results.count < Self.resultLimit {
                try Task.checkCancellation()
                let folder = pending.removeFirst()
                visited += 1
                guard let items = try? await provider.list(folder) else { unreadable += 1; continue }
                results += items.filter { $0.name.localizedStandardContains(wanted) }
                pending += items.filter(\.isDirectory).map(\.path)
                note = "Searching… \(visited) folder\(visited == 1 ? "" : "s") checked"
            }
            let partial = !pending.isEmpty
            note = partial ? "Search stopped after \(visited) folders. Open a folder closer to the file and search again." : nil
            if unreadable > 0 { note = (note.map { $0 + " " } ?? "") + "\(unreadable) folder\(unreadable == 1 ? "" : "s") couldn’t be searched." }
        } catch is CancellationError {
            return
        } catch {
            note = Friendly.message(error)
        }
        running = false
    }
}

enum PreviewFile {
    /// A fresh temporary folder, so the file keeps its own name.
    static func location(for name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Previews/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(name)
    }
}
