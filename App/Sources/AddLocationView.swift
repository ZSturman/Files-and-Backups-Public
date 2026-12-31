import FileCore
import FileCoreSMB
import Network
import SwiftUI

/// Add a location: pick something found on this network, check a Tailscale
/// device, set one up by hand, or pair a Raspberry Pi with a code.
struct AddLocationView: View {
    @Environment(\.dismiss) private var dismiss
    /// Switches the presenting screen to another sheet (the manual form).
    let present: (StorageSheet?) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Find a location") {
                    NavigationLink {
                        NearbyLocationsView { prefill in present(.manual(prefill)) }
                    } label: {
                        option("On This Network", "Macs, PCs, NAS drives and Pis sharing files nearby", "wifi")
                    }
                    NavigationLink {
                        TailscaleLookupView(present: present)
                    } label: {
                        option("On Your Tailscale Network", "Reach your Pi or computers from anywhere", "network")
                    }
                }

                Section("Choose a type") {
                    ForEach(manualKinds) { kind in
                        Button { present(.manual(StoragePrefill(kind: kind))) } label: {
                            option(kind.displayName, manualDetail(kind), ConnectionRow.icon(for: kind))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("manual-\(kind.rawValue)")
                    }
                }

                Section {
                    Button { present(.manual(StoragePrefill(kind: .smb))) } label: {
                        option("External Drive on a Raspberry Pi", "Connect to an SMB share to browse the drive’s existing files", "externaldrive")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("addPiDrive")
                    NavigationLink {
                        FilesPiConnection().navigationTitle("Connect Your Pi")
                    } label: {
                        option("Raspberry Pi with Home Services", "Pair with a code to access managed files and backups", "qrcode.viewfinder")
                    }
                    .accessibilityIdentifier("addPi")
                } header: {
                    Text("Raspberry Pi")
                } footer: {
                    Text("Home Services is optional server software for a Raspberry Pi or Linux computer. To pair, on your Mac: Home Services Status › App Connections › Files & Backups › Generate QR Code, or Open in Files & Backups on that Mac. Turn on “Use on My Other Devices” afterward to add it to your iPhone and iPad automatically.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add a Location")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }

    private var manualKinds: [ProviderKind] {
        [.localFolder, .smb, .sftp, .webDAV, .homeServices]
    }

    private func manualDetail(_ kind: ProviderKind) -> String {
        switch kind {
        case .smb: return "Browse existing files on a shared drive, including a USB drive attached to a Pi"
        case .sftp: return "Any computer with SSH, including a Pi"
        case .webDAV: return "An HTTPS WebDAV server or NAS"
        case .homeServices: return "Home Services address and app token"
        case .localFolder:
            #if os(macOS)
            return "A folder or external disk on this Mac"
            #else
            return "A folder in Files, or a connected USB drive. No server needed"
            #endif
        }
    }

    private func option(_ title: String, _ detail: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.tint).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
    }
}

// MARK: Nearby (Bonjour)

/// Browses the local network for file services and resolves each to an address.
@MainActor
@Observable
final class NearbyBrowser {
    struct Service: Identifiable, Hashable {
        var name: String
        var kind: ProviderKind
        var type: String
        var host: String?
        var port: Int?
        var id: String { "\(type)|\(name)" }
    }

    static let types: [(String, ProviderKind)] = [
        ("_home-services._tcp", .homeServices), ("_smb._tcp", .smb), ("_sftp-ssh._tcp", .sftp),
        ("_ssh._tcp", .sftp), ("_webdavs._tcp", .webDAV),
    ]

    private(set) var services: [Service] = []
    private(set) var problem: String?
    private var browsers: [NWBrowser] = []

    func start() {
        stop()
        for (type, kind) in Self.types {
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let found = results.compactMap { result -> (String, NWEndpoint)? in
                    guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                    return (name, result.endpoint)
                }
                Task { @MainActor in self?.update(type: type, kind: kind, found: found) }
            }
            browser.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    Task { @MainActor in self?.problem = "Could not search this network: \(error.localizedDescription). Check Local Network access for Files & Backups in \(TCPProbe.settingsName)." }
                }
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    func stop() {
        browsers.forEach { $0.cancel() }
        browsers = []
    }

    private func update(type: String, kind: ProviderKind, found: [(String, NWEndpoint)]) {
        let names = Set(found.map(\.0))
        services.removeAll { $0.type == type && !names.contains($0.name) }
        for (name, endpoint) in found where !services.contains(where: { $0.type == type && $0.name == name }) {
            services.append(Service(name: name, kind: kind, type: type))
            resolve(endpoint, id: "\(type)|\(name)")
        }
        services.sort { ($0.name, $0.type) < ($1.name, $1.type) }
    }

    /// Opens a short TCP connection to learn the service's address and port.
    private func resolve(_ endpoint: NWEndpoint, id: String) {
        let connection = NWConnection(to: endpoint, using: .tcp)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if case .hostPort(let host, let port) = connection.currentPath?.remoteEndpoint {
                    var text = "\(host)"
                    if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
                    let portNumber = Int(port.rawValue)
                    Task { @MainActor in
                        guard let self, let index = self.services.firstIndex(where: { $0.id == id }) else { return }
                        self.services[index].host = text
                        self.services[index].port = portNumber
                    }
                }
                connection.cancel()
            case .failed, .waiting:
                connection.cancel()
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { connection.cancel() }
    }
}

struct NearbyLocationsView: View {
    let choose: (StoragePrefill) -> Void
    @State private var browser = NearbyBrowser()

    var body: some View {
        List {
            if let problem = browser.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Section {
                if browser.services.isEmpty {
                    HStack { ProgressView(); Text("Looking for file sharing nearby…").foregroundStyle(.secondary) }
                }
                ForEach(browser.services) { service in
                    Button {
                        let defaultPort = service.kind == .smb ? 445 : (service.kind == .sftp ? 22 : nil)
                        choose(StoragePrefill(kind: service.kind, name: service.name, host: service.host ?? "\(service.name).local",
                                              port: service.port == defaultPort ? nil : service.port,
                                              baseURL: service.kind == .homeServices || service.kind == .webDAV
                                                ? "https://\(service.host ?? service.name + ".local")\(service.port.map { ":\($0)" } ?? "")" : ""))
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: ConnectionRow.icon(for: service.kind)).foregroundStyle(.tint).frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(service.name)
                                Text("\(service.kind.displayName)\(service.host.map { " · \($0)" } ?? "")").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("Only devices that advertise file sharing appear. Turn on File Sharing (Mac), network discovery (Windows) or Samba/SSH (Pi), or use Tailscale or Set Up by Hand.")
            }
        }
        .navigationTitle("On This Network")
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }
}

// MARK: Tailscale

/// Checks which file services a device on the user's tailnet offers.
struct TailscaleLookupView: View {
    let present: (StorageSheet?) -> Void
    @State private var host = ""
    @State private var checking = false
    @State private var results: [Finding] = []
    @State private var checked = false

    struct Finding: Identifiable {
        var kind: ProviderKind
        var title: String
        var detail: String
        var available: Bool
        var prefill: StoragePrefill
        var id: String { title }
    }

    var body: some View {
        Form {
            Section {
                TextField("Device name or Tailscale address", text: $host, prompt: Text("my-pi.your-tailnet.ts.net or 100.x.y.z"))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .onSubmit { Task { await check() } }
                Button {
                    Task { await check() }
                } label: {
                    HStack { Text("Check Device"); if checking { Spacer(); ProgressView() } }
                }
                .disabled(trimmedHost.isEmpty || checking)
            } footer: {
                Text("Tailscale must be connected on this device. Find device names in the Tailscale app; Home Services needs the full name ending in .ts.net. Tailscale is only the route: the device must be awake and sharing files.")
            }
            if checked {
                Section("Found on \(trimmedHost)") {
                    ForEach(results) { finding in
                        if finding.available {
                            Button {
                                present(.manual(finding.prefill))
                            } label: {
                                Label { VStack(alignment: .leading) { Text(finding.title); Text(finding.detail).font(.caption).foregroundStyle(.secondary) } }
                                    icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                            }
                            .buttonStyle(.plain)
                        } else {
                            Label { VStack(alignment: .leading) { Text(finding.title).foregroundStyle(.secondary); Text(finding.detail).font(.caption).foregroundStyle(.secondary) } }
                                icon: { Image(systemName: "minus.circle").foregroundStyle(.secondary) }
                        }
                    }
                }
                if results.contains(where: { $0.kind == .homeServices && $0.available }) {
                    Section {
                        Text("For your Pi, the easiest way is a connection code: Home Services Status on your Mac › App Connections › Files & Backups. Choose Raspberry Pi with Home Services on the previous screen.")
                            .font(.footnote)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Tailscale")
    }

    private var trimmedHost: String {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["https://", "http://", "smb://", "sftp://"] where value.hasPrefix(prefix) { value.removeFirst(prefix.count) }
        return value.split(separator: "/").first.map(String.init) ?? value
    }

    private func check() async {
        let target = trimmedHost
        guard !target.isEmpty else { return }
        checking = true
        defer { checking = false; checked = true }
        let name = target.split(separator: ".").first.map(String.init) ?? target
        async let homeServices = Self.probeHomeServices(target)
        async let smb = Self.reachable(target, 445)
        async let ssh = Self.reachable(target, 22)
        let (hs, smbOpen, sshOpen) = await (homeServices, smb, ssh)
        results = [
            Finding(kind: .homeServices, title: "Home Services", detail: hs.detail, available: hs.found,
                    prefill: StoragePrefill(kind: .homeServices, name: name, baseURL: "https://\(target):8443")),
            Finding(kind: .smb, title: "SMB file sharing", detail: smbOpen ? "Port 445 is open" : "Not reachable on port 445",
                    available: smbOpen, prefill: StoragePrefill(kind: .smb, name: name, host: target)),
            Finding(kind: .sftp, title: "SFTP (SSH)", detail: sshOpen ? "Port 22 is open" : "Not reachable on port 22",
                    available: sshOpen, prefill: StoragePrefill(kind: .sftp, name: name, host: target)),
        ]
    }

    static func reachable(_ host: String, _ port: Int) async -> Bool {
        (try? await TCPProbe.check(host: host, port: port, timeout: 4)) != nil
    }

    static func probeHomeServices(_ host: String) async -> (found: Bool, detail: String) {
        guard let url = URL(string: "https://\(host):8443/healthz") else { return (false, "Invalid name") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        do {
            let (data, response) = try await URLSession(configuration: configuration).data(from: url)
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
                && (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["status"] as? String == "ok"
            return ok ? (true, "Responding at https://\(host):8443") : (false, "Port 8443 answered, but not as Home Services")
        } catch let error as URLError where [.serverCertificateUntrusted, .serverCertificateHasBadDate, .secureConnectionFailed, .serverCertificateHasUnknownRoot].contains(error.code) {
            return (false, "Something answered on port 8443. Use the full name ending in .ts.net so its certificate matches.")
        } catch {
            return (false, "Not found on port 8443")
        }
    }
}
