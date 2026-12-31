import FileCore
import HomeServicesConnection
import SwiftUI

struct FilesPiConnection: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        PiConnectionHost(preset: AppModel.piPreset, keychainService: AppModel.piKeychainService) { credential in
            try model.applyPiCredential(credential)
        }
    }
}

extension AppModel {
    static let piPreset = "files-backups"

    /// True in isolated UI-test state; such runs keep their own settings keys.
    static let isUITestState: Bool = {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("-FBUITestIsolatedState") || arguments.contains("-FBUITestState")
    }()

    static func testScoped(_ key: String) -> String { isUITestState ? key + ".uitest" : key }
    /// Isolated UI-test state keeps its own Pi credential so a test never
    /// replaces the owner's saved pairing.
    static let piKeychainService = "com.zacharysturman.filesbackups.pi" + (isUITestState ? ".uitest" : "")
    static let piMarker = AppModel.testScoped("piConnection.profile.v1")
    static let piUploadFolderKey = AppModel.testScoped("piConnection.uploadFolder.v1")

    func initialFolder(for connection: ConnectionProfile) -> RemotePath {
        guard AppModel.defaults.string(forKey: Self.piMarker) == connection.id.uuidString,
              let folder = AppModel.defaults.string(forKey: Self.piUploadFolderKey) else { return .root }
        return (try? RemotePath(folder)) ?? .root
    }

    /// Saves a paired Pi as a Home Services location, or removes the one this
    /// app created when the pairing is disconnected or forgotten.
    func applyPiCredential(_ credential: PairedCredential?) throws {
        if let credential {
            let id = AppModel.defaults.string(forKey: Self.piMarker).flatMap(UUID.init(uuidString:)) ?? UUID()
            AppModel.defaults.set(id.uuidString, forKey: Self.piMarker)
            var profile = connections.first { $0.id == id }
                ?? ConnectionProfile(id: id, kind: .homeServices, name: credential.connection.token.name)
            profile.baseURL = credential.base_url
            // Never use the default upload folder as a provider root/ACL.
            profile.rootPath = ""
            let savedSecret = try credentials.secret(for: id)
            if connections.first(where: { $0.id == id }) != profile || savedSecret != credential.token {
                try save(profile, secret: credential.token)
            }
            AppModel.defaults.set(credential.connection.preferences["upload_folder"], forKey: Self.piUploadFolderKey)
        } else if let raw = AppModel.defaults.string(forKey: Self.piMarker), let id = UUID(uuidString: raw) {
            if let profile = connections.first(where: { $0.id == id }) { try remove(profile) }
            AppModel.defaults.removeObject(forKey: Self.piMarker)
            AppModel.defaults.removeObject(forKey: Self.piUploadFolderKey)
        }
    }

    /// `filesbackups://pair#<invitation>` (from Home Services Status' Open in
    /// Files & Backups) carries the same one-use invitation as the QR code.
    static func pairingInvitation(from url: URL) -> String? {
        guard url.scheme == "filesbackups", url.host == "pair", let fragment = url.fragment, !fragment.isEmpty else { return nil }
        return "homeservices://pair#" + fragment
    }
}

/// Confirms and completes a pairing that arrived as a link.
struct PairFromLinkView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let invitation: String
    @State private var client: PairingClient?
    @State private var preview: PairingPreview?
    @State private var busy = true
    @State private var error: String?
    @State private var connected = false

    var body: some View {
        NavigationStack {
            Form {
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                }
                if let preview {
                    Section("Connect to") {
                        LabeledContent("Server", value: preview.base_url)
                        LabeledContent("Connection", value: preview.name)
                        LabeledContent("Access", value: "\(preview.scopes.count) permissions")
                    }
                    Section {
                        if connected {
                            Label("Connected. Your Pi is now in Locations.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                                .accessibilityIdentifier("pairConnected")
                        } else {
                            Button { Task { await connect() } } label: {
                                HStack { Text("Connect"); if busy { Spacer(); ProgressView() } }
                            }
                            .disabled(busy)
                            .accessibilityIdentifier("pairConnect")
                        }
                    } footer: {
                        Text("This device gets its own revocable access. Change permissions or disconnect in Home Services Status on your Mac.")
                    }
                } else if busy {
                    Section { HStack { ProgressView(); Text("Checking the invitation…") } }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Connect Your Pi")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(connected ? "Done" : "Cancel") { dismiss() } } }
            .task { await load() }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 320)
        #endif
    }

    private var deviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #else
        UIDevice.current.name
        #endif
    }

    private func load() async {
        defer { busy = false }
        do {
            let client = try PairingClient(expectedPreset: AppModel.piPreset, keychainService: AppModel.piKeychainService)
            self.client = client
            preview = try await client.preview(invitation)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func connect() async {
        guard let client else { return }
        busy = true
        defer { busy = false }
        do {
            try await client.connect(invitation, deviceName: deviceName)
            try model.applyPiCredential(client.credential)
            connected = true
            error = nil
            await model.refreshSummaries()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
