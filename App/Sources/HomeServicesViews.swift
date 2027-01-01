import FileCore
import SwiftUI

/// Connects a Home Services provider for one screen's use.
@MainActor
func connectedHomeServices(_ model: AppModel, _ connection: ConnectionProfile) async throws -> HomeServicesProvider {
    guard let provider = try model.provider(for: connection) as? HomeServicesProvider else {
        throw FileCoreError.unsupported("this connection is not Home Services")
    }
    try await provider.connect()
    return provider
}

/// A server's Trash: items are kept 7 days and can be put back.
struct TrashView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let connection: ConnectionProfile
    var onRestore: () -> Void = {}

    @State private var items: [TrashItem] = []
    @State private var loading = true
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                if let message {
                    Section { Text(message).font(.footnote) }
                }
                ForEach(items) { item in
                    HStack {
                        Image(systemName: item.isDirectory ? "folder" : "doc")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.originalPath.name)
                            Text("From \(([connection.name] + item.originalPath.components.dropLast()).joined(separator: " › "))")
                                .font(.caption).foregroundStyle(.secondary)
                            if let purge = item.purgeAfter {
                                Text("Deleted for good on \(purge.formatted(date: .abbreviated, time: .omitted))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Restore") { Task { await restore(item) } }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("restore-\(item.originalPath.name)")
                    }
                }
            }
            .overlay {
                if loading { ProgressView() } else if items.isEmpty { ContentUnavailableView("Trash Is Empty", systemImage: "trash") }
            }
            .navigationTitle("Trash")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await load() }
            .refreshable { await load() }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            items = try await connectedHomeServices(model, connection).trashItems()
        } catch {
            message = Friendly.message(error, place: connection.name)
        }
    }

    private func restore(_ item: TrashItem) async {
        do {
            let restored = try await connectedHomeServices(model, connection).restoreFromTrash(item.id)
            message = restored == item.originalPath ? "Restored \(restored.name)." : "Restored as “\(restored.name)”, because a newer item has the original name."
            onRestore()
            await load()
        } catch {
            message = Friendly.message(error, place: connection.name)
        }
    }
}

/// Picks a folder within one location for Move.
struct FolderPickerView: View {
    @Environment(\.dismiss) private var dismiss
    let connection: ConnectionProfile
    let moving: [RemoteItem]
    let onPick: (RemotePath) -> Void

    var body: some View {
        NavigationStack {
            FolderPickerLevel(connection: connection, path: .root, excluded: moving.map(\.path), currentFolder: moving.first?.path.parent,
                              actionTitle: moving.count == 1 ? "Move “\(moving[0].name)” Here" : "Move \(moving.count) Items Here") { destination in
                onPick(destination)
                dismiss()
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 420)
        #endif
    }
}

struct FolderPickerLevel: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionProfile
    let path: RemotePath
    /// Folders being moved: they cannot go into themselves.
    let excluded: [RemotePath]
    var currentFolder: RemotePath?
    let actionTitle: String
    let onPick: (RemotePath) -> Void
    @State private var folders: [RemoteItem] = []
    @State private var loading = true
    @State private var problem: (message: String, technical: String)?
    @State private var namingFolder = false
    @State private var newName = ""

    var body: some View {
        List {
            if let problem { ProblemRow(message: problem.message, technical: problem.technical) { Task { await load() } } }
            ForEach(folders) { folder in
                NavigationLink {
                    FolderPickerLevel(connection: connection, path: folder.path, excluded: excluded, currentFolder: currentFolder, actionTitle: actionTitle, onPick: onPick)
                } label: {
                    Label(folder.name, systemImage: "folder")
                }
                .accessibilityIdentifier("pick-\(folder.name)")
            }
        }
        .overlay {
            if folders.isEmpty, problem == nil {
                if loading { ProgressView() } else { Text("No folders in here").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle(path.isRoot ? connection.name : path.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; namingFolder = true }
            }
        }
        .alert("New Folder", isPresented: $namingFolder) {
            TextField("Name", text: $newName).autocorrectionDisabled()
            Button("Create") { Task { await create() } }
            Button("Cancel", role: .cancel) {}
        }
        .safeAreaInset(edge: .bottom) {
            Button { onPick(path) } label: { Text(actionTitle).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(currentFolder == path)
                .padding()
                .background(.bar)
                .accessibilityIdentifier("moveHere")
        }
        .task { await load() }
    }

    private func withProvider<T>(_ body: (any StorageProvider) async throws -> T) async throws -> T {
        let provider = try model.provider(for: connection)
        try await provider.connect()
        defer { Task { await provider.disconnect() } }
        return try await body(provider)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let listing = try await withProvider { try await $0.list(path) }
            folders = FolderSort.name.sorted(listing.filter { item in item.isDirectory && !excluded.contains { item.path.isWithin($0) } }, ascending: true)
            problem = nil
        } catch is CancellationError {
        } catch {
            problem = (Friendly.message(error, place: connection.name), Friendly.technical(error))
        }
    }

    private func create() async {
        do {
            let target = try path.appending(newName.trimmingCharacters(in: .whitespaces))
            try await withProvider { try await $0.createDirectory(target) }
            await load()
        } catch {
            problem = (Friendly.message(error, place: connection.name), Friendly.technical(error))
        }
    }
}
