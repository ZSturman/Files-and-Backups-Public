import FileCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import PhotosUI
#endif

struct BrowseLocation: Hashable {
    var connection: ConnectionProfile
    var path: RemotePath
}

/// Prefilled values for the manual setup form (from discovery or Tailscale).
struct StoragePrefill: Hashable {
    var kind: ProviderKind
    var name = ""
    var host = ""
    var port: Int?
    var baseURL = ""
    var share = ""
    var username = ""
    var domain = ""
    var requireEncryption = false
}

/// One sheet drives add, edit and per-location screens; SwiftUI honors only
/// one `.sheet` modifier per view.
enum StorageSheet: Identifiable {
    case add
    case manual(StoragePrefill?)
    case edit(ConnectionProfile)
    case storage(ConnectionProfile)
    case phoneBackup

    var id: String {
        switch self {
        case .add: return "add"
        case .manual(let prefill): return "manual-\(prefill?.kind.rawValue ?? "")-\(prefill?.host ?? "")"
        case .edit(let profile): return "edit-" + profile.id.uuidString
        case .storage(let profile): return "storage-" + profile.id.uuidString
        case .phoneBackup: return "phoneBackup"
        }
    }
}

/// Home screen: every location with its space, Files/Backups limits and
/// latest backup, plus one-tap uploads into it.
struct FilesTab: View {
    @Environment(AppModel.self) private var model
    @State private var sheet: StorageSheet?
    @State private var removing: ConnectionProfile?
    @State private var uploadTarget: ConnectionProfile?
    @State private var uploadKind: UTType = .item
    @State private var importing = false
    #if os(macOS)
    private enum SidebarSelection: Hashable {
        case overview
        case location(UUID)
    }
    @State private var sidebarSelection: SidebarSelection? = .overview
    #else
    @State private var photoTarget: ConnectionProfile?
    @State private var choosingPhotos = false
    @State private var photoSelection: [PhotosPickerItem] = []
    #endif

    var body: some View {
        Group {
            #if os(macOS)
            macLocations
            #else
            NavigationStack {
                overview
                    .navigationDestination(for: BrowseLocation.self) { location in
                        BrowserView(connection: location.connection, path: location.path)
                    }
                    .toolbar { addLocationToolbar }
            }
            #endif
        }
        .task(id: model.connections) { await model.refreshSummaries() }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .add: AddLocationView { self.sheet = $0 }
            case .manual(let prefill): AddStorageView(existing: nil, prefill: prefill)
            case .edit(let connection): AddStorageView(existing: connection)
            case .storage(let connection): StorageView(connection: connection)
            case .phoneBackup:
                #if os(iOS)
                PhoneBackupView()
                #else
                EmptyView()
                #endif
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [uploadKind], allowsMultipleSelection: uploadKind != .folder) { result in
            guard let target = uploadTarget, case .success(let urls) = result else { return }
            Task { await model.enqueueUpload(urls: urls, connection: target, destination: model.initialFolder(for: target)) }
        }
        #if os(iOS)
        .photosPicker(isPresented: $choosingPhotos, selection: $photoSelection, matching: .any(of: [.images, .videos]), photoLibrary: .shared())
        .onChange(of: photoSelection) { _, items in
            guard !items.isEmpty, let target = photoTarget else { return }
            photoSelection = []
            Task { await PhotoImport.upload(items, to: target, folder: model.initialFolder(for: target), model: model) }
        }
        #endif
        .confirmationDialog(
            "Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { connection in
            Button("Remove Location", role: .destructive) {
                do { try model.remove(connection) } catch { model.lastError = error.localizedDescription }
            }
        } message: { connection in
            Text(connection.syncsWithICloud
                 ? "Removes the saved connection from this device and your other devices that share it through iCloud. Files on the location are not touched."
                 : "Removes the saved connection and its password from this device. Files on the location are not touched.")
        }
    }

    #if os(macOS)
    private var macLocations: some View {
        NavigationSplitView {
            List(selection: $sidebarSelection) {
                Label("Overview", systemImage: "rectangle.grid.1x2")
                    .tag(SidebarSelection.overview)
                Section("Locations") {
                    ForEach(model.connections) { connection in
                        Label(connection.name, systemImage: ConnectionRow.icon(for: connection.kind))
                            .tag(SidebarSelection.location(connection.id))
                            .accessibilityIdentifier("sidebar-location-\(connection.name)")
                            .contextMenu { menuItems(connection) }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 205)
            .toolbar { addLocationToolbar }
        } detail: {
            if case .location(let id) = sidebarSelection,
               let connection = model.connections.first(where: { $0.id == id }) {
                MacLocationBrowser(connection: connection)
                    .id(connection)
            } else {
                overview
                    .toolbar {
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refreshSummaries() } }
                    }
            }
        }
        .onChange(of: model.connections.map(\.id)) { _, ids in
            if case .location(let id) = sidebarSelection, !ids.contains(id) { sidebarSelection = .overview }
        }
    }
    #endif

    private var addLocationToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button("Add Location", systemImage: "plus") { sheet = .add }
                .accessibilityIdentifier("addStorage")
        }
    }

    #if os(macOS)
    private static let emptyDescription = "Browse, upload and download files on a folder or disk on this Mac, a shared drive, a NAS, or a server you run."
    #else
    private static let emptyDescription = "Browse, upload and download files in a folder on this device, on a USB drive, on a shared drive or NAS, or on a server you run."
    #endif

    private var overview: some View {
        Group {
            if model.connections.isEmpty {
                ContentUnavailableView {
                    Label("No Locations Yet", systemImage: "externaldrive.badge.plus")
                } description: {
                    Text(Self.emptyDescription)
                } actions: {
                    Button("Add a Location") { sheet = .add }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("addStorageEmpty")
                }
            } else {
                List {
                    ForEach(model.connections) { connection in
                        locationSection(connection)
                    }
                    #if os(iOS)
                    Section("This \(UIDevice.current.model)") {
                        Button { sheet = .phoneBackup } label: { PhoneBackupRow() }
                            .buttonStyle(.plain)
                    }
                    #endif
                    Section {
                        Text("Uploading copies files to a location. Versioned backups (the Mac companion, phone backup) appear as “Last backup”; see Backups for every backup and its history.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .refreshable { await model.refreshSummaries() }
            }
        }
        .navigationTitle("Locations")
    }

    @ViewBuilder
    private func locationSection(_ connection: ConnectionProfile) -> some View {
        Section {
            Group {
                #if os(macOS)
                Button { sidebarSelection = .location(connection.id) } label: {
                    LocationCard(connection: connection, summary: model.summaries[connection.id])
                }
                .buttonStyle(.plain)
                #else
                NavigationLink(value: BrowseLocation(connection: connection, path: model.initialFolder(for: connection))) {
                    LocationCard(connection: connection, summary: model.summaries[connection.id])
                }
                #endif
            }
            .accessibilityIdentifier("location-\(connection.name)")
            .contextMenu { menuItems(connection) }
            .swipeActions {
                Button("Remove", role: .destructive) { removing = connection }
                Button("Edit") { sheet = .edit(connection) }
            }
            HStack(spacing: 16) {
                Button { startUpload(to: connection, kind: .item) } label: { Label("Add Files", systemImage: "doc.badge.plus") }
                Button { startUpload(to: connection, kind: .folder) } label: { Label("Add Folder", systemImage: "folder.badge.plus") }
                #if os(iOS)
                Button { photoTarget = connection; choosingPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }
                #endif
                Spacer()
                Menu { menuItems(connection) } label: { Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
                    .menuIndicator(.hidden)
                    .fixedSize()
            }
            .buttonStyle(.borderless)
            .font(.subheadline)
            #if os(iOS)
            .labelStyle(CompactLabelStyle())
            #endif
        }
    }

    @ViewBuilder
    private func menuItems(_ connection: ConnectionProfile) -> some View {
        #if os(macOS)
        if connection.kind == .smb {
            Button("Open Share in Finder", systemImage: "folder") { openInFinder(connection) }
            if let root = try? connection.validatedRoot(), !root.isRoot {
                Button("Add Entire Share as a Location…", systemImage: "externaldrive.badge.plus") {
                    sheet = .manual(StoragePrefill(kind: .smb, name: "\(connection.share) (Entire Share)", host: connection.host,
                                                   port: connection.port, share: connection.share, username: connection.username,
                                                   domain: connection.domain, requireEncryption: connection.requireEncryption))
                }
            }
        }
        #endif
        if connection.kind == .homeServices, !connection.networkHost.isEmpty {
            Button("Add Network Drive on This Pi…", systemImage: "externaldrive.badge.plus") {
                sheet = .manual(StoragePrefill(kind: .smb, host: connection.networkHost))
            }
        }
        if connection.kind == .homeServices || model.summaries[connection.id]?.usage != nil {
            Button("Storage and Limits", systemImage: "chart.pie") { sheet = .storage(connection) }
        }
        if ICloudKeychainLocationSync.syncable(connection) {
            Toggle(isOn: Binding(get: { connection.syncsWithICloud }, set: { model.setICloudSync($0, for: connection) })) {
                Label("Use on My Other Devices", systemImage: "icloud")
            }
        }
        Button("Edit", systemImage: "pencil") { sheet = .edit(connection) }
        Button("Remove", systemImage: "trash", role: .destructive) { removing = connection }
    }

    #if os(macOS)
    private func openInFinder(_ connection: ConnectionProfile) {
        var address = URLComponents()
        address.scheme = "smb"
        address.host = connection.host
        address.port = connection.port
        address.path = "/" + connection.share
        guard let url = address.url, NSWorkspace.shared.open(url) else {
            model.lastError = "Finder couldn’t open this SMB share. Check the server address in Edit Location."
            return
        }
    }
    #endif

    private func startUpload(to connection: ConnectionProfile, kind: UTType) {
        uploadTarget = connection
        uploadKind = kind
        importing = true
    }
}

#if os(macOS)
/// Each selected location owns its own folder history. The path stays relative
/// to that connection so navigating up can never leave its configured root.
private struct MacLocationBrowser: View {
    let connection: ConnectionProfile
    @State private var history: [BrowseLocation] = []

    var body: some View {
        NavigationStack(path: $history) {
            folder(.root)
                .navigationDestination(for: BrowseLocation.self) { location in
                    folder(location.path)
                }
        }
    }

    private func folder(_ path: RemotePath) -> some View {
        BrowserView(connection: connection, path: path) { ancestor in
            if ancestor.isRoot {
                history.removeAll()
            } else if let index = history.firstIndex(where: { $0.path == ancestor }) {
                history.removeLast(history.count - index - 1)
            }
        }
    }
}
#endif

#if os(iOS)
/// Icon above a short title, so three actions fit on an iPhone row.
struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 2) {
            configuration.icon.font(.body)
            configuration.title.font(.caption2)
        }
    }
}
#endif

/// Name, route, space used and latest backup for one location.
struct LocationCard: View {
    let connection: ConnectionProfile
    let summary: LocationSummary?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: ConnectionRow.icon(for: connection.kind))
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(connection.name).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if connection.syncsWithICloud {
                    Image(systemName: "icloud").foregroundStyle(.secondary).accessibilityLabel("Shared through iCloud")
                }
            }
            if let usage = summary?.usage {
                StorageBar(usage: usage).frame(height: 8)
                Text("\(Format.bytes(usage.usedBytes)) used of \(Format.bytes(usage.totalBytes)) · \(Format.bytes(usage.freeBytes)) free")
                    .font(.caption).foregroundStyle(.secondary)
                allocationLine(usage)
            } else if let problem = summary?.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).lineLimit(3)
            } else if summary == nil {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Checking…").font(.caption).foregroundStyle(.secondary) }
            } else {
                Text("This location does not report its capacity.").font(.caption).foregroundStyle(.secondary)
            }
            if let backup = summary?.lastBackup {
                Label("Last backup: \(backup.date.formatted(date: .abbreviated, time: .shortened)) · \(backup.source)",
                      systemImage: backup.overdue ? "exclamationmark.arrow.circlepath" : "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(backup.overdue ? Color.orange : Color.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        // The card is a plain button on the Mac: without this only its text and icon take clicks.
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        let kind = connection.kind == .homeServices ? "Raspberry Pi · Home Services" : connection.kind.displayName
        return connection.kind == .localFolder ? kind : "\(kind) · \(connection.networkRoute.displayName)"
    }

    @ViewBuilder
    private func allocationLine(_ usage: StorageUsage) -> some View {
        let parts = [("Files", usage.files), ("Backups", usage.backups)].compactMap { name, allocation -> String? in
            guard let allocation, let limit = allocation.limitBytes else { return nil }
            return "\(name) \(Format.bytes(allocation.usedBytes ?? 0)) of \(Format.bytes(limit))"
        }
        if !parts.isEmpty {
            Text(parts.joined(separator: " · ")).font(.caption).foregroundStyle(usage.files?.isFull == true ? Color.red : Color.secondary)
        }
    }
}

/// Stacked bar: this app's files and backups, other apps, other data, free.
struct StorageBar: View {
    let usage: StorageUsage

    struct Segment: Identifiable {
        var id: String
        var bytes: Int64
        var color: Color
    }

    static func segments(_ usage: StorageUsage) -> [Segment] {
        guard !usage.categories.isEmpty else {
            return [Segment(id: "used", bytes: usage.usedBytes, color: .accentColor)]
        }
        return usage.categories.compactMap { category in
            guard let used = category.usedBytes, used > 0 else { return nil }
            return Segment(id: category.id, bytes: used, color: color(for: category))
        }
    }

    static func color(for category: StorageUsage.Category) -> Color {
        switch category.id {
        case "files": return .blue
        case "backups": return .purple
        case "trash", "upload_staging": return .teal
        case "other": return .gray
        case "volume_reserve": return .secondary
        default: return category.belongsToFilesBackups ? .indigo : .orange
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let total = max(Double(usage.totalBytes), 1)
            HStack(spacing: 1) {
                ForEach(Self.segments(usage)) { segment in
                    Rectangle().fill(segment.color)
                        .frame(width: max(2, geometry.size.width * Double(segment.bytes) / total))
                }
                Spacer(minLength: 0)
            }
            .frame(width: geometry.size.width, alignment: .leading)
            .background(Color.secondary.opacity(0.2))
            .clipShape(Capsule())
        }
        .accessibilityElement()
        .accessibilityLabel("\(Format.bytes(usage.usedBytes)) used of \(Format.bytes(usage.totalBytes))")
    }
}

struct ConnectionRow: View {
    let connection: ConnectionProfile

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: Self.icon(for: connection.kind))
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(connection.name)
                Text(connection.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    static func icon(for kind: ProviderKind) -> String {
        switch kind {
        case .smb: return "server.rack"
        case .homeServices: return "externaldrive.connected.to.line.below"
        case .localFolder: return "internaldrive"
        case .webDAV: return "globe"
        case .sftp: return "terminal"
        }
    }
}
