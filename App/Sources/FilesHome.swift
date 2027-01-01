import FileCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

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
    case upload([URL])

    var id: String {
        switch self {
        case .add: return "add"
        case .manual(let prefill): return "manual-\(prefill?.kind.rawValue ?? "")-\(prefill?.host ?? "")"
        case .edit(let profile): return "edit-" + profile.id.uuidString
        case .storage(let profile): return "storage-" + profile.id.uuidString
        case .upload: return "upload"
        }
    }
}

/// What a location's menu can present, shared by the home list and sidebar.
@MainActor
@Observable
final class LocationActions {
    var sheet: StorageSheet?
    var removing: ConnectionProfile?
}

extension View {
    func locationActions(_ actions: LocationActions) -> some View { modifier(LocationActionsModifier(actions: actions)) }
}

private struct LocationActionsModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    @Bindable var actions: LocationActions

    func body(content: Content) -> some View {
        content
            .sheet(item: $actions.sheet) { sheet in
                switch sheet {
                case .add: AddLocationView { actions.sheet = $0 }
                case .manual(let prefill): AddStorageView(existing: nil, prefill: prefill)
                case .edit(let connection): AddStorageView(existing: connection)
                case .storage(let connection): StorageView(connection: connection)
                case .upload(let urls): UploadDestinationView(urls: urls)
                }
            }
            .confirmationDialog(
                "Remove \(actions.removing?.name ?? "")?", isPresented: Binding(get: { actions.removing != nil }, set: { if !$0 { actions.removing = nil } }),
                titleVisibility: .visible, presenting: actions.removing
            ) { connection in
                Button("Remove Location", role: .destructive) {
                    do { try model.remove(connection) } catch { model.lastError = error.localizedDescription }
                }
            } message: { connection in
                Text(connection.syncsWithICloud
                     ? "It is removed from this device and your other devices that share it through iCloud. The files there are not touched."
                     : "It is removed from this device, with its saved password. The files there are not touched.")
            }
    }
}

struct LocationMenu: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionProfile
    let actions: LocationActions

    var body: some View {
        #if os(macOS)
        if connection.kind == .smb {
            Button("Open in Finder", systemImage: "folder") { openInFinder() }
            if let root = try? connection.validatedRoot(), !root.isRoot {
                Button("Add the Entire Shared Drive…", systemImage: "externaldrive.badge.plus") {
                    actions.sheet = .manual(StoragePrefill(kind: .smb, name: "\(connection.share) (Entire Share)", host: connection.host,
                                                           port: connection.port, share: connection.share, username: connection.username,
                                                           domain: connection.domain, requireEncryption: connection.requireEncryption))
                }
            }
        }
        #endif
        if connection.kind == .homeServices || model.summaries[connection.id]?.usage != nil {
            Button("Storage and Limits", systemImage: "chart.pie") { actions.sheet = .storage(connection) }
        }
        if connection.kind == .homeServices, !connection.networkHost.isEmpty {
            Button("Add a Shared Drive on This Server…", systemImage: "externaldrive.badge.plus") {
                actions.sheet = .manual(StoragePrefill(kind: .smb, host: connection.networkHost))
            }
        }
        if ICloudKeychainLocationSync.syncable(connection) {
            Toggle(isOn: Binding(get: { connection.syncsWithICloud }, set: { model.setICloudSync($0, for: connection) })) {
                Label("Use on My Other Devices", systemImage: "icloud")
            }
        }
        Divider()
        Button("Edit Location", systemImage: "pencil") { actions.sheet = .edit(connection) }
        Button("Remove Location", systemImage: "trash", role: .destructive) { actions.removing = connection }
    }

    #if os(macOS)
    private func openInFinder() {
        var address = URLComponents()
        address.scheme = "smb"
        address.host = connection.host
        address.port = connection.port
        address.path = "/" + connection.share
        guard let url = address.url, NSWorkspace.shared.open(url) else {
            model.lastError = "Finder couldn’t open this shared drive. Check its address in Edit Location."
            return
        }
    }
    #endif
}

/// The start of Files: every place files can be kept, then favorites and recents.
struct FilesHome: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    @State private var actions = LocationActions()
    @State private var importing = false

    #if os(macOS)
    private static let emptyDescription = "Add a folder or drive on this Mac, a shared drive, a NAS, or a server you run. Then browse, upload and download files here."
    #else
    private static let emptyDescription = "Add a folder on this device, a USB drive, a shared drive or NAS, or a server you run. Then browse, upload and download files here."
    #endif

    var body: some View {
        Group {
            if model.connections.isEmpty {
                ContentUnavailableView {
                    Label("No Locations Yet", systemImage: "externaldrive.badge.plus")
                } description: {
                    Text(Self.emptyDescription)
                } actions: {
                    Button("Add a Location") { actions.sheet = .add }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("addStorageEmpty")
                }
            } else {
                list
            }
        }
        .navigationTitle("Files")
        .toolbar {
            #if os(macOS)
            ToolbarItem {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refreshSummaries() } }
            }
            #endif
            ToolbarItem {
                Button("Upload", systemImage: "arrow.up.doc") { importing = true }
                    .disabled(model.connections.isEmpty)
                    .help("Choose files, then where to put them")
                    .accessibilityIdentifier("homeUpload")
            }
            #if os(iOS)
            if navigator.isCompact {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Location", systemImage: "plus") { actions.sheet = .add }
                        .accessibilityIdentifier("addStorage")
                }
            }
            #endif
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            actions.sheet = .upload(urls)
        }
        .locationActions(actions)
        .task(id: model.connections) { await model.refreshSummaries() }
    }

    private var list: some View {
        List {
            Section("Locations") {
                ForEach(model.places) { connection in
                    Button { navigator.show(connection) } label: {
                        LocationCard(connection: connection, summary: model.summaries[connection.id])
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("location-\(connection.name)")
                    .contextMenu { LocationMenu(connection: connection, actions: actions) }
                    .swipeActions {
                        Button("Remove", role: .destructive) { actions.removing = connection }
                        Button("Edit") { actions.sheet = .edit(connection) }
                    }
                }
            }
            placeSection("Favorites", model.available(model.favorites), icon: "star.fill")
            placeSection("Recent", Array(model.available(model.recents).prefix(8)), icon: nil)
        }
        .refreshable { await model.refreshSummaries() }
    }

    @ViewBuilder
    private func placeSection(_ title: String, _ places: [SavedPlace], icon: String?) -> some View {
        if !places.isEmpty {
            Section(title) {
                ForEach(places) { place in
                    if let connection = model.connection(place.connectionID) {
                        Button { open(place, connection) } label: {
                            RowLabel(symbol: icon ?? (place.isFolder ? "folder.fill" : FileIcon.symbol(for: place.path.name)),
                                     title: place.path.name, tint: place.isFolder ? .accentColor : .secondary) {
                                Text(([connection.name] + place.path.components.dropLast()).joined(separator: " › "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("\(title.lowercased())-\(place.path.name)")
                        .swipeActions {
                            if icon != nil {
                                Button("Remove", role: .destructive) { model.toggleFavorite(connection, place.path) }
                            }
                        }
                        .contextMenu {
                            if icon != nil {
                                Button("Remove from Favorites", systemImage: "star.slash") { model.toggleFavorite(connection, place.path) }
                            } else {
                                Button("Show in Folder", systemImage: "folder") { navigator.show(connection, place.path.parent ?? .root) }
                                Button("Clear Recents", systemImage: "clock.badge.xmark") { model.recents = [] }
                            }
                        }
                    }
                }
            }
        }
    }

    private func open(_ place: SavedPlace, _ connection: ConnectionProfile) {
        if place.isFolder {
            navigator.show(connection, place.path)
        } else {
            navigator.show(connection, place.path.parent ?? .root)
            navigator.filePath.append(FileLocation(connection: connection, item: RemoteItem(path: place.path, isDirectory: false, size: nil, modified: nil)))
        }
    }
}

/// Files picked first, destination second: choose a location, then a folder.
struct UploadDestinationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let urls: [URL]

    private var what: String { urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : "\(urls.count) items" }

    var body: some View {
        NavigationStack {
            List {
                Section("Upload \(what) to") {
                    ForEach(model.places) { connection in
                        NavigationLink {
                            FolderPickerLevel(connection: connection, path: .root, excluded: [], actionTitle: "Upload Here") { folder in
                                Task { await model.enqueueUpload(urls: urls, connection: connection, destination: folder) }
                                dismiss()
                            }
                        } label: {
                            Label(connection.name, systemImage: ConnectionRow.icon(for: connection.kind))
                        }
                        .accessibilityIdentifier("uploadTo-\(connection.name)")
                    }
                }
            }
            .navigationTitle("Choose a Destination")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 420)
        #endif
    }
}

/// Name, reachability and space for one location.
struct LocationCard: View {
    let connection: ConnectionProfile
    let summary: LocationSummary?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RowIcon(symbol: ConnectionRow.icon(for: connection.kind))
            VStack(alignment: .leading, spacing: 5) {
                Text(connection.name).font(.headline)
                if let problem = summary?.problem {
                    let unreachable = "\(connection.name) can’t be reached. "
                    StatusText(health: .attention, text: problem.hasPrefix(unreachable) ? "Can’t be reached" : problem)
                    if problem.hasPrefix(unreachable) {
                        Text(problem.dropFirst(unreachable.count)).font(.subheadline).foregroundStyle(.secondary)
                    }
                } else if let usage = summary?.usage {
                    StorageBar(usage: usage).frame(height: 6)
                    Text("\(Format.bytes(usage.freeBytes)) free of \(Format.bytes(usage.totalBytes))")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if let warning = Self.spaceWarning(usage) { StatusText(health: .attention, text: warning) }
                } else if summary == nil {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Connecting…").font(.subheadline).foregroundStyle(.secondary) }
                } else {
                    StatusText(health: .healthy, text: "Connected")
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                .padding(.top, 4)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    static func spaceWarning(_ usage: StorageUsage) -> String? {
        if usage.totalBytes > 0, Double(usage.freeBytes) / Double(usage.totalBytes) < 0.05 { return "Almost full" }
        if usage.files?.isFull == true { return "The space set aside for files is full" }
        if usage.backups?.isFull == true { return "The space set aside for backups is full" }
        return nil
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

enum ConnectionRow {
    static func icon(for kind: ProviderKind) -> String {
        switch kind {
        case .smb: return "externaldrive.connected.to.line.below"
        case .homeServices: return "server.rack"
        case .localFolder: return "internaldrive"
        case .webDAV: return "globe"
        case .sftp: return "desktopcomputer"
        }
    }
}

enum FileIcon {
    static func type(for name: String) -> UTType? { UTType(filenameExtension: (name as NSString).pathExtension) }

    static func symbol(for name: String) -> String {
        guard let type = type(for: name) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "archivebox" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }

    static func kind(of item: RemoteItem) -> String {
        item.isDirectory ? "Folder" : (type(for: item.name)?.localizedDescription ?? "Document")
    }
}
