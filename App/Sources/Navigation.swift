import FileCore
import SwiftUI

struct BrowseLocation: Hashable {
    var connection: ConnectionProfile
    var path: RemotePath
}

/// One file's information screen.
struct FileLocation: Hashable {
    var connection: ConnectionProfile
    var item: RemoteItem
}

/// A folder or file the user marked or opened, stored per device.
struct SavedPlace: Codable, Hashable, Identifiable {
    var connectionID: UUID
    var path: RemotePath
    var isFolder: Bool
    var date: Date
    var id: String { connectionID.uuidString + path.string }

    func matches(_ connection: ConnectionProfile, _ other: RemotePath) -> Bool { connectionID == connection.id && path == other }
}

/// Top-level destinations: tabs on iPhone, sidebar rows on iPad and Mac.
enum AppSection: Hashable {
    case files
    case location(UUID)
    case favorite(SavedPlace)
    case transfers, backups, restore, protection, settings

    /// The iPhone tab that contains this destination.
    var tab: AppTab {
        switch self {
        case .files, .location, .favorite: return .files
        case .transfers: return .transfers
        case .backups, .restore, .protection: return .backups
        case .settings: return .settings
        }
    }
}

enum AppTab: String, Hashable { case files, transfers, backups, settings }

enum BackupRoute: Hashable {
    case detail(String)
    case restore
    case restoreFrom(String)
    case browse(RestoreLocation)
    case protection
    case older(UUID)
}

/// Where the user is. Kept outside the views, so an iPad window that changes
/// between tab and sidebar layout stays on the same screen.
@MainActor
@Observable
final class Navigator {
    var section: AppSection = .files
    var filePath = NavigationPath()
    var backupPath = NavigationPath()
    /// Set by the root view: the iPhone layout starts at the list of places.
    var isCompact = false
    var creatingBackup = false

    var tab: AppTab {
        get { section.tab }
        // Changing tabs keeps each tab's place: coming back from Transfers
        // shows the folder that was open.
        set { if section.tab != newValue { section = AppSection(newValue) } }
    }

    func select(_ new: AppSection) {
        if new.tab == .files { filePath = NavigationPath() }
        if new.tab == .backups {
            backupPath = NavigationPath()
            if isCompact {
                if new == .restore { backupPath.append(BackupRoute.restore) }
                if new == .protection { backupPath.append(BackupRoute.protection) }
                section = .backups
                return
            }
        }
        section = new
    }

    /// Opens a folder with its parents behind it, so Back leads upward.
    func show(_ connection: ConnectionProfile, _ path: RemotePath = .root) {
        var stack = NavigationPath()
        if isCompact { stack.append(BrowseLocation(connection: connection, path: .root)) }
        for count in path.components.indices {
            if let ancestor = try? RemotePath(components: Array(path.components.prefix(count + 1))) {
                stack.append(BrowseLocation(connection: connection, path: ancestor))
            }
        }
        open(isCompact ? .files : .location(connection.id), \.filePath, stack)
    }

    /// Shows a page inside a section. On iPad and Mac a section's stack is
    /// created when the section is chosen; one that is created with pages
    /// already in it stays blank, so they are added once it exists.
    private func open(_ new: AppSection, _ path: ReferenceWritableKeyPath<Navigator, NavigationPath>, _ stack: NavigationPath) {
        if isCompact || section == new {
            section = new
            self[keyPath: path] = stack
            return
        }
        self[keyPath: path] = NavigationPath()
        section = new
        guard !stack.isEmpty else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            if section == new, self[keyPath: path].isEmpty { self[keyPath: path] = stack }
        }
    }

    func showBackup(_ id: String) {
        var stack = NavigationPath()
        stack.append(BackupRoute.detail(id))
        open(.backups, \.backupPath, stack)
    }

    /// `filesbackups://files|transfers|backups|restore|protection|backup/<id>|new-backup`
    func open(_ url: URL) -> Bool {
        guard url.scheme == "filesbackups" else { return false }
        switch url.host {
        case "files": select(.files)
        case "transfers": select(.transfers)
        case "backups": select(.backups)
        case "restore": select(.restore)
        case "protection": select(.protection)
        case "settings": select(.settings)
        case "backup":
            let id = url.pathComponents.dropFirst().first ?? ""
            id.isEmpty ? select(.backups) : showBackup(id)
        case "new-backup":
            select(.backups)
            creatingBackup = true
        default: return false
        }
        return true
    }
}

extension AppSection {
    init(_ tab: AppTab) {
        switch tab {
        case .files: self = .files
        case .transfers: self = .transfers
        case .backups: self = .backups
        case .settings: self = .settings
        }
    }
}

extension AppModel {
    // MARK: Places

    /// Saved connections with each real place listed once. The same server
    /// saved twice (paired here and shared from another device) is one place.
    var places: [ConnectionProfile] {
        var seen: [String: ConnectionProfile] = [:]
        for connection in connections {
            guard let key = Self.placeKey(connection) else { continue }
            if let other = seen[key], preferred(other, connection).id == other.id { continue }
            seen[key] = connection
        }
        return connections.filter { connection in
            guard let key = Self.placeKey(connection) else { return true }
            return seen[key]?.id == connection.id
        }
    }

    /// Connections hidden because another one leads to the same place.
    var duplicatePlaces: [ConnectionProfile] {
        let shown = Set(places.map(\.id))
        return connections.filter { !shown.contains($0.id) }
    }

    private func preferred(_ a: ConnectionProfile, _ b: ConnectionProfile) -> ConnectionProfile {
        let paired = AppModel.defaults.string(forKey: Self.piMarker)
        if a.id.uuidString == paired { return a }
        if b.id.uuidString == paired { return b }
        return a.createdAt >= b.createdAt ? a : b
    }

    /// nil for folders chosen on this device, which cannot be compared.
    nonisolated static func placeKey(_ connection: ConnectionProfile) -> String? {
        let root = connection.rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        switch connection.kind {
        case .localFolder: return nil
        case .homeServices:
            guard let url = URLComponents(string: connection.baseURL), let host = url.host?.lowercased() else { return nil }
            return "hs|\(host)|\(url.port ?? 443)|\(root)"
        case .webDAV: return "dav|\(connection.baseURL.lowercased())|\(connection.username)|\(root)"
        case .smb: return "smb|\(connection.host.lowercased())|\(connection.port ?? 445)|\(connection.share.lowercased())|\(connection.username)|\(root)"
        case .sftp: return "sftp|\(connection.host.lowercased())|\(connection.port ?? 22)|\(connection.username)|\(root)"
        }
    }

    func connection(_ id: UUID) -> ConnectionProfile? { connections.first { $0.id == id } }

    // MARK: Favorites and recents

    func isFavorite(_ connection: ConnectionProfile, _ path: RemotePath) -> Bool {
        favorites.contains { $0.matches(connection, path) }
    }

    func toggleFavorite(_ connection: ConnectionProfile, _ path: RemotePath) {
        if let index = favorites.firstIndex(where: { $0.matches(connection, path) }) {
            favorites.remove(at: index)
        } else {
            favorites.append(SavedPlace(connectionID: connection.id, path: path, isFolder: true, date: Date()))
        }
    }

    func noteOpened(_ connection: ConnectionProfile, _ path: RemotePath, isFolder: Bool) {
        guard !path.isRoot else { return }
        recents = Array(([SavedPlace(connectionID: connection.id, path: path, isFolder: isFolder, date: Date())]
            + recents.filter { !$0.matches(connection, path) }).prefix(20))
    }

    /// Saved places whose location still exists.
    func available(_ saved: [SavedPlace]) -> [SavedPlace] { saved.filter { connection($0.connectionID) != nil } }

    static func loadPlaces(_ key: String) -> [SavedPlace] {
        defaults.data(forKey: testScoped(key)).flatMap { try? JSONDecoder().decode([SavedPlace].self, from: $0) } ?? []
    }

    static func savePlaces(_ places: [SavedPlace], _ key: String) {
        if let data = try? JSONEncoder().encode(places) { defaults.set(data, forKey: testScoped(key)) }
    }
}

// MARK: Root

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var navigator = Navigator.initial()
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    /// `-FBInitialTab backups` opens a screen (screenshots, support).
    /// `-FBPairInvitation <link>` opens the pairing sheet (device setup and tests).
    @State private var pairing: PairingLink? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-FBPairInvitation"), index + 1 < arguments.count,
              let url = URL(string: arguments[index + 1]) else { return nil }
        return (AppModel.pairingInvitation(from: url) ?? (url.scheme == "homeservices" ? url.absoluteString : nil)).map(PairingLink.init(invitation:))
    }()

    var body: some View {
        Group {
            #if os(iOS)
            if sizeClass == .compact { CompactRoot() } else { WideRoot() }
            #else
            WideRoot()
            #endif
        }
        .environment(navigator)
        #if os(iOS)
        .onChange(of: sizeClass, initial: true) { _, new in navigator.isCompact = new == .compact }
        #endif
        .onOpenURL { url in
            if let invitation = AppModel.pairingInvitation(from: url) {
                navigator.select(.files)
                pairing = PairingLink(invitation: invitation)
                return
            }
            _ = navigator.open(url)
        }
        .sheet(item: $pairing) { link in PairFromLinkView(invitation: link.invitation) }
        .alert("Files & Backups", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
        #if os(macOS)
        .focusedSceneValue(\.navigator, navigator)
        #endif
    }
}

extension Navigator {
    static func initial() -> Navigator {
        let navigator = Navigator()
        let arguments = ProcessInfo.processInfo.arguments
        #if os(iOS)
        navigator.isCompact = UIDevice.current.userInterfaceIdiom == .phone
        #endif
        if let index = arguments.firstIndex(of: "-FBInitialTab"), index + 1 < arguments.count,
           let url = URL(string: "filesbackups://" + arguments[index + 1]) { _ = navigator.open(url) }
        return navigator
    }
}

struct PairingLink: Identifiable {
    let id = UUID()
    let invitation: String
}

#if os(iOS)
private struct CompactRoot: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator

    var body: some View {
        @Bindable var navigator = navigator
        TabView(selection: $navigator.tab) {
            NavigationStack(path: $navigator.filePath) { FilesHome().fileDestinations() }
                .tabItem { Label("Files", systemImage: "folder") }
                .tag(AppTab.files)
            NavigationStack { TransfersView() }
                .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
                .badge(model.activeTransferCount)
                .tag(AppTab.transfers)
            NavigationStack(path: $navigator.backupPath) { BackupsView().backupDestinations() }
                .tabItem { Label("Backups", systemImage: "clock.arrow.circlepath") }
                .tag(AppTab.backups)
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
    }
}
#endif

private struct WideRoot: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var columns = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            Sidebar()
                #if os(macOS)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
                #else
                .navigationSplitViewColumnWidth(min: 260, ideal: typeSize.isAccessibilitySize ? 420 : 290, max: 460)
                #endif
        } detail: {
            detail
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 480)
        #endif
    }

    @ViewBuilder
    private var detail: some View {
        @Bindable var navigator = navigator
        switch navigator.section {
        case .files:
            NavigationStack(path: $navigator.filePath) { FilesHome().fileDestinations() }
        case .location(let id):
            locationStack(id, .root, path: $navigator.filePath)
        case .favorite(let place):
            locationStack(place.connectionID, place.path, path: $navigator.filePath)
        case .transfers:
            NavigationStack { TransfersView() }
        case .backups:
            NavigationStack(path: $navigator.backupPath) { BackupsView().backupDestinations() }
        case .restore:
            NavigationStack(path: $navigator.backupPath) { RestoreHome().backupDestinations() }.id("restore")
        case .protection:
            NavigationStack(path: $navigator.backupPath) { ProtectionView().backupDestinations() }.id("protection")
        case .settings:
            NavigationStack { SettingsView() }
        }
    }

    @ViewBuilder
    private func locationStack(_ id: UUID, _ root: RemotePath, path: Binding<NavigationPath>) -> some View {
        if let connection = model.connection(id) {
            NavigationStack(path: path) { BrowserView(connection: connection, path: root).fileDestinations() }
                .id("\(id)\(root.string)")
        } else {
            ContentUnavailableView("This location was removed", systemImage: "externaldrive.badge.xmark", description: Text("Choose another location in the sidebar."))
        }
    }
}

private struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    @State private var actions = LocationActions()

    var body: some View {
        List(selection: Binding(get: { Optional(navigator.section) }, set: { if let new = $0 { navigator.select(new) } })) {
            Section("Files") {
                row("All Locations", "square.grid.2x2", .files, id: "Files")
                ForEach(model.places) { connection in
                    Label {
                        Text(connection.name)
                    } icon: {
                        Image(systemName: ConnectionRow.icon(for: connection.kind))
                    }
                    .badge(model.summaries[connection.id]?.problem == nil ? nil : Text(Image(systemName: Health.attention.symbol)))
                    .tag(AppSection.location(connection.id))
                    .accessibilityIdentifier("sidebar-location-\(connection.name)")
                    .contextMenu { LocationMenu(connection: connection, actions: actions) }
                }
            }
            let favorites = model.available(model.favorites)
            if !favorites.isEmpty {
                Section("Favorites") {
                    ForEach(favorites) { place in
                        Label(place.path.name, systemImage: "star")
                            .tag(AppSection.favorite(place))
                            .contextMenu {
                                Button("Remove from Favorites", systemImage: "star.slash") {
                                    if let connection = model.connection(place.connectionID) { model.toggleFavorite(connection, place.path) }
                                }
                            }
                    }
                    .onMove { model.favorites.move(fromOffsets: $0, toOffset: $1) }
                }
            }
            Section("Activity") {
                row("Transfers", "arrow.up.arrow.down", .transfers, badge: model.activeTransferCount)
            }
            Section("Backups") {
                row("Backups", "clock.arrow.circlepath", .backups)
                row("Restore Files", "arrow.counterclockwise.circle", .restore)
                row("Storage & Protection", "externaldrive.badge.checkmark", .protection)
            }
            Section {
                row("Settings", "gearshape", .settings)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Files & Backups")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Location", systemImage: "plus") { actions.sheet = .add }
                    .accessibilityIdentifier("addStorage")
            }
        }
        .locationActions(actions)
    }

    private func row(_ title: String, _ symbol: String, _ section: AppSection, id: String? = nil, badge: Int = 0) -> some View {
        // The tag goes outside the badge: the other way around the list does
        // not see it, and tapping the row does nothing.
        Label(title, systemImage: symbol)
            .badge(badge)
            #if os(macOS)
            // Choosing the current section again leads back to its first page.
            // On iPad this gesture would take the tap that selects the row.
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { if navigator.section == section { navigator.select(section) } })
            #endif
            .tag(section)
            .accessibilityIdentifier("tab-\(id ?? title)")
    }
}

extension View {
    func fileDestinations() -> some View {
        navigationDestination(for: BrowseLocation.self) { BrowserView(connection: $0.connection, path: $0.path) }
            .navigationDestination(for: FileLocation.self) { FileDetailView(connection: $0.connection, item: $0.item) }
    }

    func backupDestinations() -> some View {
        navigationDestination(for: BackupRoute.self) { route in
            switch route {
            case .detail(let id): BackupDetailView(id: id)
            case .restore: RestoreHome()
            case .restoreFrom(let id): RestoreVersions(id: id)
            case .browse(let location): RestoreBrowser(location: location).id(location)
            case .protection: ProtectionView()
            case .older(let id): OlderBackupsDestination(id: id)
            }
        }
    }
}

private struct OlderBackupsDestination: View {
    @Environment(AppModel.self) private var model
    let id: UUID
    var body: some View {
        if let connection = model.connection(id) { OldBackupsView(connection: connection) }
    }
}

#if os(macOS)
struct NavigatorKey: FocusedValueKey { typealias Value = Navigator }
extension FocusedValues {
    var navigator: Navigator? {
        get { self[NavigatorKey.self] }
        set { self[NavigatorKey.self] = newValue }
    }
}

/// Go menu, and Settings where Mac users expect it.
struct NavigationCommands: Commands {
    @FocusedValue(\.navigator) private var navigator

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { navigator?.select(.settings) }.keyboardShortcut(",")
        }
        CommandMenu("Go") {
            Button("All Locations") { navigator?.select(.files) }.keyboardShortcut("1")
            Button("Transfers") { navigator?.select(.transfers) }.keyboardShortcut("2")
            Button("Backups") { navigator?.select(.backups) }.keyboardShortcut("3")
            Button("Restore Files") { navigator?.select(.restore) }.keyboardShortcut("4")
            Button("Storage & Protection") { navigator?.select(.protection) }.keyboardShortcut("5")
        }
    }
}
#endif
