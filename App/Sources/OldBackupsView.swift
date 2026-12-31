import FileCore
import SwiftUI

/// Every backup series on a Home Services location: what still runs, what
/// nothing writes any more, and owner-approved removal of the old ones.
struct OldBackupsView: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionProfile

    @State private var series: [BackupSeries] = []
    @State private var legacyGroups: [BackupProtectionGroup] = []
    @State private var supported = true
    @State private var loading = true
    @State private var error: String?
    @State private var removing: BackupSeries?
    @State private var message: String?

    private var old: [BackupSeries] { series.filter(\.isOld) }
    private var active: [BackupSeries] { series.filter { !$0.isOld } }

    var body: some View {
        List {
            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
            }
            if let message {
                Section { Label(message, systemImage: "checkmark.circle").foregroundStyle(.green) }
            }
            if supported {
                Section {
                    if old.isEmpty && !loading { Text("No old backups. Everything here is still being written.").foregroundStyle(.secondary) }
                    ForEach(old) { item in seriesRow(item, showRemove: true) }
                } header: {
                    Text("Old backups (nothing writes these)")
                } footer: {
                    Text("Removing deletes these snapshots from the location; your current backups are not affected. Space shared with newer snapshots stays in use, so the space freed can be less than the size shown.")
                }
                Section("Active backups") {
                    ForEach(active) { item in seriesRow(item, showRemove: false) }
                }
            } else {
                Section {
                    Text("This Pi runs an older Home Services. Update it to 0.5 to remove old backups from here. Until then they are listed read-only.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Backups on \(connection.name)") {
                    ForEach(legacyGroups, id: \.self) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.displayName).font(.headline)
                            Text("\(group.snapshotCount) snapshot\(group.snapshotCount == 1 ? "" : "s") · newest \(group.lastSuccess?.formatted(date: .abbreviated, time: .shortened) ?? "unknown")")
                                .font(.caption).foregroundStyle(.secondary)
                            if let reason = group.retiredReason { Text("Retired: \(reason)").font(.caption).foregroundStyle(.orange) }
                            if group.empty { Text("Empty: holds no files").font(.caption).foregroundStyle(.orange) }
                        }
                    }
                }
            }
        }
        .overlay { if loading && series.isEmpty && legacyGroups.isEmpty { ProgressView() } }
        .navigationTitle("Backups on \(connection.name)")
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog("Remove \(removing?.snapshotCount ?? 0) snapshot\(removing?.snapshotCount == 1 ? "" : "s")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { item in
            Button("Remove Old Backup", role: .destructive) { Task { await remove(item) } }
        } message: { item in
            Text("“\(item.displayName)” in the \(item.repositoryName): \(dateRange(item)). \(item.removalReason.capitalizedFirst). This cannot be undone.\(item.writer == "files-backups-companion" ? " Your Mac removes it after its next backup." : "")")
        }
    }

    @ViewBuilder
    private func seriesRow(_ item: BackupSeries, showRemove: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.displayName).font(.headline)
                Spacer()
                if let pending = item.pending {
                    Text(pending.kind == "writer_request" ? "Waiting for the Mac" : "Removing (\(pending.state))").font(.caption).foregroundStyle(.orange)
                } else if showRemove, item.removable {
                    Button("Remove…", role: .destructive) { removing = item }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("remove-\(item.id)")
                }
            }
            Text("\(item.repositoryName) · \(item.snapshotCount) snapshot\(item.snapshotCount == 1 ? "" : "s") · \(dateRange(item))")
                .font(.caption).foregroundStyle(.secondary)
            if let bytes = item.newestBytes, let files = item.newestFiles {
                Text("Newest holds \(files.formatted()) files, \(Format.bytes(bytes))").font(.caption).foregroundStyle(.secondary)
            }
            if let reason = item.retiredReason {
                Label("Retired: \(reason)", systemImage: "archivebox").font(.caption).foregroundStyle(.orange)
            } else if item.isEmpty {
                Label("Empty: it holds no files and protects nothing", systemImage: "tray").font(.caption).foregroundStyle(.orange)
            }
            if showRemove, !item.removable, item.pending == nil {
                Text(item.removalReason.capitalizedFirst).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func dateRange(_ item: BackupSeries) -> String {
        let format = { (date: Date?) in date?.formatted(date: .abbreviated, time: .omitted) ?? "?" }
        return item.snapshotCount == 1 ? format(item.newest) : "\(format(item.oldest)) – \(format(item.newest))"
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let provider = try await connectedHomeServices(model, connection)
            if provider.supportsSeriesRemoval {
                supported = true
                series = try await provider.backupSeries()
            } else {
                supported = false
                legacyGroups = try await provider.protection()
            }
            error = nil
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func remove(_ item: BackupSeries) async {
        do {
            let provider = try await connectedHomeServices(model, connection)
            let pending = try await provider.requestRemoval(of: item)
            message = pending.kind == "writer_request"
                ? "Approved. Your Mac removes “\(item.displayName)” after its next backup."
                : "Removing “\(item.displayName)”. The Pi prunes the repository in the background; this can take a while."
            error = nil
            await load()
        } catch FileCoreError.permissionDenied {
            error = "This connection is not allowed to remove backups. In Home Services Status on your Mac, generate a new Files & Backups connection code with “Approve removal of old backups” on, then scan it here."
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        removing = nil
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
