#if os(macOS)
import AppKit
import BackupCore
import SwiftUI

/// Guided setup: what, where, when, review. Each step has a working default.
struct NewBackupView: View {
    enum Step: Int, CaseIterable { case what, place, time, review }
    enum Storage: Hashable { case existing(jobID: String), folder(String) }

    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    @Environment(\.dismiss) private var dismiss
    /// Folders chosen before the sheet opened (from Storage & Protection).
    var preselected: [String] = []
    @State private var step = Step.what
    @State private var chosen: [String] = []
    @State private var added: [String] = []
    @State private var storage: Storage?
    @State private var time = Calendar.current.date(bySettingHour: 2, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var startNow = true
    @State private var working: String?
    @State private var problem: String?

    private var helper: MacHelper { model.backups.helper }

    static var home: String { getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory() }

    /// The folders people keep things in, without those already backed up.
    static func suggestions(_ jobs: [BackupJobConfiguration]) -> [String] {
        ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music"].map { home + "/" + $0 }
            .filter { path in !jobs.contains { $0.enabled && (path == $0.sourcePath || path.hasPrefix($0.sourcePath + "/")) } }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if !helper.acceptsRequests {
                    Section {
                        Text("Mac backups are made by a small helper that runs even when this app is closed. Install or update it first, then come back here.")
                        Link("How to install the backup helper", destination: AppLinks.companion)
                    }
                } else if !helper.isAllowed {
                    Section { HelperAccessRow {} }
                } else {
                    content
                }
                if let problem { Section { ProblemRow(message: problem) } }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("Step \(step.rawValue + 1) of \(Step.allCases.count)").font(.subheadline).foregroundStyle(.secondary)
                if let working { ProgressView().controlSize(.small).padding(.leading, 8); Text(working).font(.subheadline) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if step != .what { Button("Back") { problem = nil; step = Step(rawValue: step.rawValue - 1) ?? .what }.disabled(working != nil) }
                Button(step == .review ? (chosen.count == 1 ? "Create Backup" : "Create \(chosen.count) Backups") : "Continue") { advance() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canContinue)
                    .accessibilityIdentifier("backupContinue")
            }
            .padding()
        }
        .frame(width: 540, height: 520)
        .onAppear {
            if chosen.isEmpty { chosen = preselected; added = preselected.filter { !Self.suggestions(helper.jobs).contains($0) } }
            if storage == nil { storage = places.first.map { .existing(jobID: $0.id) } }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .what: whatStep
        case .place: placeStep
        case .time: timeStep
        case .review: reviewStep
        }
    }

    private var whatStep: some View {
        Section {
            ForEach(Self.suggestions(helper.jobs) + added, id: \.self) { path in
                Toggle(isOn: Binding(get: { chosen.contains(path) }, set: { on in chosen.removeAll { $0 == path }; if on { chosen.append(path) } })) {
                    Label((path as NSString).lastPathComponent, systemImage: "folder")
                }
                .accessibilityIdentifier("choose-\((path as NSString).lastPathComponent)")
            }
            Button("Choose Another Folder…") { chooseFolder() }
        } header: {
            Text("What do you want to back up?").font(.title3.weight(.semibold)).foregroundStyle(.primary)
        } footer: {
            Text("Folders that are already backed up aren’t listed.")
        }
    }

    /// One representative backup per storage place.
    private var places: [BackupJobConfiguration] {
        var seen: Set<BackupDestination> = []
        return (helper.jobs.filter(\.enabled) + helper.jobs.filter { !$0.enabled }).filter { seen.insert($0.destination).inserted }
    }

    private var placeStep: some View {
        Section {
            Picker("Storage", selection: $storage) {
                ForEach(places) { job in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.backups.placeName(host: job.destination.placeName))
                        Text(explain(job.destination)).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .tag(Optional(Storage.existing(jobID: job.id)))
                }
                if case .folder(let path) = storage {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folderName(path))
                        Text(explain(.localRepository(path: path, volumeUUID: ""))).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .tag(Optional(Storage.folder(path)))
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Button("Use a Drive or Folder on This Mac…") { chooseStorage() }
            if case .folder(let path) = storage, independence(.localRepository(path: path, volumeUUID: "")) == .sameDrive {
                StatusText(health: .attention, text: "This folder is on the same drive as your files. If that drive fails, both are lost. An external drive or another computer is safer.")
            }
        } header: {
            Text("Where should the copies go?").font(.title3.weight(.semibold)).foregroundStyle(.primary)
        } footer: {
            Text("A backup protects you best on a different device or drive.")
        }
    }

    private var timeStep: some View {
        Section {
            DatePicker("Every day at", selection: $time, displayedComponents: .hourAndMinute)
            Toggle("Also make the first backup now", isOn: $startNow)
        } header: {
            Text("When should it run?").font(.title3.weight(.semibold)).foregroundStyle(.primary)
        } footer: {
            Text("If the Mac is asleep then, the backup runs after it wakes. Backups that use the same storage take turns, so several can share one time. Each run saves a new version and copies only what changed.")
        }
    }

    private var reviewStep: some View {
        Section {
            LabeledContent("Back up", value: chosen.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))
            LabeledContent("Copies go to", value: storageName)
            LabeledContent("Every day at", value: time.formatted(date: .omitted, time: .shortened))
            LabeledContent("Older versions", value: "Kept until the storage’s backup limit is reached")
            LabeledContent("Not included", value: "Trash, caches, and folders that apps can rebuild")
        } header: {
            Text("Ready to create?").font(.title3.weight(.semibold)).foregroundStyle(.primary)
        } footer: {
            Text("Your files are only read, never changed. Copies are encrypted; the password is kept on this Mac by the backup helper.")
        }
    }

    // MARK: Values

    private var canContinue: Bool {
        guard helper.acceptsRequests, helper.isAllowed, working == nil else { return false }
        switch step {
        case .what: return !chosen.isEmpty
        case .place, .time, .review: return storage != nil
        }
    }

    private func independence(_ destination: BackupDestination) -> BackupDestination.Independence {
        let all = chosen.map { destination.independence(ofSource: $0) }
        return all.contains(.sameDrive) ? .sameDrive : (all.first ?? .otherDevice)
    }

    private func explain(_ destination: BackupDestination) -> String {
        switch independence(destination) {
        case .otherDevice: return "A different device. Recommended."
        case .otherDrive: return "A separate drive attached to this Mac"
        case .sameDrive: return "The same drive as the originals"
        }
    }

    private func folderName(_ path: String) -> String {
        BackupDestination.localRepository(path: path, volumeUUID: "").placeName
    }

    private var storageName: String {
        switch storage {
        case .existing(let id): return helper.jobs.first { $0.id == id }.map { model.backups.placeName(host: $0.destination.placeName) } ?? ""
        case .folder(let path): return folderName(path)
        case nil: return ""
        }
    }

    // MARK: Actions

    private func advance() {
        problem = nil
        if step == .review { create() } else { step = Step(rawValue: step.rawValue + 1) ?? .review }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Back Up"
        guard panel.runModal() == .OK else { return }
        for path in panel.urls.map(\.path) where !chosen.contains(path) {
            if !Self.suggestions(helper.jobs).contains(path), !added.contains(path) { added.append(path) }
            chosen.append(path)
        }
    }

    private func chooseStorage() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        panel.message = "Choose a drive or folder. Backups are kept in a new folder inside it."
        panel.prompt = "Use This Place"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // A folder of its own, so nothing else in the chosen place is touched.
        let name = "Files & Backups Storage"
        storage = .folder(url.lastPathComponent == name ? url.path : url.appendingPathComponent(name).path)
    }

    private func create() {
        guard let storage else { return }
        let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
        let target: HelperRequest.Storage
        switch storage {
        case .existing(let id): target = .sameAs(jobID: id)
        case .folder(let path): target = .folder(path: path)
        }
        Task {
            var made: [String] = []
            do {
                for path in chosen {
                    let name = (path as NSString).lastPathComponent
                    working = "Setting up \(name)…"
                    let response = try await helper.ask(.addBackup(name: name, sourcePath: path, storage: target, hour: parts.hour ?? 2, minute: parts.minute ?? 0))
                    if let id = response.jobID { made.append(id) }
                    chosen.removeAll { $0 == path }
                }
                if startNow {
                    working = "Starting…"
                    for id in made { _ = try? await helper.ask(.backUpNow(jobID: id), untilStarted: true) }
                }
                working = nil
                dismiss()
                if let first = made.first, made.count == 1 { navigator.showBackup(first) } else { navigator.select(.backups) }
            } catch {
                working = nil
                problem = (made.isEmpty ? "" : "\(made.count) backup\(made.count == 1 ? " was" : "s were") created. ") + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }
}
#endif
