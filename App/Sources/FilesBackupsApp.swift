import FileCore
import SwiftUI

@main
struct FilesBackupsApp: App {
    @State private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if os(macOS)
        // One main window: always open it fresh. Restoring a saved state from a
        // session that ended without windows would otherwise launch with none.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        #endif
        // UI tests run against isolated state with in-memory credentials.
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-FBUITestState"), index + 1 < arguments.count {
            // Named test state that survives relaunch (interruption tests);
            // its Keychain items live under a separate test service.
            let name = arguments[index + 1].filter { $0.isLetter || $0.isNumber || $0 == "-" }
            let support = FileManager.default.temporaryDirectory.appendingPathComponent("FilesBackupsUITest-\(name)")
            _model = State(initialValue: AppModel(appSupport: support, credentials: KeychainCredentialStore(service: "com.zacharysturman.filesbackups.uitest.\(name)"),
                                                  locationSync: FilesBackupsApp.uiTestLocationSync(arguments)))
        } else if arguments.contains("-FBUITestIsolatedState") {
            TestLeftovers.remove(in: FileManager.default.temporaryDirectory)
            let support = FileManager.default.temporaryDirectory.appendingPathComponent("FilesBackupsUITest-\(UUID().uuidString)")
            _model = State(initialValue: AppModel(appSupport: support, credentials: InMemoryCredentialStore(), locationSync: FilesBackupsApp.uiTestLocationSync(arguments)))
        } else {
            _model = State(initialValue: AppModel())
        }
    }

    /// UI tests use an in-memory sync store, or with `-FBUITestSyncService NAME`
    /// real iCloud Keychain sync under a separate test service (cross-device
    /// tests never touch the owner's shared locations).
    static func uiTestLocationSync(_ arguments: [String]) -> any LocationSyncStore {
        guard let index = arguments.firstIndex(of: "-FBUITestSyncService"), index + 1 < arguments.count else { return InMemoryLocationSync() }
        let name = arguments[index + 1].filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return ICloudKeychainLocationSync(service: "com.zacharysturman.filesbackups.synced-location.uitest.\(name)")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .homePageExport(model.homePageSummary)
                .task { await model.keepRetryingLostConnections() }
                #if os(macOS)
                .task {
                    while !Task.isCancelled {
                        await model.refreshHomePageBackupSummary()
                        try? await Task.sleep(for: .seconds(60))
                    }
                }
                #endif
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: model.didEnterBackground()
            case .active:
                model.didBecomeActive()
                #if os(iOS)
                model.phoneBackup.backUpIfDue()
                #endif
            default: break
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    /// `-FBInitialTab backups` opens a specific tab (screenshots, support).
    /// `-FBPairInvitation <link>` opens the pairing sheet (device setup and tests).
    @State private var pairing: PairingLink? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-FBPairInvitation"), index + 1 < arguments.count,
              let url = URL(string: arguments[index + 1]) else { return nil }
        return (AppModel.pairingInvitation(from: url) ?? (url.scheme == "homeservices" ? url.absoluteString : nil)).map(PairingLink.init(invitation:))
    }()
    @State private var tab: String = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-FBInitialTab"), index + 1 < arguments.count else { return "files" }
        return arguments[index + 1]
    }()

    var body: some View {
        @Bindable var model = model
        TabView(selection: $tab) {
            FilesTab()
                .tabItem { Label("Locations", systemImage: "externaldrive") }
                .tag("files")
            TransfersView()
                .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
                .badge(model.jobs.filter { [.queued, .transferring, .verifying, .paused].contains($0.state) }.count)
                .tag("transfers")
            BackupsView()
                .tabItem { Label("Backups", systemImage: "clock.arrow.circlepath") }
                .tag("backups")
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag("settings")
        }
        .onOpenURL { url in
            if let invitation = AppModel.pairingInvitation(from: url) {
                tab = "files"
                pairing = PairingLink(invitation: invitation)
                return
            }
            guard url.scheme == "filesbackups", let host = url.host, ["files", "transfers", "backups"].contains(host) else { return }
            tab = host
        }
        .sheet(item: $pairing) { link in PairFromLinkView(invitation: link.invitation) }
        .alert("Files & Backups", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
    }
}

struct PairingLink: Identifiable {
    let id = UUID()
    let invitation: String
}
