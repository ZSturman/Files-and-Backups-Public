import FileCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct TransfersView: View {
    @Environment(AppModel.self) private var model

    static var backgroundNote: String {
        #if os(macOS)
        "Transfers run while Files & Backups is open."
        #else
        BackgroundTransfers.isAvailable
            ? "Transfers keep going in the background and are fastest with the app open. If iOS stops them, they continue from a verified point when you return."
            : "Transfers pause when you leave the app and continue from a verified point when you return."
        #endif
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(Self.backgroundNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if AppModel.isUITestState, let report = model.backgroundReport {
                        Text(report).font(.caption2).accessibilityIdentifier("backgroundReport")
                    }
                }
                if model.jobs.isEmpty && model.downloads.isEmpty {
                    ContentUnavailableView("No Transfers", systemImage: "arrow.up.arrow.down", description: Text("Upload or download files and folders from a location."))
                }
                if !model.jobs.isEmpty {
                    Section("Uploads") {
                        ForEach(model.jobs) { job in
                            NavigationLink(value: job.id) { JobRow(job: job) }
                                .swipeActions { actions(job) }
                                .contextMenu { actions(job) }
                        }
                    }
                }
                if !model.downloads.isEmpty {
                    Section("Downloads") {
                        ForEach(model.downloads) { job in
                            DownloadRow(job: job)
                                .swipeActions { actions(job) }
                                .contextMenu { actions(job) }
                        }
                    }
                }
            }
            .navigationTitle("Transfers")
            .navigationDestination(for: UUID.self) { id in
                if let job = model.jobs.first(where: { $0.id == id }) { JobDetailView(job: job) }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Clear Finished") { model.clearFinished() }
                        .disabled(!model.jobs.contains { $0.state == .complete || $0.state == .cancelled }
                                  && !model.downloads.contains { $0.state == .complete || $0.state == .cancelled })
                }
            }
        }
    }

    @ViewBuilder
    private func actions(_ job: TransferJob) -> some View {
        switch job.state {
        case .queued, .transferring, .verifying:
            Button("Pause") { model.pause(job) }
            Button("Cancel", role: .destructive) { model.cancel(job) }
        case .paused:
            Button("Resume") { model.resume(job) }
            Button("Cancel", role: .destructive) { model.cancel(job) }
        case .failed:
            Button("Retry") { model.retry(job) }
            Button("Cancel", role: .destructive) { model.cancel(job) }
        case .complete, .cancelled:
            EmptyView()
        }
    }

    @ViewBuilder
    private func actions(_ job: DownloadJob) -> some View {
        switch job.state {
        case .queued, .transferring, .verifying:
            Button("Pause") { model.pause(job) }
            Button("Cancel", role: .destructive) { model.cancel(job) }
        case .paused:
            Button("Resume") { model.resume(job) }
            Button("Cancel", role: .destructive) { model.cancel(job) }
        case .failed:
            Button("Retry") { model.retry(job) }
            Button("Cancel", role: .destructive) { model.cancel(job) }
        case .complete, .cancelled:
            EmptyView()
        }
    }
}

struct DownloadRow: View {
    @Environment(AppModel.self) private var model
    let job: DownloadJob
    @State private var savedURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: job.isFolder ? "folder" : "doc").foregroundStyle(.secondary)
                Text(job.displayName).lineLimit(1)
                Spacer()
                Text(stateText).font(.caption).foregroundStyle(stateColor)
                    .accessibilityIdentifier("downloadState-\(job.source.name)")
            }
            ProgressView(value: Double(job.receivedBytes), total: Double(max(job.totalBytes, 1)))
            HStack {
                Text("\(job.connectionName) → \(job.destination.displayName)")
                Spacer()
                Text("\(Format.bytes(job.receivedBytes)) of \(Format.bytes(job.totalBytes))")
                    .accessibilityIdentifier("downloadBytes-\(job.source.name)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let reason = job.failureReason {
                Text(reason).font(.caption).foregroundStyle(.red)
            }
            if job.state == .complete, let savedURL {
                #if os(macOS)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([savedURL]) }
                    .buttonStyle(.link).font(.caption)
                #else
                if job.isFolder {
                    Text("In Files › On My \(UIDevice.current.model) › Files & Backups › Downloads").font(.caption).foregroundStyle(.secondary)
                } else {
                    ShareLink(item: savedURL) { Label("Share or Save", systemImage: "square.and.arrow.up") }.font(.caption)
                }
                #endif
            }
        }
        .task(id: job.state) { if job.state == .complete { savedURL = await model.savedURL(for: job) } }
    }

    private var stateText: String {
        switch job.state {
        case .paused:
            switch job.pauseReason {
            case .system: return "Paused (app closed)"
            case .connectionLost: return "Paused (connection lost)"
            default: return "Paused"
            }
        case .queued where !job.listed: return "Listing…"
        default: return job.state.rawValue.capitalized
        }
    }

    private var stateColor: Color {
        switch job.state {
        case .complete: return .green
        case .failed: return .red
        case .paused: return .orange
        default: return .secondary
        }
    }
}

struct JobRow: View {
    let job: TransferJob

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(job.displayName).lineLimit(1)
                Spacer()
                Text(stateText).font(.caption).foregroundStyle(stateColor)
                    .accessibilityIdentifier("jobState")
            }
            ProgressView(value: Double(job.committedBytes), total: Double(max(job.totalBytes, 1)))
            HStack {
                Text("\(job.connectionName) · \(job.destination.description)")
                Spacer()
                Text("\(Format.bytes(job.committedBytes)) of \(Format.bytes(job.totalBytes))")
                    .accessibilityIdentifier("uploadBytes")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let reason = job.failureReason {
                Text(reason).font(.caption).foregroundStyle(.red)
            } else if job.state == .complete, let level = job.verificationSummary {
                Text(level.displayName).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var stateText: String {
        switch job.state {
        case .paused:
            switch job.pauseReason {
            case .system: return "Paused (app closed)"
            case .connectionLost: return "Paused (connection lost)"
            default: return "Paused"
            }
        default: return job.state.rawValue.capitalized
        }
    }

    private var stateColor: Color {
        switch job.state {
        case .complete: return .green
        case .failed: return .red
        case .paused: return .orange
        default: return .secondary
        }
    }
}

struct JobDetailView: View {
    let job: TransferJob

    var body: some View {
        List {
            Section {
                JobRow(job: job)
                if let root = job.resolvedRootName, root != job.rootFolderName {
                    Text("A folder named “\(job.rootFolderName ?? "")” already existed, so this upload was saved as “\(root)”.")
                        .font(.footnote)
                }
            }
            Section("Files") {
                ForEach(job.items) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(item.relativePath).lineLimit(2)
                            Spacer()
                            Text(item.state.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                        }
                        if let final = item.finalPath, final.name != item.manifestComponents.last {
                            Text("Saved as \(final.name)").font(.caption).foregroundStyle(.secondary)
                        }
                        if let offset = item.resumedFromOffset {
                            Text("Resumed at \(Format.bytes(offset))").font(.caption).foregroundStyle(.secondary)
                        }
                        if let error = item.lastError {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                    }
                }
            }
        }
        .navigationTitle(job.displayName)
    }
}
