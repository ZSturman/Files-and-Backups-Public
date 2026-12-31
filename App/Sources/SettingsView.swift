import FileCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var stagingUsed: Int64 = 0
    @State private var choosingDownloadFolder = false
    @State private var downloadFolderRevision = 0

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                HomePageExportSettings()
                Section {
                    Toggle("Verify uploads by reading them back", isOn: $model.verifyByReadBack)
                } footer: {
                    Text("Reads each uploaded file back and compares SHA-256 before publishing it. Without this, only the size is checked. Read-back doubles traffic over slow links.")
                }
                Section {
                    Picker("Transfer storage limit", selection: $model.stagingQuotaGB) {
                        ForEach([2, 5, 10, 20, 50], id: \.self) { Text("\($0) GB").tag($0) }
                    }
                    LabeledContent("In use", value: Format.bytes(stagingUsed))
                } footer: {
                    Text("Imported files are copied here until their upload finishes, so queued uploads survive closing the app or going offline.")
                }
                Section("Connections") {
                    NavigationLink("Pi Connection · Scan or Paste") { FilesPiConnection() }
                    LabeledContent("Saved locations", value: "\(model.connections.count)")
                    Text("Passwords and tokens are stored separately per location in this device’s Keychain.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    ForEach(model.connections.filter { ICloudKeychainLocationSync.syncable($0) }) { connection in
                        Toggle(connection.name, isOn: Binding(get: { connection.syncsWithICloud }, set: { model.setICloudSync($0, for: connection) }))
                            .accessibilityIdentifier("share-\(connection.name)")
                    }
                    if let problem = model.lastSyncError {
                        Label(problem, systemImage: "exclamationmark.icloud").font(.footnote).foregroundStyle(.orange)
                            .accessibilityIdentifier("syncProblem")
                    }
                    Button("Check for Locations from My Other Devices") { model.mergeSyncedLocations() }
                } header: {
                    Text("Use on My Other Devices")
                } footer: {
                    Text("Shared locations, with their passwords or Pi access, appear on your iPhone, iPad and Mac signed in to the same Apple Account with iCloud Keychain on. They are end-to-end encrypted by iCloud Keychain. Devices share one Pi access, so Disconnect in Home Services Status ends it everywhere. Folders on a Mac stay on that Mac.")
                }
                #if os(macOS)
                Section("Downloads") {
                    LabeledContent("Save downloads to", value: model.downloadDestination.displayName)
                    Button("Choose Folder…") { choosingDownloadFolder = true }
                    if AppModel.defaults.data(forKey: AppModel.downloadFolderKey) != nil {
                        Button("Use the Downloads Folder") { AppModel.defaults.removeObject(forKey: AppModel.downloadFolderKey); downloadFolderRevision += 1 }
                    }
                }
                .id(downloadFolderRevision)
                #endif
                Section("About") {
                    LabeledContent("Version", value: AppLinks.version)
                    Link("Help and Support", destination: AppLinks.support)
                    Link("Privacy Policy", destination: AppLinks.privacy)
                    Link("Source Code", destination: AppLinks.source)
                    NavigationLink("Open-Source Licenses") { LicensesView() }
                }
                Section("Limitations") {
                    Text("• \(TransfersView.backgroundNote) WebDAV restarts an interrupted file.\n• SMB, SFTP, and WebDAV have no restorable Trash; deletes are permanent.\n• Home Services uploads verify SHA-256 on the server; deletes go to its 7-day managed Trash.")
                        .font(.footnote)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            .task { stagingUsed = model.stagingUsedBytes }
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
