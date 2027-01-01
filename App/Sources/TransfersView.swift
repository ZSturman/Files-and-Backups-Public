import FileCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Uploads and downloads in one list, by what needs the user first.
enum Transfer: Identifiable, Hashable {
    case upload(TransferJob)
    case download(DownloadJob)

    var id: UUID { switch self { case .upload(let job): return job.id; case .download(let job): return job.id } }
    var state: TransferJobState { switch self { case .upload(let job): return job.state; case .download(let job): return job.state } }
    var createdAt: Date { switch self { case .upload(let job): return job.createdAt; case .download(let job): return job.createdAt } }
    var pauseReason: TransferPauseReason? { switch self { case .upload(let job): return job.pauseReason; case .download(let job): return job.pauseReason } }
    var failure: String? { switch self { case .upload(let job): return job.failureReason; case .download(let job): return job.failureReason } }
    var total: Int64 { switch self { case .upload(let job): return job.totalBytes; case .download(let job): return job.totalBytes } }
    var done: Int64 { switch self { case .upload(let job): return job.committedBytes; case .download(let job): return job.receivedBytes } }
    var isUpload: Bool { if case .upload = self { return true }; return false }

    var name: String { switch self { case .upload(let job): return job.displayName; case .download(let job): return job.displayName } }

    /// Kept stable for tests and VoiceOver order: the item's own name.
    var key: String { switch self { case .upload(let job): return job.displayName; case .download(let job): return job.source.name } }

    var route: String {
        switch self {
        case .upload(let job): return "To \(([job.connectionName] + job.destination.components).joined(separator: " › "))"
        case .download(let job): return "From \(job.connectionName) to \(job.destination.displayName)"
        }
    }

    var symbol: String {
        switch self {
        case .upload(let job): return job.rootFolderName != nil || job.items.count > 1 ? "folder.fill" : FileIcon.symbol(for: job.displayName)
        case .download(let job): return job.isFolder ? "folder.fill" : FileIcon.symbol(for: job.source.name)
        }
    }

    var stateText: String {
        switch state {
        case .paused:
            switch pauseReason {
            case .system: return "Paused (app closed)"
            case .connectionLost: return "Paused (connection lost)"
            default: return "Paused"
            }
        case .queued:
            if case .download(let job) = self, !job.listed { return "Preparing" }
            return "Waiting"
        case .transferring: return isUpload ? "Uploading" : "Downloading"
        case .verifying: return "Checking the copy"
        case .complete: return "Complete"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        }
    }

    var health: Health {
        switch state {
        case .complete: return .healthy
        case .failed: return .failed
        case .paused: return pauseReason == .connectionLost ? .attention : .unknown
        case .cancelled: return .unknown
        default: return .working
        }
    }
}

struct TransfersView: View {
    @Environment(AppModel.self) private var model

    static var backgroundNote: String {
        #if os(macOS)
        "Transfers run while Files & Backups is open."
        #else
        BackgroundTransfers.isAvailable
            ? "Transfers keep going in the background and are fastest with the app open. If they are stopped, they continue where they left off."
            : "Transfers pause when you leave the app and continue where they left off when you return."
        #endif
    }

    private var all: [Transfer] {
        (model.jobs.map(Transfer.upload) + model.downloads.map(Transfer.download)).sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        let all = all
        let failed = all.filter { $0.state == .failed }
        let active = all.filter { [.transferring, .verifying, .paused].contains($0.state) }
        let waiting = all.filter { $0.state == .queued }
        let finished = all.filter { $0.state == .complete || $0.state == .cancelled }
        List {
            if AppModel.isUITestState, let report = model.backgroundReport {
                Text(report).font(.caption2).accessibilityIdentifier("backgroundReport")
            }
            section("Needs Attention", failed)
            section("In Progress", active, footer: Self.backgroundNote)
            section("Waiting", waiting)
            section("Finished", finished)
        }
        .overlay {
            if all.isEmpty {
                ContentUnavailableView("No Transfers", systemImage: "arrow.up.arrow.down",
                                       description: Text("Uploads and downloads appear here. Start one from a folder in Files."))
            }
        }
        .navigationTitle("Transfers")
        .navigationDestination(for: Transfer.ID.self) { TransferDetailView(id: $0) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Clear Finished") { model.clearFinished() }.disabled(finished.isEmpty)
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ transfers: [Transfer], footer: String? = nil) -> some View {
        if !transfers.isEmpty {
            Section {
                ForEach(transfers) { transfer in
                    NavigationLink(value: transfer.id) { TransferRow(transfer: transfer) }
                        .swipeActions { TransferActions(transfer: transfer) }
                        .contextMenu { TransferActions(transfer: transfer) }
                }
            } header: {
                Text(title)
            } footer: {
                if let footer { Text(footer) }
            }
        }
    }
}

/// Pause, resume, try again and cancel, for either direction.
struct TransferActions: View {
    @Environment(AppModel.self) private var model
    let transfer: Transfer

    var body: some View {
        switch transfer.state {
        case .queued, .transferring, .verifying:
            Button("Pause", systemImage: "pause") { pause() }
            cancelButton
        case .paused:
            Button("Resume", systemImage: "play") { resume() }.tint(.blue)
            cancelButton
        case .failed:
            Button("Try Again", systemImage: "arrow.clockwise") { retry() }.tint(.blue)
            cancelButton
        case .complete, .cancelled:
            ShowTransferButton(transfer: transfer)
        }
    }

    private var cancelButton: some View {
        Button("Cancel", systemImage: "xmark", role: .destructive) {
            switch transfer { case .upload(let job): model.cancel(job); case .download(let job): model.cancel(job) }
        }
    }

    private func pause() { switch transfer { case .upload(let job): model.pause(job); case .download(let job): model.pause(job) } }
    private func resume() { switch transfer { case .upload(let job): model.resume(job); case .download(let job): model.resume(job) } }
    private func retry() { switch transfer { case .upload(let job): model.retry(job); case .download(let job): model.retry(job) } }
}

/// Goes to where the transferred item is now.
struct ShowTransferButton: View {
    @Environment(AppModel.self) private var model
    @Environment(Navigator.self) private var navigator
    let transfer: Transfer
    @State private var savedURL: URL?

    var body: some View {
        Group {
            switch transfer {
            case .upload(let job) where job.state == .complete:
                if let connection = model.connection(job.connectionID) {
                    Button("Show in Folder", systemImage: "folder") {
                        navigator.show(connection, (try? job.targetRoot()) ?? job.destination)
                    }
                    .accessibilityIdentifier("showTransfer")
                }
            case .download(let job) where job.state == .complete:
                if let savedURL {
                    #if os(macOS)
                    Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([savedURL]) }
                        .accessibilityIdentifier("showTransfer")
                    #else
                    if !job.isFolder {
                        ShareLink(item: savedURL) { Label("Share or Save", systemImage: "square.and.arrow.up") }
                            .accessibilityIdentifier("showTransfer")
                    }
                    #endif
                }
            default: EmptyView()
            }
        }
        .task(id: transfer.state) {
            if case .download(let job) = transfer, job.state == .complete { savedURL = await model.savedURL(for: job) }
        }
    }
}

struct TransferRow: View {
    @Environment(AppModel.self) private var model
    let transfer: Transfer
    private static let idle: Set<TransferJobState> = [.complete, .cancelled]

    var body: some View {
        RowLabel(symbol: transfer.symbol, title: transfer.name, tint: .secondary) {
            Label(transfer.route, systemImage: transfer.isUpload ? "arrow.up" : "arrow.down")
                .labelStyle(TightLabelStyle())
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            if !Self.idle.contains(transfer.state) {
                ProgressView(value: Double(min(transfer.done, max(transfer.total, 1))), total: Double(max(transfer.total, 1)))
                    .accessibilityHidden(true)
            }
            ViewThatFits(in: .horizontal) {
                HStack { state; Spacer(minLength: 8); amount }
                VStack(alignment: .leading, spacing: 2) { state; amount }
            }
            .font(.subheadline)
            if transfer.state == .transferring, let speed = model.rates.summary(transfer.id, remaining: transfer.total - transfer.done) {
                Text(speed).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            if transfer.state == .failed {
                Text(Friendly.transfer(transfer.failure)).font(.subheadline)
            }
        }
    }

    private var state: some View {
        HStack(spacing: 5) {
            Image(systemName: transfer.health.symbol).foregroundStyle(transfer.health.color).imageScale(.small).accessibilityHidden(true)
            Text(transfer.stateText)
                .accessibilityIdentifier(transfer.isUpload ? "jobState" : "downloadState-\(transfer.key)")
        }
    }

    private var amount: some View {
        Text(transfer.state == .complete ? Format.bytes(transfer.total) : "\(Format.bytes(transfer.done)) of \(Format.bytes(transfer.total))")
            .foregroundStyle(.secondary).monospacedDigit()
            .accessibilityIdentifier(transfer.isUpload ? "uploadBytes" : "downloadBytes-\(transfer.key)")
    }
}

extension Friendly {
    /// Reasons saved with a transfer are already sentences; known ones get a next step.
    static func transfer(_ reason: String?) -> String {
        let text = (reason ?? "").lowercased()
        if text.contains("could not be reached") || text.contains("no response") { return "The location can’t be reached. Check that it is on and connected, then choose Try Again." }
        if text.contains("rejected the user name") || text.contains("no saved credential") { return "The saved password was not accepted. Edit the location, then choose Try Again." }
        if text.contains("out of space") { return "The destination is full. Free up space there, then choose Try Again." }
        if text.contains("source changed") { return "The original file changed while it was being sent. Choose Try Again to send the new version." }
        if text.contains("verification failed") { return "The copy did not match the original, so it was not kept. Choose Try Again." }
        if text.contains("permission denied") { return "You don’t have permission to save there." }
        return reason ?? "Something went wrong. Choose Try Again."
    }
}

struct TransferDetailView: View {
    @Environment(AppModel.self) private var model
    let id: UUID

    private var transfer: Transfer? {
        model.jobs.first { $0.id == id }.map(Transfer.upload) ?? model.downloads.first { $0.id == id }.map(Transfer.download)
    }

    var body: some View {
        if let transfer {
            List {
                Section { TransferRow(transfer: transfer) }
                Section { TransferActions(transfer: transfer) }
                if case .upload(let job) = transfer, let root = job.resolvedRootName, root != job.rootFolderName {
                    Section { Text("A folder named “\(job.rootFolderName ?? "")” already existed, so this one was saved as “\(root)”.") }
                }
                #if os(iOS)
                if case .download(let job) = transfer, job.state == .complete {
                    Section { Text("Saved in the Files app: On My \(UIDevice.current.model) › Files & Backups › Downloads.") }
                }
                #endif
                files(transfer)
                Section("Details") {
                    LabeledContent("Started", value: transfer.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if case .upload(let job) = transfer, job.state == .complete, let level = job.verificationSummary {
                        LabeledContent("Copy checked", value: level >= .serverSHA256 ? "Matches the original" : level == .size ? "Same size as the original" : "Not checked")
                    }
                    if let failure = transfer.failure { LabeledContent("Exact error", value: failure).textSelection(.enabled) }
                }
            }
            .navigationTitle(transfer.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        } else {
            ContentUnavailableView("This transfer was cleared", systemImage: "arrow.up.arrow.down")
        }
    }

    @ViewBuilder
    private func files(_ transfer: Transfer) -> some View {
        switch transfer {
        case .upload(let job):
            Section("\(job.items.count) File\(job.items.count == 1 ? "" : "s")") {
                ForEach(job.items.prefix(500)) { item in
                    fileRow(item.relativePath, item.state, error: item.lastError,
                            note: item.finalPath.flatMap { $0.name != item.manifestComponents.last ? "Saved as \($0.name)" : nil }
                                ?? item.resumedFromOffset.map { "Continued from \(Format.bytes($0))" })
                }
            }
        case .download(let job):
            Section("\(job.items.count) File\(job.items.count == 1 ? "" : "s")") {
                ForEach(job.items.prefix(500)) { fileRow($0.relativePath, $0.state, error: $0.lastError, note: nil) }
            }
        }
    }

    private func fileRow(_ name: String, _ state: TransferItemState, error: String?, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name).lineLimit(2).truncationMode(.middle)
                Spacer()
                Text(state.rawValue.capitalized).font(.subheadline).foregroundStyle(.secondary)
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
    }
}
