import BackupCore
import FileCore
import SwiftUI

/// What is backed up, where, how recently, and what needs attention.
/// Uploaded files are not listed: one copy on a drive is storage, not a backup.
struct BackupsView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator

    var body: some View {
        @Bindable var navigator = navigator
        let center = model.backups!
        let overview = center.overview
        List {
            Section {
                StatusHeader(health: overview.health, title: overview.title, detail: overview.detail)
                    .accessibilityIdentifier("backupOverview")
                #if os(macOS)
                if center.helper.isInstalled, !center.helper.isRunning, center.loaded {
                    Text("The backup helper last checked in \(center.helper.agent?.lastTickAt.map { When.past($0) } ?? "never").").foregroundStyle(.secondary)
                }
                #endif
            }
            setupSection
            ForEach(center.devices, id: \.name) { device in
                Section(device.name) {
                    ForEach(device.items) { item in
                        NavigationLink(value: BackupRoute.detail(item.id)) { BackupRow(item: item) }
                            .accessibilityIdentifier("backup-\(item.name)")
                    }
                }
            }
            if navigator.isCompact {
                Section {
                    NavigationLink(value: BackupRoute.restore) { Label("Restore Files", systemImage: "arrow.counterclockwise.circle") }
                        .accessibilityIdentifier("openRestore")
                    NavigationLink(value: BackupRoute.protection) { Label("Storage & Protection", systemImage: "externaldrive.badge.checkmark") }
                        .accessibilityIdentifier("openProtection")
                }
            }
            ForEach(center.servers.filter { $0.problem != nil }) { server in
                Section(server.connection.name) {
                    ProblemRow(message: "Backups kept there can’t be checked. " + (server.problem ?? ""), technical: server.technical) {
                        Task { await center.refresh() }
                    }
                }
            }
        }
        .navigationTitle("Backups")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(newBackupTitle, systemImage: "plus") { navigator.creatingBackup = true }
                    .accessibilityIdentifier("newBackup")
            }
        }
        .sheet(isPresented: $navigator.creatingBackup) { newBackup }
        .task { await center.watch() }
        .refreshable { await center.refresh() }
    }

    private var newBackupTitle: String {
        #if os(iOS)
        model.phoneBackup.isConfigured ? "Edit \(UIDevice.current.model) Backup" : "New Backup"
        #else
        "New Backup"
        #endif
    }

    @ViewBuilder
    private var newBackup: some View {
        #if os(iOS)
        PhoneBackupView()
        #else
        NewBackupView()
        #endif
    }

    /// The device in hand comes first even when it has no backup yet.
    @ViewBuilder
    private var setupSection: some View {
        #if os(iOS)
        if !model.phoneBackup.isConfigured {
            Section(UIConstants.deviceName) {
                Button { navigator.creatingBackup = true } label: { PhoneBackupRow() }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("setUpPhoneBackup")
            }
        }
        #else
        let helper = model.backups.helper
        if helper.jobs.isEmpty {
            Section("This Mac") {
                RowLabel(symbol: "laptopcomputer", title: "This Mac isn’t backed up by Files & Backups", tint: .orange) {
                    Text(helper.acceptsRequests ? "Choose folders to copy every day to another computer or drive."
                         : "Daily backups need the free backup helper, installed once.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if helper.acceptsRequests {
                    Button("Set Up a Backup…") { navigator.creatingBackup = true }
                } else {
                    Link("How to install the backup helper", destination: AppLinks.companion)
                }
            }
        }
        #endif
    }
}

struct BackupRow: View {
    let item: BackupItem

    var body: some View {
        RowLabel(symbol: item.symbol, title: item.name, tint: item.enabled ? .accentColor : .secondary) {
            StatusText(health: item.health, text: item.status)
            if let percent = item.percent { ProgressView(value: percent).accessibilityHidden(true) }
            Text(placeLine).font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var placeLine: String {
        var parts = ["On \(item.place)"]
        if let next = item.next, item.enabled, !item.isRunning { parts.append("next \(When.day(next))") }
        return parts.joined(separator: " · ")
    }
}

/// One backup: its state in plain words, what to do, and the exact records.
struct BackupDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    let id: String
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmingStop = false
    @State private var editingPhone = false
    #if os(macOS)
    @State private var changingTime = false
    @State private var time = Date()
    #endif

    private var center: BackupCenter { model.backups }

    var body: some View {
        Group {
            if let item = center.item(id) {
                content(item)
            } else if center.loaded {
                ContentUnavailableView("This backup isn’t here any more", systemImage: "clock.arrow.circlepath",
                                       description: Text("It may have been removed, or the server that keeps it can’t be reached."))
            } else {
                ProgressView()
            }
        }
        .task { await center.watch() }
    }

    private func content(_ item: BackupItem) -> some View {
        List {
            Section {
                StatusHeader(health: item.health, title: item.status, detail: item.advice ?? "\(item.device) to \(item.place)")
                    .accessibilityIdentifier("backupState")
                if let percent = item.percent { ProgressView(value: percent) }
                if let problem { ProblemRow(message: problem) }
                actions(item)
            }
            Section {
                fact("Last saved version", item.lastSuccess.map(When.day) ?? "None yet")
                if item.enabled {
                    if let next = item.next { fact("Next backup", When.day(next)) }
                }
                if let versions = item.versions { fact("Saved versions", "\(versions)") }
                if let bytes = item.bytes { fact("Size of the newest version", Format.bytes(bytes)) }
                if let check = checkText(item) { fact("Checked for damage", check) }
            } footer: {
                if item.checkedAt != nil { Text("The check reads part of the stored data each week to confirm it can be restored.") }
            }
            Section("Where the Copy Is") {
                RowLabel(symbol: item.copy == .otherDevice ? "server.rack" : "externaldrive", title: item.place, tint: .secondary) {
                    StatusText(health: item.copy.isIndependent ? .healthy : (item.copy == .unknown ? .unknown : .attention), text: item.copy.explanation)
                }
            }
            extra(item)
        }
        .navigationTitle(item.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $editingPhone) { PhoneBackupView() }
        #else
        .sheet(isPresented: $changingTime) { timeSheet(item) }
        #endif
        .confirmationDialog("Stop this backup?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop Backup", role: .destructive) { stop(item) }
        } message: {
            Text("Earlier saved versions are not affected. The next backup continues from what was already copied.")
        }
    }

    /// nil when this device cannot know (the Mac that makes the backup does).
    private func checkText(_ item: BackupItem) -> String? {
        if let date = item.checkedAt { return item.checkPassed == true ? "No problems found \(When.past(date))" : "Problem found \(When.past(date))" }
        switch item.kind {
        case .mac: return "Not yet"
        case .phone: return "Each file, when it is copied"
        case .server: return nil
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value.capitalizedFirst).multilineTextAlignment(.trailing) }
    }

    @ViewBuilder
    private func actions(_ item: BackupItem) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { actionButtons(item) }
            VStack(alignment: .leading, spacing: 12) { actionButtons(item) }
        }
        .buttonStyle(.bordered)
        #if os(iOS)
        .controlSize(.regular)
        #endif
        .disabled(busy)
    }

    @ViewBuilder
    private func actionButtons(_ item: BackupItem) -> some View {
        switch item.kind {
        case .mac:
            if item.isRunning {
                Button("Stop", systemImage: "stop.fill") { confirmingStop = true }.accessibilityIdentifier("stopBackup")
            } else if item.enabled {
                Button("Back Up Now", systemImage: "arrow.clockwise") { backUp(item) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("backUpNow")
            }
        case .phone:
            #if os(iOS)
            if item.isRunning {
                Button("Stop", systemImage: "stop.fill") { confirmingStop = true }
            } else {
                Button("Back Up Now", systemImage: "arrow.clockwise") { backUp(item) }.buttonStyle(.borderedProminent)
            }
            Button("Edit…", systemImage: "slider.horizontal.3") { editingPhone = true }
            if let destination = model.phoneBackup.destination {
                Button("Show the Files", systemImage: "folder") { navigator.show(destination, model.phoneBackup.remoteRoot) }
            }
            #endif
        case .server: EmptyView()
        }
        if item.canRestore {
            Button("Restore Files…", systemImage: "arrow.counterclockwise") { navigator.backupPath.append(BackupRoute.restoreFrom(item.id)) }
                .accessibilityIdentifier("restoreFiles")
        }
    }

    @ViewBuilder
    private func extra(_ item: BackupItem) -> some View {
        #if os(macOS)
        if case .mac(let jobID) = item.kind, let job = center.helper.jobs.first(where: { $0.id == jobID }) {
            Section("Schedule") {
                LabeledContent("Every day at", value: Self.time(job.schedule))
                Button("Change Time…") {
                    time = Calendar.current.date(bySettingHour: job.schedule.hour, minute: job.schedule.minute, second: 0, of: Date()) ?? Date()
                    changingTime = true
                }
                .accessibilityIdentifier("changeTime")
                Toggle("Back up automatically", isOn: Binding(get: { job.enabled }, set: { on in run { try await center.helper.ask(.setEnabled(jobID: jobID, enabled: on)) } }))
                Text("If the Mac is asleep or the storage is busy at that time, the backup runs as soon as it can.").font(.subheadline).foregroundStyle(.secondary)
            }
            if let history = center.helper.status(jobID)?.history, !history.isEmpty {
                Section("Recent Backups") {
                    ForEach(history.prefix(10), id: \.startedAt) { HistoryRow(record: $0) }
                }
            }
            MacBackupDetails(job: job, status: center.helper.status(jobID))
        }
        #endif
        if case .server(let connectionID, let group) = item.kind {
            Section {
                DisclosureGroup("Details") {
                    LabeledContent("Device name", value: group.host)
                    LabeledContent("Folder", value: group.paths.joined(separator: ", "))
                    if let repository = group.repository { LabeledContent("Stored in", value: repository) }
                    LabeledContent("Tags", value: group.tags.joined(separator: ", "))
                }
                NavigationLink("All Backups on \(item.place)", value: BackupRoute.older(connectionID))
            }
        }
    }

    // MARK: Actions

    private func backUp(_ item: BackupItem) {
        switch item.kind {
        case .mac(let jobID):
            #if os(macOS)
            run { try await center.helper.ask(.backUpNow(jobID: jobID), untilStarted: true) }
            #else
            _ = jobID
            #endif
        case .phone:
            #if os(iOS)
            model.phoneBackup.backUpNow()
            #endif
        case .server: break
        }
    }

    private func stop(_ item: BackupItem) {
        #if os(macOS)
        if case .mac(let jobID) = item.kind { run { try await center.helper.ask(.stopBackup(jobID: jobID)) } }
        #else
        if case .phone = item.kind { model.phoneBackup.stop() }
        #endif
    }

    #if os(macOS)
    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard center.helper.isAllowed || center.helper.requestAccess() else {
            problem = MacHelper.Problem.notAllowed.errorDescription
            return
        }
        problem = nil
        busy = true
        Task {
            defer { busy = false }
            do { try await action() } catch { problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        }
    }

    static func time(_ schedule: DailySchedule) -> String {
        (Calendar.current.date(bySettingHour: schedule.hour, minute: schedule.minute, second: 0, of: Date()) ?? Date()).formatted(date: .omitted, time: .shortened)
    }

    private func timeSheet(_ item: BackupItem) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("When should \(item.name) be backed up?").font(.headline)
            DatePicker("Every day at", selection: $time, displayedComponents: .hourAndMinute)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { changingTime = false }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    changingTime = false
                    let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
                    if case .mac(let jobID) = item.kind {
                        run { try await center.helper.ask(.setSchedule(jobID: jobID, hour: parts.hour ?? 2, minute: parts.minute ?? 0)) }
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
    #endif
}

#if os(macOS)
struct HistoryRow: View {
    let record: RunRecord

    private var health: Health {
        switch record.state {
        case .succeeded: return record.message == nil ? .healthy : .attention
        case .interrupted: return .attention
        default: return .failed
        }
    }

    private var outcome: String {
        switch record.state {
        case .succeeded: return record.message == nil ? "Saved a version" : "Saved a version; some files were skipped"
        case .interrupted: return BackupAssessment.reason(record.message) == .stopped ? "Stopped by you" : "Interrupted"
        default: return "Failed"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                StatusText(health: health, text: outcome)
                if let late = record.lateBy, late > 3600 { Text("Started \(When.duration(late)) late").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            Text(When.day(record.finishedAt ?? record.startedAt)).font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

/// Exact records for troubleshooting, closed by default.
struct MacBackupDetails: View {
    let job: BackupJobConfiguration
    let status: JobStatus?

    var body: some View {
        Section {
            DisclosureGroup("Details") {
                LabeledContent("Folder", value: job.sourcePath)
                LabeledContent("Stored at", value: job.destination.summary)
                LabeledContent("Skipped", value: job.excludes.isEmpty ? "Nothing" : job.excludes.prefix(12).joined(separator: ", ") + (job.excludes.count > 12 ? " and \(job.excludes.count - 12) more" : ""))
                LabeledContent("Older versions", value: job.sizeLimitBytes.map { "Oldest removed above \(Format.bytes($0))" } ?? "Kept until the storage’s backup limit is reached")
                LabeledContent("Uses metered networks", value: job.allowMeteredNetworks ? "Yes" : "No")
                if let message = status?.message { LabeledContent("Last message", value: message) }
                if let check = status?.lastCheckMessage { LabeledContent("Last check", value: check) }
                if let id = status?.scheduler.lastSuccessSnapshotID { LabeledContent("Newest version ID", value: String(id.prefix(12))) }
                LabeledContent("Backup ID", value: job.id)
            }
            .textSelection(.enabled)
        }
    }
}
#endif
