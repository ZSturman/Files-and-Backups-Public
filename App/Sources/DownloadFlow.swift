import FileCore
import SwiftUI

/// Sizes a download, checks this device's free space, asks before large
/// downloads, then queues it. Shared by the browser and the file screen.
@MainActor
@Observable
final class DownloadFlow {
    var pending: DownloadRequest?
    var preparing = false
    var message: String?
    var problem: String?
    var isBusy: Bool { preparing || pending != nil }

    func start(_ items: [RemoteItem], from connection: ConnectionProfile, model: AppModel) async {
        guard !items.isEmpty, !isBusy else { return }
        preparing = true
        problem = nil
        defer { preparing = false }
        do {
            let request = try await model.prepareDownload(items, from: connection)
            if !request.fits {
                problem = "Not enough space on this \(Self.deviceName): \(request.title) needs \(Format.bytes(request.totalBytes)) and \(Format.bytes(max(0, request.availableBytes - 500_000_000))) is free. Free up space or download less."
            } else if request.needsConfirmation {
                pending = request
            } else {
                begin(request, model: model)
            }
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func begin(_ request: DownloadRequest, model: AppModel) {
        model.startDownload(request)
        message = "Downloading \(request.title) (\(Format.bytes(request.totalBytes))) to \(request.destination.displayName). Progress is in Transfers."
        pending = nil
    }

    static var deviceName: String {
        #if os(macOS)
        "Mac"
        #else
        UIDevice.current.model
        #endif
    }

    static var backgroundNote: String {
        #if os(macOS)
        "It keeps going while the app is open."
        #else
        BackgroundTransfers.isAvailable
            ? "It continues in the background and is fastest with the app open."
            : "It pauses if you leave the app and continues when you return."
        #endif
    }
}

extension View {
    func downloadConfirmation(_ flow: DownloadFlow, model: AppModel) -> some View {
        alert(
            "Download \(flow.pending.map { Format.bytes($0.totalBytes) } ?? "")?",
            isPresented: Binding(get: { flow.pending != nil }, set: { if !$0 { flow.pending = nil } }),
            presenting: flow.pending
        ) { request in
            Button("Download") { flow.begin(request, model: model) }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("\(request.title): \(request.fileCount) file\(request.fileCount == 1 ? "" : "s") to \(request.destination.displayName). This \(DownloadFlow.deviceName) has \(Format.bytes(request.availableBytes)) free, about \(Format.bytes(max(0, request.availableBytes - request.totalBytes))) afterward. \(DownloadFlow.backgroundNote)")
        }
    }
}
