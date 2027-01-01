import FileCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    #if os(macOS)
    @State private var choosingDownloadFolder = false
    @State private var downloadFolderRevision = 0
    #endif

    private var shareable: [ConnectionProfile] { model.places.filter { ICloudKeychainLocationSync.syncable($0) } }

    var body: some View {
        Form {
            Section {
                NavigationLink { FilesPiConnection() } label: { Label("Connect a Home Server", systemImage: "qrcode.viewfinder") }
                NavigationLink { SavedLocationsView() } label: {
                    LabeledContent { Text("\(model.connections.count)") } label: { Label("Saved Locations", systemImage: "externaldrive") }
                }
            } header: {
                Text("Locations")
            }
            if !shareable.isEmpty || model.lastSyncError != nil {
                Section {
                    ForEach(shareable) { connection in
                        Toggle(connection.name, isOn: Binding(get: { connection.syncsWithICloud }, set: { model.setICloudSync($0, for: connection) }))
                            .accessibilityIdentifier("share-\(connection.name)")
                    }
                    if let problem = model.lastSyncError {
                        Label(problem, systemImage: "exclamationmark.icloud").foregroundStyle(.orange)
                            .accessibilityIdentifier("syncProblem")
                    }
                } header: {
                    Text("Use on My Other Devices")
                } footer: {
                    Text("These locations and their passwords appear on your other devices through iCloud Keychain, which only you can read.")
                }
            }
            #if os(macOS)
            Section("Downloads") {
                LabeledContent("Save downloads to", value: model.downloadDestination.displayName)
                HStack {
                    Button("Choose Folder…") { choosingDownloadFolder = true }
                    if AppModel.defaults.data(forKey: AppModel.downloadFolderKey) != nil {
                        Button("Use the Downloads Folder") { AppModel.defaults.removeObject(forKey: AppModel.downloadFolderKey); downloadFolderRevision += 1 }
                    }
                }
            }
            .id(downloadFolderRevision)
            #endif
            Section {
                NavigationLink { ConnectedAppsPage() } label: { Label("Connected Apps", systemImage: "app.connected.to.app.below.fill") }
                NavigationLink { AdvancedSettings() } label: { Label("Advanced", systemImage: "gearshape.2") }
                    .accessibilityIdentifier("advancedSettings")
            }
            Section("About") {
                LabeledContent("Version", value: AppLinks.version)
                Link("Help and Support", destination: AppLinks.support)
                Link("Privacy Policy", destination: AppLinks.privacy)
                Link("Source Code", destination: AppLinks.source)
                NavigationLink("Open-Source Licenses") { LicensesView() }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        #if os(macOS)
        .fileImporter(isPresented: $choosingDownloadFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let bookmark = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
                AppModel.defaults.set(bookmark, forKey: AppModel.downloadFolderKey)
                downloadFolderRevision += 1
            }
        }
        #endif
    }
}

/// How transfers behave. The defaults suit almost everyone.
struct AdvancedSettings: View {
    @Environment(AppModel.self) private var model
    @State private var stagingUsed: Int64 = 0

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Read uploads back to check them", isOn: $model.verifyByReadBack)
            } footer: {
                Text("Each uploaded file is read back and compared (SHA-256) before it appears. Without this, only its size is checked. Reading back doubles the traffic.")
            }
            Section {
                Picker("Space for waiting uploads", selection: $model.stagingQuotaGB) {
                    ForEach([2, 5, 10, 20, 50], id: \.self) { Text("\($0) GB").tag($0) }
                }
                LabeledContent("In use", value: Format.bytes(stagingUsed))
            } footer: {
                Text("Files are copied here until they are uploaded, so an upload survives closing the app or losing the connection.")
            }
            Section {
                Button("Check for Locations from My Other Devices") { model.mergeSyncedLocations() }
            }
            #if os(macOS)
            Section("Backup Helper") {
                let helper = model.backups.helper
                LabeledContent("State", value: helper.isRunning ? "Running" : (helper.isInstalled ? "Not running" : "Not installed"))
                if let tick = helper.agent?.lastTickAt { LabeledContent("Last check-in", value: When.past(tick)) }
                LabeledContent("This app may control backups", value: helper.isAllowed ? "Yes" : "No")
                if !helper.isAllowed, helper.acceptsRequests { Button("Allow…") { _ = helper.requestAccess() } }
                Link("About the backup helper", destination: AppLinks.companion)
            }
            #endif
            Section("How Each Kind of Location Works") {
                Text("Home Services checks every upload on the server and keeps deleted files in a 7-day Trash. Shared drives (SMB), SFTP and WebDAV have no Trash, so deleting there is final. WebDAV starts an interrupted file again from the beginning. Saved versions need Home Services or the Mac backup helper.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Advanced")
        .task { stagingUsed = model.stagingUsedBytes }
    }
}

/// Every saved connection with its exact address, including ones hidden in
/// Files because they lead to the same place.
struct SavedLocationsView: View {
    @Environment(AppModel.self) private var model
    @State private var actions = LocationActions()

    var body: some View {
        List {
            section(nil, model.places)
            if !model.duplicatePlaces.isEmpty {
                section("Same place, saved twice", model.duplicatePlaces)
                Text("These lead to a location already listed above, so Files shows each place once. You can remove them.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Saved Locations")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Button("Add Location", systemImage: "plus") { actions.sheet = .add } }
        }
        .locationActions(actions)
    }

    private func section(_ title: String?, _ connections: [ConnectionProfile]) -> some View {
        Section(title ?? "") {
            ForEach(connections) { connection in
                HStack {
                    RowLabel(symbol: ConnectionRow.icon(for: connection.kind), title: connection.name) {
                        Text("\(connection.kind.displayName) · \(connection.networkRoute.displayName)").font(.subheadline).foregroundStyle(.secondary)
                        Text(connection.summary).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Menu { LocationMenu(connection: connection, actions: actions) } label: { Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
                        .menuIndicator(.hidden)
                        .fixedSize()
                }
                .swipeActions { Button("Remove", role: .destructive) { actions.removing = connection } }
            }
        }
    }
}

private struct ConnectedAppsPage: View {
    var body: some View {
        Form { HomePageExportSettings() }
            .formStyle(.grouped)
            .navigationTitle("Connected Apps")
    }
}

enum AppLinks {
    static let support = URL(string: "https://zacharysturman.com/projects/files-backups")!
    static let privacy = URL(string: "https://zacharysturman.com/files-backups/privacy")!
    static let source = URL(string: "https://github.com/ZSturman/Files-and-Backups-Public")!
    static let companion = URL(string: "https://github.com/ZSturman/Files-and-Backups-Public/blob/main/docs/MAC_COMPANION.md")!
    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
}

/// Bundled third-party notices, including the LGPL source offer for
/// AMSMB2/libsmb2 (generated by scripts/update-licenses.sh).
struct LicensesView: View {
    private let text: String = {
        guard let url = Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "Licenses unavailable." }
        return text
    }()

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("Licenses")
    }
}
