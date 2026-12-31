import FileCore
import SwiftUI

/// What uses a location's disk, including other apps' space, and the owner's
/// Files and Backups limits (Home Services 1.7+).
struct StorageView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let connection: ConnectionProfile

    @State private var usage: StorageUsage?
    @State private var supportsAllocations = false
    @State private var loading = true
    @State private var saving = false
    @State private var error: String?
    @State private var saved: String?
    @State private var limitFiles = false
    @State private var filesGB = 500.0
    @State private var limitBackups = false
    @State private var backupsGB = 1_000.0
    @State private var confirmingBackupLimit = false

    var body: some View {
        NavigationStack {
            Form {
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                }
                if let usage {
                    Section {
                        StorageBar(usage: usage).frame(height: 14)
                        LabeledContent("Used", value: Format.bytes(usage.usedBytes))
                        LabeledContent("Free", value: Format.bytes(usage.freeBytes))
                        LabeledContent("Disk size", value: Format.bytes(usage.totalBytes))
                    } header: {
                        Text("Disk")
                    } footer: {
                        if let measured = usage.measuredAt {
                            Text("Areas measured \(measured.formatted(date: .abbreviated, time: .shortened)); free space is live.")
                        }
                    }
                    if !usage.categories.isEmpty {
                        Section("What is using space") {
                            ForEach(usage.categories) { category in
                                CategoryRow(category: category)
                                ForEach(category.parts) { part in
                                    CategoryRow(category: part).padding(.leading, 24)
                                }
                            }
                        }
                    }
                    limitsSection(usage)
                } else if loading {
                    Section { HStack { ProgressView(); Text("Reading storage…").foregroundStyle(.secondary) } }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("\(connection.name) Storage")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await load() }
            .refreshable { await load() }
            .confirmationDialog("Lower the Backups limit?", isPresented: $confirmingBackupLimit, titleVisibility: .visible) {
                Button("Lower Limit and Remove Oldest Backups", role: .destructive) { Task { await save() } }
            } message: {
                Text("Backups use \(Format.bytes(usage?.backups?.usedBytes ?? 0)) now. After the next backup run the oldest snapshots are removed until backups fit in \(Format.bytes(Int64(backupsGB * 1e9))). The newest backup of every source is always kept. Removed snapshots cannot be recovered.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 600)
        #endif
    }

    @ViewBuilder
    private func limitsSection(_ usage: StorageUsage) -> some View {
        if supportsAllocations {
            Section {
                Toggle("Limit Files", isOn: $limitFiles)
                if limitFiles {
                    gigabytes("Files", $filesGB, used: usage.files?.usedBytes)
                }
                Toggle("Limit Backups", isOn: $limitBackups)
                if limitBackups {
                    gigabytes("Backups", $backupsGB, used: usage.backups?.usedBytes)
                }
                Button {
                    if limitBackups, Int64(backupsGB * 1e9) < (usage.backups?.usedBytes ?? 0) {
                        confirmingBackupLimit = true
                    } else {
                        Task { await save() }
                    }
                } label: {
                    HStack { Text("Save Limits"); if saving { Spacer(); ProgressView() } }
                }
                .disabled(saving)
                if let saved { Text(saved).font(.caption).foregroundStyle(.green) }
            } header: {
                Text("Space for Files & Backups")
            } footer: {
                Text("Files: when the limit is reached, new uploads are refused until you delete something (Trash empties after 7 days) or raise the limit. Backups: when a new backup would go over the limit, the oldest snapshots are removed first and the newest backup of each source is kept. Phone backups are copies of your photos and files, so they are never thinned out; if Backups is full they stop and ask for more space.\(usage.allocatableBytes.map { " Files and Backups together can use up to \(Format.bytes($0)) here." } ?? "")")
            }
        } else if connection.kind == .homeServices {
            Section("Space for Files & Backups") {
                Text("Setting separate Files and Backups limits needs Home Services 0.5 (contract 1.7) on the Pi. Until then, uploads may use any free space and backups follow their own retention.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func gigabytes(_ title: String, _ value: Binding<Double>, used: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(title) limit")
                Spacer()
                TextField("GB", value: value, format: .number.precision(.fractionLength(0)))
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 100)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                Text("GB").foregroundStyle(.secondary)
            }
            if let used {
                Text("\(Format.bytes(used)) used now").font(.caption).foregroundStyle(Int64(value.wrappedValue * 1e9) < used ? .orange : .secondary)
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let provider = try model.provider(for: connection)
            try await provider.connect()
            defer { Task { await provider.disconnect() } }
            if let homeServices = provider as? HomeServicesProvider {
                usage = try await homeServices.usage()
                supportsAllocations = homeServices.supportsAllocations
            } else {
                usage = try await provider.capacity().map(StorageUsage.init(capacity:))
                if usage == nil { error = "This location does not report its capacity." }
            }
            if let files = usage?.files?.limitBytes { limitFiles = true; filesGB = (Double(files) / 1e9).rounded() } else { limitFiles = false }
            if let backups = usage?.backups?.limitBytes { limitBackups = true; backupsGB = (Double(backups) / 1e9).rounded() } else { limitBackups = false }
            error = nil
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func save() async {
        saving = true
        saved = nil
        defer { saving = false }
        do {
            let provider = try await connectedHomeServices(model, connection)
            usage = try await provider.setAllocations(filesBytes: limitFiles ? Int64(filesGB * 1e9) : nil,
                                                      backupsBytes: limitBackups ? Int64(backupsGB * 1e9) : nil)
            saved = "Limits saved on \(connection.name)."
            error = nil
            await model.refreshSummary(connection)
        } catch FileCoreError.permissionDenied {
            error = "This connection is not allowed to change storage limits. In Home Services Status on your Mac (App Connections), generate a new Files & Backups connection code with “Set storage limits” on, then scan or paste it in Add a Location › Raspberry Pi."
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}

struct CategoryRow: View {
    let category: StorageUsage.Category

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(StorageBar.color(for: category)).frame(width: 10, height: 10).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(category.name)
                    Spacer()
                    Text(amount).foregroundStyle(.secondary)
                }
                if let owner = Self.ownerName(category.owner) {
                    Text(owner).font(.caption).foregroundStyle(category.belongsToFilesBackups ? Color.accentColor : .orange)
                }
                if let text = category.detail ?? policyText {
                    Text(text).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var amount: String {
        let used = category.usedBytes.map(Format.bytes) ?? "not measured yet"
        return category.limitBytes.map { "\(used) of \(Format.bytes($0))" } ?? used
    }

    private var policyText: String? {
        switch category.policy {
        case .rejectWhenFull: return "New data is refused when the limit is reached."
        case .deleteOldest: return "The oldest is removed to make room."
        case .expires: return "Removed automatically after a set time."
        case .reserved: return "Kept free by Home Services."
        case .unmanaged: return "Not managed by Home Services or this app."
        case .unknown: return nil
        }
    }

    static func ownerName(_ owner: String?) -> String? {
        switch owner {
        case nil: return nil
        case "files-backups": return "Files & Backups"
        case "files-backups-companion": return "Files & Backups · Mac backup companion"
        case "camera-monitor": return "Used by Camera Monitor"
        case "home-services": return "Home Services"
        case let other?: return "Used by " + other.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }
}
