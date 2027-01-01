import FileCore
import SwiftUI

/// One file: Open first, then every other action in plain sight.
struct FileDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let connection: ConnectionProfile
    @State var item: RemoteItem

    @State private var capabilities: ProviderCapabilities?
    @State private var previewURL: URL?
    @State private var shareURL: URL?
    @State private var working: String?
    @State private var problem: (message: String, technical: String)?
    @State private var renaming = false
    @State private var renameText = ""
    @State private var moving = false
    @State private var confirmingDelete = false
    @State private var downloadFlow = DownloadFlow()

    private var subtitle: String {
        [item.size.map(Format.bytes), item.modified.map { "Modified \(When.day($0))" }].compactMap { $0 }.joined(separator: " · ")
    }

    private var trash: Bool { capabilities?.restorableTrash.isSupported == true }

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: FileIcon.symbol(for: item.name))
                        .font(.system(size: 56))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(item.name).font(.title3.weight(.semibold)).multilineTextAlignment(.center).textSelection(.enabled)
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button { Task { await open(share: false) } } label: { Text("Open").frame(maxWidth: 220) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("openFile")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            if let problem {
                Section { ProblemRow(message: problem.message, technical: problem.technical) }
            }
            Section {
                Button { Task { await downloadFlow.start([item], from: connection, model: model) } } label: {
                    Label("Download to This \(DownloadFlow.deviceName)", systemImage: "arrow.down.circle")
                }
                .disabled(downloadFlow.isBusy)
                .accessibilityIdentifier("downloadFile")
                if let message = downloadFlow.message { Text(message).font(.subheadline).foregroundStyle(.secondary) }
                if let problem = downloadFlow.problem { StatusText(health: .attention, text: problem) }
                Button { Task { await open(share: true) } } label: { Label("Share…", systemImage: "square.and.arrow.up") }
                    .accessibilityIdentifier("shareFile")
                #if os(macOS)
                if let shareURL {
                    ShareLink(item: shareURL) { Label("Share \(item.name)", systemImage: "square.and.arrow.up.on.square") }
                }
                #endif
            }
            Section {
                Button { renameText = item.name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                    .disabled(capabilities?.rename.isSupported != true)
                    .accessibilityIdentifier("renameFile")
                Button { moving = true } label: { Label("Move…", systemImage: "folder") }
                    .disabled(capabilities?.rename.isSupported != true)
                    .accessibilityIdentifier("moveFile")
                Button(role: .destructive) { confirmingDelete = true } label: {
                    Label(trash ? "Move to Trash" : "Delete Permanently", systemImage: "trash")
                }
                .accessibilityIdentifier("deleteFile")
            }
            Section("Information") {
                LabeledContent("Kind", value: FileIcon.kind(of: item))
                LabeledContent("Where", value: ([connection.name] + item.path.components.dropLast()).joined(separator: " › "))
                if let size = item.size { LabeledContent("Size", value: Format.bytes(size)) }
                if let modified = item.modified { LabeledContent("Modified", value: modified.formatted(date: .abbreviated, time: .shortened)) }
            }
        }
        .overlay { if let working { ProgressView(working).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
        .navigationTitle(item.name)
        .downloadConfirmation(downloadFlow, model: model)
        .task { await loadCapabilities() }
        .filePreview($previewURL)
        #if os(iOS)
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
            if let shareURL { ShareSheet(url: shareURL).presentationDetents([.medium, .large]) }
        }
        #endif
        .alert("Rename", isPresented: $renaming) {
            TextField("Name", text: $renameText)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Button("Rename") {
                let name = renameText
                Task { await rename(to: name) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("\(trash ? "Move" : "Delete") “\(item.name)”\(trash ? " to Trash" : "")?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button(trash ? "Move to Trash" : "Delete Permanently", role: .destructive) { Task { await delete() } }
        } message: {
            Text(trash ? "You can restore it from this location’s Trash for 7 days." : "\(connection.name) has no Trash. This can’t be undone.")
        }
        .sheet(isPresented: $moving) {
            FolderPickerView(connection: connection, moving: [item]) { destination in
                Task { await move(to: destination) }
            }
        }
    }

    private func report(_ error: any Error) {
        problem = (Friendly.message(error, place: connection.name), Friendly.technical(error))
    }

    private func withProvider<T>(_ label: String, _ body: (any StorageProvider) async throws -> T) async throws -> T {
        working = label
        defer { working = nil }
        let provider = try model.provider(for: connection)
        try await provider.connect()
        capabilities = provider.capabilities
        defer { Task { await provider.disconnect() } }
        return try await body(provider)
    }

    private func loadCapabilities() async {
        do {
            // Opened from Recents: the size and date are looked up now.
            let current = try await withProvider("Connecting…") { try await $0.item(at: item.path) }
            if let current { item = current } else { throw FileCoreError.notFound(item.path) }
        } catch { report(error) }
    }

    private func open(share: Bool) async {
        do {
            let destination = try PreviewFile.location(for: item.name)
            try await withProvider("Downloading…") { try await $0.download(item.path, to: destination) { _ in } }
            problem = nil
            model.noteOpened(connection, item.path, isFolder: false)
            if share { shareURL = destination } else { previewURL = destination }
        } catch {
            report(error)
        }
    }

    private func rename(to name: String) async {
        guard let parent = item.path.parent else { return }
        do {
            let target = try parent.appending(name.trimmingCharacters(in: .whitespaces))
            try await withProvider("Renaming…") { try await $0.move(item.path, to: target) }
            item.path = target
            problem = nil
        } catch {
            report(error)
        }
    }

    private func move(to directory: RemotePath) async {
        do {
            let target = try directory.appending(item.name)
            try await withProvider("Moving…") { try await $0.move(item.path, to: target) }
            dismiss()
        } catch {
            report(error)
        }
    }

    private func delete() async {
        do {
            try await withProvider(trash ? "Moving to Trash…" : "Deleting…") { try await $0.delete(item.path) }
            dismiss()
        } catch {
            report(error)
        }
    }
}
