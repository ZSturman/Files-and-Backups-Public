import BackupCore
import FileCore
import SwiftUI

/// Which files would survive a broken drive, and which would not.
struct ProtectionView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    @State private var storage: ConnectionProfile?
    #if os(macOS)
    @State private var adding: NewBackupRequest?
    struct NewBackupRequest: Identifiable { let id = UUID(); var folders: [String] }
    #endif

    private var center: BackupCenter { model.backups }

    /// Data that exists only on a server's drive, as far as this app knows.
    struct SingleCopy: Identifiable {
        var connection: ConnectionProfile
        var name: String
        var bytes: Int64
        var detail: String
        var id: String { connection.id.uuidString + name }
    }

    private var singleCopies: [SingleCopy] {
        model.places.filter { $0.kind != .localFolder }.flatMap { connection -> [SingleCopy] in
            guard let usage = model.summaries[connection.id]?.usage else { return [] }
            return usage.categories.compactMap { category in
                guard let used = category.usedBytes, used >= 1_000_000 else { return nil }
                switch category.id {
                case "files": return SingleCopy(connection: connection, name: "Files you uploaded", bytes: used, detail: "Everything in Files on \(connection.name)")
                case "other": return SingleCopy(connection: connection, name: "Other files on the drive", bytes: used, detail: "Folders that Files & Backups does not manage")
                default: return nil
                }
            }
        }
    }

    private var unprotected: [String] {
        #if os(macOS)
        center.helper.acceptsRequests ? NewBackupView.suggestions(center.helper.jobs) : []
        #else
        []
        #endif
    }

    private var phoneMissing: Bool {
        #if os(iOS)
        !model.phoneBackup.isConfigured
        #else
        false
        #endif
    }

    private var protected: [BackupItem] { center.items.filter { $0.copy.isIndependent && $0.lastSuccess != nil && $0.enabled } }
    private var sameDrive: [BackupItem] { center.items.filter { $0.copy == .sameDrive && $0.enabled } }

    private var header: (Health, String, String) {
        let atRisk = singleCopies.reduce(Int64(0)) { $0 + $1.bytes }
        if atRisk > 0 {
            return (.attention, "\(Format.bytes(atRisk)) may exist in only one place",
                    "If that drive fails, those files are lost. Files & Backups doesn’t know of a second copy.")
        }
        if !unprotected.isEmpty || phoneMissing || !sameDrive.isEmpty {
            return (.attention, "Some files have no safe second copy", "See what is missing below.")
        }
        if protected.isEmpty { return (.unknown, "No second copies known yet", "Set up a backup, or wait for the first one to finish.") }
        return (.healthy, "Your backed-up files have a second copy", "Each copy is on a different drive or device from the originals.")
    }

    var body: some View {
        let header = header
        List {
            Section { StatusHeader(health: header.0, title: header.1, detail: header.2).accessibilityIdentifier("protectionOverview") }
            if !singleCopies.isEmpty {
                Section {
                    ForEach(singleCopies) { copy in
                        RowLabel(symbol: "externaldrive.trianglebadge.exclamationmark", title: copy.name, tint: .orange) {
                            Text("\(Format.bytes(copy.bytes)) only on \(copy.connection.name)").font(.subheadline)
                            Text(copy.detail).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Only One Known Copy")
                } footer: {
                    Text("A folder kept on a server is storage, not a backup. To be safe, keep the originals on another device, or copy the drive to a second one that is at least as large. If you already keep a copy elsewhere, you can ignore this.")
                }
            }
            if !sameDrive.isEmpty {
                Section("Copy Is on the Same Drive") { ForEach(sameDrive) { link($0) } }
            }
            #if os(macOS)
            if !unprotected.isEmpty {
                Section("On This Mac, Not Backed Up") {
                    ForEach(unprotected, id: \.self) { path in
                        HStack {
                            Label((path as NSString).lastPathComponent, systemImage: "folder")
                            Spacer()
                            Button("Back Up…") { adding = NewBackupRequest(folders: [path]) }
                                .accessibilityIdentifier("protect-\((path as NSString).lastPathComponent)")
                        }
                    }
                }
            }
            #else
            if phoneMissing {
                Section("Not Backed Up") {
                    Button { navigator.select(.backups); navigator.creatingBackup = true } label: { PhoneBackupRow() }.buttonStyle(.plain)
                }
            }
            #endif
            if !protected.isEmpty {
                Section("Has a Second Copy") { ForEach(protected) { link($0) } }
            }
            drives
            Section {
                DisclosureGroup("What makes a backup safe?") {
                    Text("Good: a copy on a different drive or device, made automatically, checked now and then. Better: a third copy kept somewhere else, in case of theft, fire or flood. Syncing and uploading are not backups by themselves, because a mistake or a broken drive can affect every copy.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Storage & Protection")
        .task(id: model.connections) { await model.refreshSummaries() }
        .task { await center.watch() }
        .refreshable { await model.refreshSummaries(); await center.refresh() }
        .sheet(item: $storage) { StorageView(connection: $0) }
        #if os(macOS)
        .sheet(item: $adding) { NewBackupView(preselected: $0.folders) }
        #endif
    }

    private func link(_ item: BackupItem) -> some View {
        NavigationLink(value: BackupRoute.detail(item.id)) {
            RowLabel(symbol: item.symbol, title: item.name) {
                Text("Original on \(item.device), copy on \(item.place)").font(.subheadline).foregroundStyle(.secondary)
                StatusText(health: item.health, text: item.status)
            }
        }
    }

    @ViewBuilder
    private var drives: some View {
        if !model.places.isEmpty {
            Section {
                ForEach(model.places) { connection in
                    Button { storage = connection } label: {
                        LocationCard(connection: connection, summary: model.summaries[connection.id])
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("drive-\(connection.name)")
                }
                ForEach(center.servers.filter { server in server.groups.contains { $0.retired || $0.empty } }) { server in
                    let count = server.groups.filter { $0.retired || $0.empty }.count
                    NavigationLink(value: BackupRoute.older(server.id)) {
                        Label("\(count) old backup\(count == 1 ? "" : "s") to review on \(server.connection.name)", systemImage: "archivebox")
                    }
                }
            } header: {
                Text("Space")
            } footer: {
                Text("Open a location to see what uses its space and to set limits.")
            }
        }
    }
}
