import FileCore
import Foundation
#if os(iOS)
import BackgroundTasks
import OSLog
import UIKit
#endif

/// Keeps user-started transfers running after the app leaves the screen.
///
/// iOS/iPadOS 26+: one `BGContinuedProcessingTask` per burst of work, with
/// the system's progress UI. iOS may slow or end it (low power, heavy use);
/// on expiry the queues stop at a durable point and resume on reopen. Older
/// iOS versions pause transfers in the background. The Mac keeps running.
@MainActor
final class BackgroundTransfers {
    static let identifierPrefix = "com.zacharysturman.filesbackups.transfers"

    /// True while iOS lets transfers continue in the background.
    private(set) var keepsRunningInBackground = false
    /// Why iOS declined the last request, if it did (shown in Transfers).
    private(set) var lastSubmitError: String?
    private weak var model: AppModel?
    private var registered = false
    private var submitted = false
    #if os(iOS)
    private var task: AnyObject?
    #endif

    static var isAvailable: Bool {
        #if os(iOS)
        if #available(iOS 26.0, *) { return true }
        #endif
        return false
    }

    func register(model: AppModel) {
        self.model = model
    }

    private var registrationAttempted = false

    /// Info.plist permits `<prefix>.*`; each request registers its own concrete
    /// identifier just before submission (allowed for continued-processing tasks,
    /// which are exempt from launch-time registration). Identifiers are never reused.
    private func register(identifier: String) -> Bool {
        #if os(iOS)
        guard #available(iOS 26.0, *) else { return false }
        registrationAttempted = true
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] task in
            guard let task = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in self?.began(task) }
        }
        if !registered {
            // Keep the framework's own explanation for support and tests.
            if let store = try? OSLogStore(scope: .currentProcessIdentifier),
               let entries = try? store.getEntries(at: store.position(date: Date().addingTimeInterval(-10))) {
                registrationNote = entries.compactMap { $0 as? OSLogEntryLog }
                    .filter { $0.subsystem.localizedCaseInsensitiveContains("backgroundtask") || $0.composedMessage.contains("BGTask") }
                    .suffix(3).map(\.composedMessage).joined(separator: " | ")
            }
        }
        return registered
        #else
        return false
        #endif
    }

    /// For tests and support: whether the request path is set up.
    var diagnostics: String {
        "registered=\(registered) attempted=\(registrationAttempted) submitted=\(submitted)" + (registrationNote.map { " note=\($0)" } ?? "")
    }
    private var registrationNote: String?

    /// Requests background time when transfers are waiting. Called whenever
    /// the transfer lists change; iOS accepts requests only from the foreground.
    func workStarted() {
        #if os(iOS)
        guard #available(iOS 26.0, *), task == nil, !submitted, let model, hasWork(model),
              UIApplication.shared.applicationState != .background else { return }
        let identifier = Self.identifierPrefix + "." + UUID().uuidString.prefix(8)
        guard register(identifier: identifier) else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Files & Backups transfers", subtitle: subtitle(model))
        request.strategy = .queue
        do {
            try BGTaskScheduler.shared.submit(request)
            submitted = true
            lastSubmitError = nil
        } catch {
            lastSubmitError = error.localizedDescription
            // Not available now (for example Low Power Mode): transfers pause
            // in the background and continue when the app is reopened.
            submitted = false
        }
        #endif
    }

    func update(uploads: [TransferJob], downloads: [DownloadJob]) {
        #if os(iOS)
        guard #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask, let model else { return }
        let (done, total) = Self.progress(uploads: uploads, downloads: downloads)
        // Report kilobytes so large transfers fit the progress counters.
        task.progress.totalUnitCount = max(1, total / 1024)
        task.progress.completedUnitCount = min(task.progress.totalUnitCount, done / 1024)
        task.updateTitle("Files & Backups transfers", subtitle: subtitle(model))
        if !hasWork(model) { finish(success: true) }
        #endif
    }

    static func activeUploads(_ jobs: [TransferJob]) -> [TransferJob] {
        jobs.filter { [.queued, .transferring, .verifying].contains($0.state) }
    }

    static func activeDownloads(_ jobs: [DownloadJob]) -> [DownloadJob] {
        jobs.filter { [.queued, .transferring].contains($0.state) }
    }

    static func progress(uploads: [TransferJob], downloads: [DownloadJob]) -> (done: Int64, total: Int64) {
        let up = activeUploads(uploads), down = activeDownloads(downloads)
        return (up.reduce(0) { $0 + $1.committedBytes } + down.reduce(0) { $0 + $1.receivedBytes },
                up.reduce(0) { $0 + $1.totalBytes } + down.reduce(0) { $0 + $1.totalBytes })
    }

    private func hasWork(_ model: AppModel) -> Bool {
        !Self.activeUploads(model.jobs).isEmpty || !Self.activeDownloads(model.downloads).isEmpty
    }

    private func subtitle(_ model: AppModel) -> String {
        let up = Self.activeUploads(model.jobs).count, down = Self.activeDownloads(model.downloads).count
        var parts: [String] = []
        if up > 0 { parts.append("\(up) upload\(up == 1 ? "" : "s")") }
        if down > 0 { parts.append("\(down) download\(down == 1 ? "" : "s")") }
        return (parts.isEmpty ? "Finishing" : parts.joined(separator: ", ")) + " · fastest with the app open"
    }

    #if os(iOS)
    @available(iOS 26.0, *)
    private func began(_ newTask: BGContinuedProcessingTask) {
        task = newTask
        submitted = false
        keepsRunningInBackground = true
        newTask.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                await self.model?.backgroundTimeExpired()
                self.finish(success: false)
            }
        }
        guard let model else { return finish(success: false) }
        update(uploads: model.jobs, downloads: model.downloads)
    }

    private func finish(success: Bool) {
        guard #available(iOS 26.0, *), let current = task as? BGContinuedProcessingTask else { return }
        task = nil
        keepsRunningInBackground = false
        current.setTaskCompleted(success: success)
    }
    #endif
}
