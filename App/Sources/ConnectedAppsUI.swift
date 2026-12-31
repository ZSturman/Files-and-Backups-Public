// Connected Apps UI/runtime 1. Vendored with ConnectedAppsCore.swift; no sibling runtime dependency.
import Foundation
import Combine
import CryptoKit
import Security
import OSLog
import SwiftUI
#if canImport(ConnectedAppsCore)
import ConnectedAppsCore
#endif
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
import Darwin
#endif

@MainActor public final class ConnectedApps: ObservableObject {
    public static let shared = ConnectedApps()
    @Published public private(set) var ledger = ConnectionLedger()
    @Published public private(set) var permissionState = ConnectionPermissionState.notLoaded
    @Published public var status: String?
    @Published public var showRequests = false
    @Published public private(set) var latestResults: [String: Data] = [:]
    @Published public private(set) var resultCapabilities: [String: String] = [:]
    @Published public private(set) var resultIDs: [String: UUID] = [:]
    public var onLocalReadPublication: ((String, String, Data) -> Void)?
    public var onLocalPublicationRequested: (() -> Void)?
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private static let localGroup = "group.com.zacharysturman.connected-apps"
    private static let localTopics = [
        "better-signals": "signals.prompts.read.v1",
        "recallable": "recall.study.read.v1",
        "trackables": "trackables.today.read.v1"
    ]
    private var localWatch: DispatchSourceFileSystemObject?
    private var localProjections: [String: Date] = [:]
    private var refreshLocalTask: Task<Void, Never>?
    #endif
    public var onSummary: ((String, Data) -> Void)?
    public var onConnected: ((String) -> Void)?
    public var onDisconnected: ((String) -> Void)?
    public var onFailure: ((String, String) -> Void)?
    var onCallFailure: ((String, String, UUID, String) -> Void)?
    private var handlers: [String: (UUID, Data?) throws -> Data] = [:]
    private var asyncHandlers: [String: (UUID, Data?) async throws -> Data] = [:]
    private var descriptors: [String: ConnectionCapability] = [:]
    private var activeCalls = Set<UUID>()
    public var onResult: ((String, String, UUID, Data) -> Void)?
    @Published public private(set) var manifests: [String: ConnectedCapabilityManifest] = [:]
    @Published public private(set) var failures: [String: String] = [:]
    private var refreshTasks: [String: Date] = [:]
    private var retiredReads: [UUID: (String, String, Date, String)] = [:]
    private var summaries: Data?
    private var privateKey: Curve25519.KeyAgreement.PrivateKey?
    private var hasReadStoredLedger = false
    private var lastReadableLedger = ConnectionLedger()
    private var lastPermissionAttempt = Date.distantPast
    private var recoveryTask: Task<Void, Never>?
    private let retryDelays: [Duration]
    private var lifecycleObservers: [NSObjectProtocol] = []
    private static let log = Logger(subsystem: "com.zacharysturman.connected-apps", category: "Permissions")
    private var observer: NSObjectProtocol?
    private var seen: [UUID: Date] = [:]
    private var pendingCalls: [UUID: (String, String, Date, String)] = [:]
    // Isolated runtime fixtures inject transport and keys; production never uses these hooks.
    var testURLSender: ((URL) -> Void)?
    var testBroadcastSender: ((Data) -> Void)?
    func testReceiveBroadcast(_ data: Data) { receive(data, background: true) }
    private var isRuntimeFixture = false
    private var testReadLedger: ((URL) throws -> ConnectionLedger?)?
    private var testReadKey: (() throws -> Curve25519.KeyAgreement.PrivateKey?)?
    private static let channel = "com.zacharysturman.connected-apps.message.v1"
    private static let fixtureChannel = "com.zacharysturman.connected-apps.fixture-url.v1"
    #if os(macOS)
    private var fixtureObserver: NSObjectProtocol?
    #endif

    /// `-connectedAppsFixture <absolute folder>` in a development build starts a disposable provider
    /// identity "<appID>.fixture". Release builds ignore it.
    static func fixtureRoot(_ arguments: [String]) -> URL? {
        #if DEBUG
        guard let index = arguments.firstIndex(of: "-connectedAppsFixture"), arguments.indices.contains(index + 1) else { return nil }
        let path = arguments[index + 1]
        guard path.hasPrefix("/"), !path.contains("/..") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
        #else
        return nil
        #endif
    }

    /// A URL whose provider or recipient is a test identity.
    func addressesFixture(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, items.count == 1,
              let raw = items[0].value, let data = Data(base64Encoded: raw) else { return false }
        if items[0].name == "request" { return (try? JSONDecoder().decode(ConnectionRequest.self, from: data))?.providerID.hasSuffix(ConnectedApp.fixtureSuffix) == true }
        return (try? JSONDecoder().decode(ConnectionMessage.self, from: data))?.recipientID.hasSuffix(ConnectedApp.fixtureSuffix) == true
    }

    /// Whether a Connected Apps URL names this runtime as its provider (requests) or recipient (messages).
    func isAddressedToThisRuntime(_ url: URL) -> Bool {
        guard let (kind, data) = try? ConnectionWire.decode(url, for: app) else { return false }
        if kind == "request" { return (try? JSONDecoder().decode(ConnectionRequest.self, from: data))?.providerID == app.id }
        return (try? JSONDecoder().decode(ConnectionMessage.self, from: data))?.recipientID == app.id
    }
    public let app: ConnectedApp
    private let file: URL
    private let isolated: Bool
    public var capabilities: [ConnectionCapability] {
        var result: [ConnectionCapability] = app.id == "home-page" ? [] : [.summary, .manifest]
        result += descriptors.values.sorted { $0.id < $1.id }
        return result
    }
    public var supported: Set<String> { Set(capabilities.map(\.id)) }
    public var identityCode: String {
        guard let privateKey else { return "Unavailable" }
        return ConnectionGrant(peerID: app.id, publicKey: privateKey.publicKey.rawRepresentation, capabilities: []).verificationCode
    }
    private init() {
        retryDelays = [.seconds(1), .seconds(3), .seconds(8), .seconds(15), .seconds(30)]
        let bundle = (Bundle.main.bundleIdentifier ?? "").lowercased()
        let id: String
        if bundle.contains("homepage") { id = "home-page" }
        else if bundle.contains("betterworkspace") { id = "better-workspace" }
        else if bundle.contains("checkin2") || bundle.contains("bettersignals") { id = "better-signals" }
        else if bundle.contains("recallable") { id = "recallable" }
        else if bundle.contains("habittap") || bundle.contains("trackables") { id = "trackables" }
        else if bundle.contains("contentmanager") { id = "content-manager" }
        else if bundle.contains("cameramonitor") { id = "camera-monitor" }
        else if bundle.contains("filesbackups") { id = "files-backups" }
        else { id = "unknown" }
        let process = ProcessInfo.processInfo
        let fixtureRoot = Self.fixtureRoot(process.arguments)
        let runtimeID = fixtureRoot != nil && id != "unknown" ? id + ConnectedApp.fixtureSuffix : id
        app = ConnectedApp.named(runtimeID) ?? .init(runtimeID, "Unsupported application", "unsupported")
        let underTest = NSClassFromString("XCTestCase") != nil || process.environment["XCTestConfigurationFilePath"] != nil
        if let fixtureRoot {
            // A disposable provider: its own identity, ledger and Keychain items, never the real ones.
            isolated = id == "unknown" || underTest
            file = fixtureRoot.appendingPathComponent("ConnectedApps/" + runtimeID + "/permissions-v1.json")
        } else {
            isolated = id == "unknown" || underTest
                || process.arguments.contains { arg in ["uitest", "fixture", "acceptance", "isolated", "--state-directory", "--bridge-test-id"].contains { arg.lowercased().contains($0) } }
            file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ConnectedApps/" + id + "/permissions-v1.json")
        }
        guard !isolated else { return }
        refreshPermissions()
        publishIdentity()
        verifyAttestedGrants()
        observePermissionLifecycle()
        #if os(macOS)
        observer = DistributedNotificationCenter.default().addObserver(forName: .init(Self.channel), object: nil, queue: .main) { [weak self] note in
            guard let raw = note.object as? String, raw.utf8.count <= 100000, let data = Data(base64Encoded: raw) else { return }
            Task { @MainActor in self?.receive(data, background: true) }
        }
        #if DEBUG
        // Requests and replies involving a test identity travel here instead of a URL, which would open
        // the real app (it shares the URL scheme). Each runtime handles only what's addressed to it.
        fixtureObserver = DistributedNotificationCenter.default().addObserver(forName: .init(Self.fixtureChannel), object: nil, queue: .main) { [weak self] note in
            guard let raw = note.object as? String, raw.utf8.count <= 100000, let url = URL(string: raw) else { return }
            Task { @MainActor in
                guard let self, url.scheme == self.app.scheme, self.isAddressedToThisRuntime(url) else { return }
                _ = self.handle(url)
            }
        }
        #endif
        #endif
    }

    init(testingApp: ConnectedApp, file: URL, privateKey: Curve25519.KeyAgreement.PrivateKey,
         readLedger: ((URL) throws -> ConnectionLedger?)? = nil,
         readKey: (() throws -> Curve25519.KeyAgreement.PrivateKey?)? = nil, retryDelays: [Duration] = [],
         identityDirectory: TestIdentityDirectory? = nil, identityCheckInterval: Double? = nil) throws {
        app = testingApp; self.file = file; self.retryDelays = retryDelays
        if let identityCheckInterval { identityCheckBase = identityCheckInterval; identityCheckDelay = identityCheckInterval }
        isolated = false; isRuntimeFixture = true
        testReadLedger = readLedger; testReadKey = readKey ?? { privateKey }
        testIdentityDirectory = identityDirectory
        refreshPermissions()
        publishIdentity()
        verifyAttestedGrants()
    }

    private func observePermissionLifecycle() {
        func observe(_ center: NotificationCenter, _ name: Notification.Name, retry: Bool) {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    if retry { self?.permissionsMayBeAccessible() }
                    else { self?.permissionsMayBeProtected() }
                }
            })
        }
        #if os(macOS)
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification, retry: true)
        observe(workspace, NSWorkspace.didWakeNotification, retry: true)
        observe(workspace, NSWorkspace.screensDidWakeNotification, retry: true)
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification, retry: false)
        observe(workspace, NSWorkspace.willSleepNotification, retry: false)
        observe(workspace, NSWorkspace.screensDidSleepNotification, retry: false)
        observe(.default, NSApplication.didBecomeActiveNotification, retry: true)
        #elseif os(iOS)
        observe(.default, UIApplication.protectedDataDidBecomeAvailableNotification, retry: true)
        observe(.default, UIApplication.protectedDataWillBecomeUnavailableNotification, retry: false)
        observe(.default, UIApplication.didBecomeActiveNotification, retry: true)
        #endif
    }

    func permissionsMayBeAccessible() {
        refreshPermissions()
        publishIdentity()
        resetIdentityCheck()
        verifyAttestedGrants()
        if permissionState == .temporarilyUnavailable { scheduleRecovery() }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        refreshLocalProviderReads()
        onLocalPublicationRequested?()
        #endif
    }

    func permissionsMayBeProtected() {
        privateKey = nil
        // Check the actual resources. Display sleep and storage protection can differ.
        refreshPermissions()
        privateKey = nil
    }

    /// Called by lifecycle events and by a consumer's existing reconciliation pass.
    /// Failed background requests share a cooldown so they cannot drive a retry loop.
    public func refreshPermissions(force: Bool = true) {
        guard !isolated else { return }
        _ = try? synchronizePermissions(force: force)
    }

    private func scheduleRecovery() {
        guard recoveryTask == nil, !retryDelays.isEmpty else { return }
        recoveryTask = Task { [weak self, retryDelays] in
            for delay in retryDelays {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, self.permissionState == .temporarilyUnavailable else { break }
                self.refreshPermissions()
                #if os(iOS) && !targetEnvironment(macCatalyst)
                if self.permissionState.problem == nil {
                    self.refreshLocalProviderReads()
                    self.onLocalPublicationRequested?()
                }
                #endif
            }
            self?.recoveryTask = nil
        }
    }

    private var keyQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.zacharysturman.connected-apps.v1",
         kSecAttrAccount as String: app.id]
    }

    private func readExistingKey() throws -> Curve25519.KeyAgreement.PrivateKey? {
        if let testReadKey { return try testReadKey() }
        var read = keyQuery
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        #if os(macOS)
        // A Keychain access prompt (e.g. after the app's signature changed) would block the main thread
        // at launch, possibly on another display or with no window at all (a widget-launched app).
        // While the app isn't active, fail instead: the read is deferred like a locked Keychain and
        // retried; once the owner brings the app forward, macOS may ask with the app in view.
        if !NSApplication.shared.isActive { read[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
        #endif
        var value: CFTypeRef?
        let result = SecItemCopyMatching(read as CFDictionary, &value)
        switch result {
        case errSecSuccess:
            guard let data = value as? Data else { throw ConnectionFailure.invalidPermissions }
            return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data)
        case errSecItemNotFound: return nil
        case errSecInteractionNotAllowed, errSecNotAvailable:
            Self.log.error("Connected Apps Keychain read deferred (OSStatus \(result)).")
            throw ConnectionFailure.permissionsUnavailable
        default:
            Self.log.error("Connected Apps Keychain read failed (OSStatus \(result)).")
            throw ConnectionFailure.invalidPermissions
        }
    }

    private func key(createIfMissing: Bool = true) throws -> Curve25519.KeyAgreement.PrivateKey {
        if let privateKey { return privateKey }
        guard !isolated else { throw ConnectionFailure.storage }
        do {
            if let loaded = try readExistingKey() { privateKey = loaded; return loaded }
        } catch {
            markPermissionsUnavailable(error, resource: "Keychain")
            throw permissionState.problem ?? ConnectionFailure.storage
        }
        guard createIfMissing else { throw ConnectionFailure.denied }
        // Missing keys never silently reset existing pairings.
        guard !ledger.requiresExistingKey else { throw ConnectionFailure.changedIdentity }
        let created = Curve25519.KeyAgreement.PrivateKey()
        var write = keyQuery
        write[kSecValueData as String] = created.rawRepresentation
        write[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let result = SecItemAdd(write as CFDictionary, nil)
        if result == errSecInteractionNotAllowed || result == errSecNotAvailable {
            markPermissionsUnavailable(ConnectionFailure.permissionsUnavailable, resource: "Keychain")
            throw ConnectionFailure.permissionsUnavailable
        }
        guard result == errSecSuccess else { throw ConnectionFailure.storage }
        privateKey = created; return created
    }

    @discardableResult private func commit(_ next: ConnectionLedger, replacing expected: ConnectionLedger? = nil) -> Bool {
        guard !isolated else { return false }
        do {
            try next.save(file, replacing: expected ?? ledger)
            hasReadStoredLedger = true
            if next.requiresExistingKey, privateKey == nil { refreshPermissions() }
            else { applyReadableLedger(next) }
            return true
        } catch {
            refreshPermissions()
            status = error.localizedDescription
            return false
        }
    }

    @discardableResult private func synchronizePermissions(force: Bool = false, requireIdentity: Bool = true) throws -> ConnectionLedger {
        guard !isolated else { throw ConnectionFailure.storage }
        if !force, requireIdentity, let problem = permissionState.problem,
           Date().timeIntervalSince(lastPermissionAttempt) < 30 { throw problem }
        lastPermissionAttempt = .now
        let current: ConnectionLedger
        do {
            let stored: ConnectionLedger?
            if let testReadLedger { stored = try testReadLedger(file) }
            else { stored = try ConnectionLedger.readStored(file) }
            if stored != nil { hasReadStoredLedger = true }
            else if hasReadStoredLedger { throw ConnectionFailure.invalidPermissions }
            current = stored ?? .init()
        } catch {
            markPermissionsUnavailable(error, resource: "ledger")
            throw permissionState.problem ?? ConnectionFailure.storage
        }
        if current.requiresExistingKey, privateKey == nil {
            do {
                guard let loaded = try readExistingKey() else { throw ConnectionFailure.changedIdentity }
                privateKey = loaded
            } catch {
                markPermissionsUnavailable(error, resource: "Keychain")
                // A readable ledger still permits a strictly local denial or revocation.
                if !requireIdentity { return current }
                throw permissionState.problem ?? ConnectionFailure.storage
            }
        }
        applyReadableLedger(current)
        return current
    }

    private func applyReadableLedger(_ current: ConnectionLedger) {
        if permissionState.problem != nil {
            Self.log.notice("Connected Apps permissions recovered.")
            if status == permissionState.problem?.localizedDescription { status = nil }
        }
        for grant in lastReadableLedger.received where !current.received.contains(grant) {
            clearResults(from: grant.peerID)
        }
        lastReadableLedger = current
        if current != ledger { ledger = current }
        let state: ConnectionPermissionState = current.granted.isEmpty && current.received.isEmpty ? .noApprovals : .loaded
        if state != permissionState { permissionState = state }
    }

    // MARK: Request presentation

    /// Shows pending requests: a sheet on iPhone and iPad (via `.connectedApps()`), and on the Mac a
    /// window of its own, so menu-bar apps without an open window still show the dialog.
    public func presentRequests() {
        guard ledger.hasPendingIncoming() else { return }
        showRequests = true
        #if os(macOS)
        if requestsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ConnectionRequestsContent()))
            window.title = "Connected Apps"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.level = .floating
            // Show on whichever Space the owner is using, including over a full-screen app;
            // otherwise a background provider's dialog can open where nobody sees it.
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            requestsWindow = window
        }
        // Cooperative activation: never steal keyboard focus from what the owner is typing.
        NSApp.activate()
        if let window = requestsWindow { Self.place(window) }
        requestsWindow?.orderFrontRegardless()
        requestsWindow?.makeKey()
        if !NSApp.isActive { NSApp.requestUserAttention(.criticalRequest) }
        #endif
    }

    func dismissRequestsIfDone() {
        guard !ledger.hasPendingIncoming() else { return }
        showRequests = false
        #if os(macOS)
        requestsWindow?.close(); requestsWindow = nil
        #endif
    }

    #if os(macOS)
    private var requestsWindow: NSWindow?
    #endif
    private var identityCheck: Task<Void, Never>?
    /// Seconds before the next recheck: 30 s doubling to 30 min, so a connection that can never be
    /// confirmed (a source without the entitlement, or one waiting for manual codes) costs almost nothing.
    private(set) var identityCheckDelay: Double = 30
    private var identityCheckBase: Double = 30
    private static let identityCheckLimit: Double = 1800
    var hasScheduledIdentityCheck: Bool { identityCheck != nil }
    private func scheduleIdentityCheck() {
        guard identityCheck == nil, !isRuntimeFixture || identityCheckBase < 30 else { return }
        let delay = identityCheckDelay
        identityCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.identityCheck = nil
            self.identityCheckDelay = min(self.identityCheckDelay * 2, Self.identityCheckLimit)
            self.directoryCache = [:]
            self.verifyAttestedGrants()
        }
    }
    /// Launch, activation, unlock and a newly received grant start the backoff again.
    private func resetIdentityCheck() {
        identityCheck?.cancel(); identityCheck = nil
        identityCheckDelay = identityCheckBase
    }
    private var lastPresented: [String: Date] = [:]
    private var directoryCache: [String: (key: Data?, at: Date)] = [:]

    // MARK: Identity directory

    /// Apps signed by the same developer team publish their public identity key as a data-protection
    /// Keychain item in a shared access group. macOS and iOS let only apps whose code signature carries
    /// that access group read or write it, so a key found there is that app's genuine key on this
    /// device. It replaces manual code comparison; consent stays with the source app, and a key that
    /// differs from a pinned grant is still a changed identity. Stale items from uninstalled apps can't
    /// be used: messages still have to be produced with the matching private key.
    public static let identityAccessGroup = (Bundle.main.object(forInfoDictionaryKey: "ConnectedAppsKeychainGroup") as? String)
        ?? "MF8J7AY2X3.com.zacharysturman.connected-apps"
    private static let identityService = "com.zacharysturman.connected-apps.identity"

    private struct IdentityRecord: Codable {
        var version = 1
        let appID: String
        let publicKey: Data
        let platform: String
        let updatedAt: Date
    }

    /// Tests replace the Keychain with an in-memory directory shared between runtimes.
    final class TestIdentityDirectory { var records: [String: Data] = [:]; init() {} }
    private var testIdentityDirectory: TestIdentityDirectory?

    private func identityQuery(_ appID: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: Self.identityService,
                                    kSecAttrAccount as String: appID,
                                    kSecAttrAccessGroup as String: Self.identityAccessGroup]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    private func readIdentity(_ appID: String) -> Data? {
        if let testIdentityDirectory { return testIdentityDirectory.records[appID] }
        guard !isolated, !isRuntimeFixture else { return nil }
        var query = identityQuery(appID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess ? value as? Data : nil
    }

    private func writeIdentity(_ data: Data) {
        if let testIdentityDirectory { testIdentityDirectory.records[app.id] = data; return }
        guard !isolated, !isRuntimeFixture else { return }
        let query = identityQuery(app.id)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        // Missing entitlement (-34018) means this app hasn't adopted the directory yet: the code flow stays.
        if status != errSecSuccess { Self.log.notice("Connected Apps identity not published (OSStatus \(status)).") }
    }

    /// Records this app's public key so other apps of the same developer can recognize it.
    func publishIdentity() {
        guard permissionState.problem == nil, let key = try? key() else { return }
        let publicKey = key.publicKey.rawRepresentation
        if let existing = readIdentity(app.id).flatMap({ try? JSONDecoder().decode(IdentityRecord.self, from: $0) }),
           existing.appID == app.id, existing.publicKey == publicKey { return }
        #if os(macOS)
        let platform = "macOS"
        #elseif targetEnvironment(macCatalyst)
        let platform = "macCatalyst"
        #else
        let platform = "iOS"
        #endif
        guard let data = try? JSONEncoder().encode(IdentityRecord(appID: app.id, publicKey: publicKey, platform: platform, updatedAt: .now)) else { return }
        writeIdentity(data)
    }

    /// The public key another app of this developer published on this device, if any.
    public func directoryKey(for appID: String) -> Data? {
        if let cached = directoryCache[appID], Date().timeIntervalSince(cached.at) < 10 { return cached.key }
        let key = readDirectoryKey(appID)
        directoryCache[appID] = (key, .now)
        return key
    }

    /// Reads the directory now, bypassing the short cache (used where a key change is being decided).
    private func freshDirectoryKey(for appID: String) -> Data? {
        let key = readDirectoryKey(appID)
        directoryCache[appID] = (key, .now)
        return key
    }

    private func readDirectoryKey(_ appID: String) -> Data? {
        guard let data = readIdentity(appID), data.count <= 4096,
              let record = try? JSONDecoder().decode(IdentityRecord.self, from: data),
              record.version == 1, record.appID == appID, record.publicKey.count == 32 else { return nil }
        return record.publicKey
    }

    /// A request from an app whose key the identity directory confirms; it needs no code comparison.
    /// The requester's key is the one its app published, and the request proves it holds that key.
    public func isAttested(_ request: ConnectionRequest) -> Bool {
        guard directoryKey(for: request.requesterID) == request.publicKey, let key = privateKey ?? (try? self.key(createIfMissing: false)) else { return false }
        return request.hasValidProof(providerPrivateKey: key)
    }
    public func isAttested(_ grant: ConnectionGrant) -> Bool { directoryKey(for: grant.peerID) == grant.publicKey }

    /// Finishes connections left waiting for a code comparison when the directory confirms the key.
    /// While any connection waits, it checks again every 30 s, because the source may publish its
    /// identity later (an update) without this app being launched or activated.
    func verifyAttestedGrants() {
        guard permissionState.problem == nil else { return }
        if ledger.received.contains(where: { !$0.verified }) { scheduleIdentityCheck() }
        let waiting = ledger.received.filter { !$0.verified && isAttested($0) }
        guard !waiting.isEmpty else { return }
        var next = ledger
        for grant in waiting {
            guard let index = next.received.firstIndex(of: grant) else { continue }
            next.received[index].verified = true
            next.revokedSources?.remove(grant.peerID)
        }
        if commit(next) { for grant in waiting { onConnected?(grant.peerID) } }
    }

    private func markPermissionsUnavailable(_ error: Error, resource: String) {
        let underlying = error as NSError
        let temporary = (error as? ConnectionFailure) == .permissionsUnavailable || Self.isTemporarilyUnavailable(underlying)
        let state: ConnectionPermissionState = temporary ? .temporarilyUnavailable : .invalid
        guard state != permissionState else { return }
        let cause = underlying.userInfo[NSUnderlyingErrorKey] as? NSError
        Self.log.error("Connected Apps \(resource, privacy: .public) unavailable (\(underlying.domain, privacy: .public):\(underlying.code), underlying \(cause?.domain ?? "-", privacy: .public):\(cause?.code ?? 0)).")
        privateKey = nil
        for source in lastReadableLedger.received { clearResults(from: source.peerID) }
        if ledger != .init() { ledger = .init() }
        permissionState = state
        status = state.problem?.localizedDescription
        if state == .temporarilyUnavailable { scheduleRecovery() }
    }

    private static func isTemporarilyUnavailable(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileReadNoPermission.rawValue { return true }
        if error.domain == NSPOSIXErrorDomain, [EACCES, EPERM, EAGAIN, EBUSY].contains(Int32(truncatingIfNeeded: error.code)) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isTemporarilyUnavailable(underlying) }
        return false
    }

    private func clearResults(from source: String) {
        latestResults[source] = nil; resultIDs[source] = nil; resultCapabilities[source] = nil
        pendingCalls = pendingCalls.filter { $0.value.0 != source }
        manifests[source] = nil; failures[source] = nil
        retiredReads = retiredReads.filter { $0.value.0 != source }
        refreshTasks = refreshTasks.filter { !$0.key.hasPrefix(source + ":") }
    }
    public func register(_ capability: String, handler: @escaping (UUID, Data?) throws -> Data) {
        let known: [ConnectionCapability] = [.signalCatalog, .signalHistory, .createSignal]
        guard let descriptor = known.first(where: { $0.id == capability }) else { return }
        register(descriptor, handler: handler)
    }
    public func register(_ capability: ConnectionCapability, handler: @escaping (UUID, Data?) throws -> Data) {
        descriptors[capability.id] = capability; handlers[capability.id] = handler
    }
    public func registerAsync(_ capability: ConnectionCapability, handler: @escaping (UUID, Data?) async throws -> Data) {
        descriptors[capability.id] = capability; asyncHandlers[capability.id] = handler
    }
    /// Metadata uses an existing summary grant; it never grants data or mutation access.
    public func discover(_ grant: ConnectionGrant) { call(grant, capability: "capabilities.read.v1", body: nil) }
    private func authorize(_ grant: ConnectionGrant, capability: String, supported: Set<String>, publicKey: Data) throws {
        if capability == "capabilities.read.v1", grant.capabilities.contains("summary.read.v1") {
            try grant.authorize("summary.read.v1", supported: supported, publicKey: publicKey)
        } else { try grant.authorize(capability, supported: supported, publicKey: publicKey) }
    }
    /// Only silent native transport is used for automatic reconciliation. No app is launched.
    public func reconcile(_ grant: ConnectionGrant, capabilities: [String], body: Data? = nil, now: Date = .now) {
        expirePending(now: now)
        for capability in capabilities where grant.capabilities.contains(capability) {
            let scope = callScope(peerID: grant.peerID, capability: capability, body: body)
            guard now.timeIntervalSince(refreshTasks[scope] ?? .distantPast) >= 60,
                  !pendingCalls.values.contains(where: { $0.3 == scope }) else { continue }
            refreshTasks[scope] = now
            call(grant, capability: capability, body: body, background: true)
        }
    }
    private func resolveReadScope(_ scope: String) {
        for (id, call) in pendingCalls where call.3 == scope && call.1.hasSuffix(".read.v1") {
            retiredReads[id] = call
            pendingCalls[id] = nil
        }
    }
    private func callScope(peerID: String, capability: String, body: Data?) -> String {
        peerID + ":" + capability + ":" + SHA256.hash(data: body ?? Data()).map { String(format: "%02x", $0) }.joined()
    }
    func resetReadBackoff(for source: String) {
        refreshTasks = refreshTasks.filter { !$0.key.hasPrefix(source + ":") }
        for (id, call) in pendingCalls where call.0 == source && call.1.hasSuffix(".read.v1") {
            retiredReads[id] = call
            pendingCalls[id] = nil
        }
    }

    public func expirePending(now: Date = .now) {
        retiredReads = retiredReads.filter { $0.value.2 > now }
        for (id, call) in pendingCalls where call.2 <= now {
            pendingCalls[id] = nil
            let text = call.1.hasSuffix(".read.v1")
                ? "No response from the source. Showing last received data; read again when it is available."
                : "No save receipt from the source. The outcome is unknown; reload or retry the same action."
            failures[call.0] = text
            onCallFailure?(call.0, call.1, id, text)
            onFailure?(call.0, text)
        }
    }
    public func showIdentity() {
        do { try synchronizePermissions(force: true); _ = try key(); status = "App verification code: \(identityCode)" }
        catch { status = error.localizedDescription }
    }
    public func request(_ peer: ConnectedApp, capabilities: [String] = ["summary.read.v1"]) {
        do {
            try synchronizePermissions(force: true)
            let key = try key()
            var request = ConnectionRequest(requesterID: app.id, providerID: peer.id,
                publicKey: key.publicKey.rawRepresentation, capabilities: capabilities)
            // Prove possession of our key to a provider of the same developer, so it can trust the request.
            if let providerKey = directoryKey(for: peer.id) { try? request.prove(with: key, providerKey: providerKey) }
            var next = ledger
            next.outgoing.removeAll { $0.providerID == peer.id || $0.expiresAt <= .now }
            next.outgoing.append(request)
            guard commit(next) else { return }
            status = directoryKey(for: peer.id) != nil
                ? "Asking \(peer.name). Choose Allow in the dialog there."
                : "Compare request code \(request.verificationCode) in \(peer.name) before allowing access."
            open(try ConnectionWire.url(request, kind: "request", destination: peer))
        } catch { status = error.localizedDescription }
    }
    @discardableResult public func handle(_ url: URL) -> Bool {
        guard url.host == "connected-apps" else { return false }
        do {
            let (kind, data) = try ConnectionWire.decode(url, for: app)
            guard !isolated else { throw ConnectionFailure.storage }
            if kind == "request" {
                try synchronizePermissions(force: true)
                let request = try JSONDecoder().decode(ConnectionRequest.self, from: data)
                var next = ledger
                try next.enqueue(request, providerID: app.id, supported: supported)
                // One prompt per requester at a time: repeated requests don't stack dialogs.
                let recent = lastPresented[request.requesterID].map { Date().timeIntervalSince($0) < 10 } ?? false
                if commit(next), !recent {
                    lastPresented[request.requesterID] = .now
                    presentRequests()
                }
            } else { receive(data, background: false) }
        } catch { status = error.localizedDescription }
        return true
    }
    public func approve(_ request: ConnectionRequest, selection: Set<String>) {
        do {
            try synchronizePermissions(force: true)
            let key = try key()
            let reply = try ConnectionMessage(senderID: app.id, recipientID: request.requesterID, privateKey: key,
                peerKey: request.publicKey, payload: .init(id: request.id, kind: "grant", capabilities: selection))
            var next = ledger
            try next.approve(request, selection: selection, providerID: app.id, supported: supported)
            guard commit(next), let peer = ConnectedApp.named(request.requesterID) else { return }
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if let directory = localDirectory(), peer.id == "home-page", let topic = Self.localTopics[app.id] {
                try? FileManager.default.removeItem(at: localFile(directory, source: app.id, topic: "revoke"))
                if !selection.contains(topic) {
                    try? FileManager.default.removeItem(at: localFile(directory, source: app.id, topic: topic))
                }
                onLocalPublicationRequested?()
            }
            #endif
            status = isAttested(request) ? "Allowed. Returning to \(peer.name)…"
                : "Source verification code: \(identityCode). Compare it in \(peer.name) to finish pairing."
            dismissRequestsIfDone()
            open(try ConnectionWire.url(reply, kind: "message", destination: peer))
        } catch { status = error.localizedDescription }
    }
    public func deny(_ request: ConnectionRequest) {
        guard let current = try? synchronizePermissions(force: true, requireIdentity: false), current.incoming.contains(request) else { return }
        var next = current; next.incoming.removeAll { $0.id == request.id }
        guard commit(next, replacing: current) else { return }
        dismissRequestsIfDone()
        status = request.expiresAt <= .now ? "Expired request removed." : "Request denied. Existing approved access is unchanged."
        guard request.expiresAt > .now, let peer = ConnectedApp.named(request.requesterID),
              let key = try? key(), let message = try? ConnectionMessage(senderID: app.id, recipientID: request.requesterID,
                privateKey: key, peerKey: request.publicKey, payload: .init(id: request.id, kind: "denied")),
              let url = try? ConnectionWire.url(message, kind: "message", destination: peer) else { return }
        open(url)
    }
    /// Clears requests that expired while the app was closed. Grants are untouched.
    public func removeExpiredRequests() {
        guard (try? synchronizePermissions()) != nil else { return }
        let next = ledger.removingExpiredRequests()
        if next != ledger { commit(next) }
    }
    public func verify(_ grant: ConnectionGrant) {
        guard (try? synchronizePermissions(force: true)) != nil else { return }
        var next = ledger
        guard let index = next.received.firstIndex(of: grant) else { return }
        next.received[index].verified = true
        next.revokedSources?.remove(grant.peerID)
        if commit(next) {
            onConnected?(grant.peerID); status = "Connected. Choose Read now to get current data."
            refreshLocalProviderReads()
        }
    }
    public func revoke(_ grant: ConnectionGrant, incoming: Bool) {
        guard let current = try? synchronizePermissions(force: true, requireIdentity: false) else { return }
        let grants = incoming ? current.granted : current.received
        guard grants.contains(where: { $0.peerID == grant.peerID && $0.publicKey == grant.publicKey }) else { return }
        var next = current
        if incoming {
            next.granted.removeAll { $0.peerID == grant.peerID }
            next.incoming.removeAll { $0.requesterID == grant.peerID }
        } else {
            next.removeReceivedGrant(from: grant.peerID)
            next.outgoing.removeAll { $0.providerID == grant.peerID }
        }
        guard commit(next, replacing: current) else { return }
        if !incoming {
            latestResults[grant.peerID] = nil; resultIDs[grant.peerID] = nil; resultCapabilities[grant.peerID] = nil
            onDisconnected?(grant.peerID)
        }
        // Local revocation succeeds even when Keychain or the peer is unavailable.
        if let key = try? key(createIfMissing: false),
           let message = try? ConnectionMessage(senderID: app.id, recipientID: grant.peerID,
                privateKey: key, peerKey: grant.publicKey, payload: .init(kind: "revoke")) { broadcast(message) }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if incoming, grant.peerID == "home-page", let directory = localDirectory(), let topic = Self.localTopics[app.id] {
            try? FileManager.default.removeItem(at: localFile(directory, source: app.id, topic: topic))
            if let key = try? key(createIfMissing: false),
               let message = try? ConnectionMessage(senderID: app.id, recipientID: grant.peerID, privateKey: key,
                    peerKey: grant.publicKey, payload: .init(kind: "revoke", lifetime: 900)) {
                writeLocal(message, topic: "revoke", in: directory)
            }
        }
        #endif
        if incoming, grant.peerID == "home-page", Self.lacksNativeMacBroadcast, let directory = macSummaryDirectory() {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(app.id + ".summary.json"))
        }
        status = incoming ? "Access revoked. Future requests are denied." : "Disconnected. Future messages will be ignored."
    }
    public func read(_ grant: ConnectionGrant) { call(grant, capability: "summary.read.v1", body: nil) }
    public func call(_ grant: ConnectionGrant, capability: String, body: Data?, requestID: UUID = UUID(), background: Bool = false) {
        do {
            try synchronizePermissions(force: !background)
            guard let current = ledger.received.first(where: { $0.peerID == grant.peerID }) else { throw ConnectionFailure.denied }
            guard current.publicKey == grant.publicKey else { throw ConnectionFailure.changedIdentity }
            try authorize(current, capability: capability, supported: current.capabilities, publicKey: current.publicKey)
            guard let peer = ConnectedApp.named(grant.peerID) else { throw ConnectionFailure.invalidMessage }
            let payload = ConnectionPayload(id: requestID, kind: "call", capability: capability, data: body)
            let message = try ConnectionMessage(senderID: app.id, recipientID: peer.id, privateKey: key(createIfMissing: false), peerKey: grant.publicKey, payload: payload)
            pendingCalls = pendingCalls.filter { $0.value.2 > .now }
            let replyBy = background && capability.hasSuffix(".read.v1") ? Date().addingTimeInterval(25) : payload.expiresAt
            pendingCalls[payload.id] = (peer.id, capability, replyBy, callScope(peerID: peer.id, capability: capability, body: body))
            failures[peer.id] = nil
            if background { broadcast(message) }
            else { open(try ConnectionWire.url(message, kind: "message", destination: peer)) }
        } catch {
            failures[grant.peerID] = error.localizedDescription
            status = error.localizedDescription
            onCallFailure?(grant.peerID, capability, requestID, error.localizedDescription)
            onFailure?(grant.peerID, error.localizedDescription)
        }
    }
    /// Called by the source's existing summary builder, independently of legacy broadcast opt-in.
    public func publish(_ data: Data) {
        guard data.count <= 32768, !isolated else { return }
        summaries = data
        do { try synchronizePermissions() } catch { status = error.localizedDescription; return }
        for grant in ledger.granted where grant.capabilities.contains("summary.read.v1") {
            do {
                let message = try ConnectionMessage(senderID: app.id, recipientID: grant.peerID, privateKey: key(),
                    peerKey: grant.publicKey, payload: .init(kind: "summary", data: data))
                broadcast(message)
            } catch { status = error.localizedDescription }
        }
        publishMacSummary(data)
    }
    public func publishSummary(_ summary: String, generatedAt: Date, state: String = "normal") {
        let formatter = ISO8601DateFormatter()
        let value: [String: Any] = ["schemaVersion": 1, "sourceID": app.id, "summary": summary,
            "generatedAt": formatter.string(from: generatedAt),
            "expiresAt": formatter.string(from: generatedAt.addingTimeInterval(900)), "state": state, "items": []]
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) { publish(data) }
    }
    /// A source may push only explicitly granted read results, never a write receipt.
    public func publishRead(_ capability: String, data: Data) {
        guard capability.hasSuffix(".read.v1"), data.count <= 32768, !isolated else { return }
        do {
            try synchronizePermissions()
            for grant in ledger.granted where grant.capabilities.contains(capability) {
                let message = try ConnectionMessage(senderID: app.id, recipientID: grant.peerID, privateKey: key(), peerKey: grant.publicKey,
                    payload: .init(kind: "update", capability: capability, data: data))
                broadcast(message)
                #if os(iOS) && !targetEnvironment(macCatalyst)
                if grant.peerID == "home-page", capability == Self.localTopics[app.id], let directory = localDirectory() {
                    let publication = try ConnectionMessage(senderID: app.id, recipientID: grant.peerID, privateKey: key(),
                        peerKey: grant.publicKey, payload: .init(kind: "update", capability: capability, data: data, lifetime: 900))
                    writeLocal(publication, topic: capability, in: directory)
                }
                #endif
            }
        } catch { status = error.localizedDescription }
    }

    /// Watches the shared directory while Home Page has runtime. A resume also reads the current files.
    public func startLocalProviderReads() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard app.id == "home-page", localWatch == nil, let directory = localDirectory() else { return }
        let descriptor = openDirectory(directory)
        guard descriptor >= 0 else { return }
        let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write], queue: .main)
        watch.setCancelHandler { close(descriptor) }
        watch.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Coalesce file creation and atomic replacement into one pass.
                self.refreshLocalTask?.cancel()
                self.refreshLocalTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    self?.refreshLocalProviderReads()
                }
            }
        }
        localWatch = watch
        watch.resume()
        refreshLocalProviderReads()
        #endif
    }

    public func refreshLocalProviderReads() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard localWatch != nil, let directory = localDirectory() else { return }
        for grant in ledger.received where grant.verified {
            guard let topic = Self.localTopics[grant.peerID] else { continue }
            for channel in ["revoke", topic] {
                let url = localFile(directory, source: grant.peerID, topic: channel)
                guard let file = try? FileHandle(forReadingFrom: url) else { continue }
                defer { try? file.close() }
                guard let data = try? file.read(upToCount: 65537), data.count <= 65536 else { continue }
                receive(data, background: true, localPublication: true)
            }
        }
        #endif
    }

    public func hasRecentLocalPublication(from source: String) -> Bool {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return localProjections[source].map { Date().timeIntervalSince($0) < 900 } ?? false
        #else
        return false
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    private func localDirectory() -> URL? {
        guard !isolated, !isRuntimeFixture, app.id == "home-page" || Self.localTopics[app.id] != nil,
              let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.localGroup) else { return nil }
        let directory = group.appendingPathComponent("ProviderReadPublications-v1", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            return directory
        } catch { return nil }
    }

    private func openDirectory(_ directory: URL) -> Int32 {
        directory.withUnsafeFileSystemRepresentation { path in path.map { Darwin.open($0, O_EVTONLY | O_CLOEXEC) } ?? -1 }
    }

    private func localFile(_ directory: URL, source: String, topic: String) -> URL {
        directory.appendingPathComponent(source + "." + topic + ".json")
    }

    private func writeLocal(_ message: ConnectionMessage, topic: String, in directory: URL) {
        guard let encoded = try? JSONEncoder().encode(message), encoded.count <= 65536 else { return }
        // Each topic has one writer. Readers open either the old or new complete encrypted file.
        do {
            try encoded.write(to: localFile(directory, source: app.id, topic: topic),
                              options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { status = "Could not publish the local dashboard update." }
    }
    #endif

    // MARK: Mac summary publications
    // iPad apps and Mac Catalyst apps on a Mac can't post the native broadcast, so their summary for Home Page
    // is also written, encrypted for that grant, to the shared App Group. Home Page on the Mac watches it.
    private static let macSummaryGroup = "group.com.zacharysturman.connected-apps"
    #if os(macOS)
    private var macSummaryWatch: DispatchSourceFileSystemObject?
    private var macSummaryTask: Task<Void, Never>?
    #endif
    static var lacksNativeMacBroadcast: Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #elseif os(iOS)
        return ProcessInfo.processInfo.isiOSAppOnMac
        #else
        return false
        #endif
    }
    private func macSummaryDirectory() -> URL? {
        guard !isolated, !isRuntimeFixture,
              let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.macSummaryGroup) else { return nil }
        let directory = group.appendingPathComponent("MacSummaryPublications-v1", isDirectory: true)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); return directory } catch { return nil }
    }
    private func publishMacSummary(_ data: Data) {
        guard Self.lacksNativeMacBroadcast, app.id != "home-page",
              let grant = ledger.granted.first(where: { $0.peerID == "home-page" && $0.capabilities.contains("summary.read.v1") }),
              let directory = macSummaryDirectory(),
              let message = try? ConnectionMessage(senderID: app.id, recipientID: grant.peerID, privateKey: key(), peerKey: grant.publicKey,
                  payload: .init(kind: "update", capability: "summary.read.v1", data: data, lifetime: 900)),
              let encoded = try? JSONEncoder().encode(message), encoded.count <= 65536 else { return }
        try? encoded.write(to: directory.appendingPathComponent(app.id + ".summary.json"), options: .atomic)
    }
    /// Home Page on the Mac: watch summaries from iPad and Mac Catalyst sources and read the current files.
    public func startMacSummaryReads() {
        #if os(macOS)
        guard app.id == "home-page", macSummaryWatch == nil, let directory = macSummaryDirectory() else { return }
        let descriptor = directory.withUnsafeFileSystemRepresentation { path in path.map { Darwin.open($0, O_EVTONLY | O_CLOEXEC) } ?? -1 }
        guard descriptor >= 0 else { return }
        let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write], queue: .main)
        watch.setCancelHandler { Darwin.close(descriptor) }
        watch.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.macSummaryTask?.cancel()
                self.macSummaryTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                    self?.refreshMacSummaries()
                }
            }
        }
        macSummaryWatch = watch
        watch.resume()
        refreshMacSummaries()
        #endif
    }
    public func refreshMacSummaries() {
        #if os(macOS)
        guard macSummaryWatch != nil, let directory = macSummaryDirectory() else { return }
        for grant in ledger.received where grant.verified && grant.capabilities.contains("summary.read.v1") {
            let url = directory.appendingPathComponent(grant.peerID + ".summary.json")
            guard let file = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? file.close() }
            guard let data = try? file.read(upToCount: 65537), data.count <= 65536 else { continue }
            receive(data, background: true, localPublication: true)
        }
        #endif
    }

    private func receive(_ data: Data, background: Bool, localPublication: Bool = false) {
        do {
            guard !isolated, data.count <= 65536 else { return }
            let message = try JSONDecoder().decode(ConnectionMessage.self, from: data)
            guard message.recipientID == app.id else { return }
            try synchronizePermissions(force: !background)
            let incoming = ledger.granted.first { $0.peerID == message.senderID }
            let outgoing = ledger.received.first { $0.peerID == message.senderID }
            if background, incoming == nil, outgoing == nil { return }
            // A source that was reinstalled or recreated has a new key. It may replace the pinned one only
            // when answering a request this app sent and the OS-protected identity directory vouches for it.
            let rekeyed = !background && outgoing.map { $0.publicKey != message.publicKey } == true
                && ledger.outgoing.contains { $0.providerID == message.senderID && $0.expiresAt > .now }
                && freshDirectoryKey(for: message.senderID) == message.publicKey
            let pinned = rekeyed ? message.publicKey : (incoming?.publicKey ?? outgoing?.publicKey)
            let payload = try message.open(recipientID: app.id, privateKey: key(createIfMissing: false), pinnedKey: pinned, localPublication: localPublication)
            seen = seen.filter { $0.value > .now }
            #if os(macOS)
            if localPublication {
                guard app.id == "home-page", outgoing?.verified == true, payload.kind == "update",
                      payload.capability == "summary.read.v1" else { return }
            }
            #endif
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if localPublication {
                guard app.id == "home-page", outgoing?.verified == true,
                      let topic = Self.localTopics[message.senderID],
                      payload.kind == "revoke" || payload.capability == topic else { return }
            }
            #endif
            let pending = pendingCalls[payload.id]
            let expectedReply = ["summary", "error"].contains(payload.kind) && pending?.0 == message.senderID
                && pending?.1 == payload.capability && (pending?.2 ?? .distantPast) > .now
            guard seen[payload.id] == nil || payload.kind == "call" || expectedReply else { throw ConnectionFailure.expired }
            switch payload.kind {
            case "denied":
                guard !background, ledger.outgoing.contains(where: { $0.id == payload.id && $0.providerID == message.senderID }) else { throw ConnectionFailure.denied }
                var next = ledger; next.outgoing.removeAll { $0.id == payload.id }
                if commit(next) { status = "The source denied this request. Existing approved access is unchanged." }
            case "grant":
                guard !background, let request = ledger.outgoing.first(where: { $0.id == payload.id && $0.providerID == message.senderID }),
                      request.expiresAt > .now, let selection = payload.capabilities,
                      selection.isSubset(of: Set(request.capabilities)) else { throw ConnectionFailure.denied }
                if let outgoing, outgoing.publicKey != message.publicKey, !rekeyed { throw ConnectionFailure.changedIdentity }
                var next = ledger
                next.outgoing.removeAll { $0.id == payload.id }
                if selection.isEmpty { next.removeReceivedGrant(from: message.senderID) }
                else {
                    next.received.removeAll { $0.peerID == message.senderID }
                    // The OS-protected identity directory vouches for the sender's key, or the same pinned key
                    // was already verified: approving more access must never undo a working connection.
                    let attested = rekeyed || directoryKey(for: message.senderID) == message.publicKey
                    let alreadyVerified = outgoing?.verified == true && outgoing?.publicKey == message.publicKey
                    next.received.append(.init(peerID: message.senderID, publicKey: message.publicKey, capabilities: selection,
                                               verified: attested || alreadyVerified))
                    if attested { next.revokedSources?.remove(message.senderID) }
                }
                resetIdentityCheck()
                if commit(next) {
                    let name = ConnectedApp.named(message.senderID)?.name ?? message.senderID
                    if selection.isEmpty { status = "The source denied access." }
                    else if next.received.first(where: { $0.peerID == message.senderID })?.verified == true {
                        status = "Connected to \(name)."
                        onConnected?(message.senderID)
                        #if os(iOS) && !targetEnvironment(macCatalyst)
                        refreshLocalProviderReads()
                        #endif
                    } else { status = "Verify the source code in Connected Apps to finish pairing." }
                }
            case "call":
                if activeCalls.contains(payload.id) { return }
                if let handler = asyncHandlers[payload.capability] {
                    guard let incoming else { throw ConnectionFailure.denied }
                    try authorize(incoming, capability: payload.capability, supported: supported, publicKey: message.publicKey)
                    activeCalls.insert(payload.id)
                    Task { @MainActor in
                        let response: ConnectionPayload
                        do {
                            let result = try await handler(payload.id, payload.data)
                            guard result.count <= 32768 else { throw ConnectionFailure.invalidMessage }
                            response = .init(id: payload.id, kind: "summary", capability: payload.capability, data: result)
                        } catch {
                            response = .init(id: payload.id, kind: "error", capability: payload.capability, data: Data(error.localizedDescription.prefix(500).utf8))
                        }
                        self.activeCalls.remove(payload.id)
                        self.reply(response, to: message, background: background)
                    }
                    return
                }
                seen[payload.id] = payload.expiresAt
                let response: ConnectionPayload
                do {
                    guard let incoming else { throw ConnectionFailure.denied }
                    try authorize(incoming, capability: payload.capability, supported: supported, publicKey: message.publicKey)
                    let result: Data
                    if payload.capability == "summary.read.v1" {
                        guard let summaries else { throw ConnectionFailure.unavailable }; result = summaries
                    } else if payload.capability == "capabilities.read.v1" {
                        result = try JSONEncoder().encode(ConnectedCapabilityManifest(sourceID: app.id, capabilities: capabilities))
                    } else if let handler = handlers[payload.capability] { result = try handler(payload.id, payload.data) }
                    else { throw ConnectionFailure.denied }
                    guard result.count <= 32768 else { throw ConnectionFailure.invalidMessage }
                    response = .init(id: payload.id, kind: "summary", capability: payload.capability, data: result)
                } catch {
                    response = .init(id: payload.id, kind: "error", capability: payload.capability, data: Data(error.localizedDescription.prefix(500).utf8))
                }
                reply(response, to: message, background: background)
            case "summary", "update":
                guard let outgoing, let result = payload.data, result.count <= 32768 else { throw ConnectionFailure.denied }
                try authorize(outgoing, capability: payload.capability, supported: outgoing.capabilities, publicKey: message.publicKey)
                if let retired = retiredReads[payload.id], retired.0 == message.senderID,
                   retired.1 == payload.capability, retired.2 > .now { return }
                if payload.kind == "update" {
                    guard payload.capability.hasSuffix(".read.v1") else { throw ConnectionFailure.denied }
                    // Unparameterized source pushes satisfy only the default read scope.
                    resolveReadScope(callScope(peerID: message.senderID, capability: payload.capability, body: nil))
                } else if payload.capability != "summary.read.v1" {
                    guard let pending = pendingCalls.removeValue(forKey: payload.id), pending.0 == message.senderID,
                          pending.1 == payload.capability, pending.2 > .now else { throw ConnectionFailure.denied }
                    if payload.capability.hasSuffix(".read.v1") { resolveReadScope(pending.3) }
                } else {
                    resolveReadScope(callScope(peerID: message.senderID, capability: payload.capability, body: nil))
                }
                if payload.capability == "capabilities.read.v1" {
                    let manifest = try JSONDecoder().decode(ConnectedCapabilityManifest.self, from: result)
                    guard manifest.version == 1, manifest.sourceID == message.senderID, manifest.capabilities.count <= 32,
                          Set(manifest.capabilities.map(\.id)).count == manifest.capabilities.count,
                          manifest.capabilities.allSatisfy({ $0.id.count <= 200 && $0.title.count <= 200 && ["read", "create", "update", "delete"].contains($0.operation) }) else { throw ConnectionFailure.invalidMessage }
                    manifests[message.senderID] = manifest
                }
                failures[message.senderID] = nil
                if localPublication {
                    #if os(iOS) && !targetEnvironment(macCatalyst)
                    localProjections[message.senderID] = payload.expiresAt.addingTimeInterval(-900)
                    #endif
                    onLocalReadPublication?(message.senderID, payload.capability, result)
                } else {
                    onResult?(message.senderID, payload.capability, payload.id, result)
                }
                if payload.capability == "summary.read.v1", let call = pendingCalls[payload.id], call.0 == message.senderID && call.1 == payload.capability {
                    pendingCalls[payload.id] = nil
                }
                resultCapabilities[message.senderID] = payload.capability
                resultIDs[message.senderID] = payload.id
                latestResults[message.senderID] = result
                if payload.capability == "summary.read.v1" { onSummary?(message.senderID, result) }
                status = "Received data from \(ConnectedApp.named(message.senderID)?.name ?? message.senderID)."
            case "error":
                guard outgoing != nil, let pending = pendingCalls.removeValue(forKey: payload.id),
                      pending.0 == message.senderID, pending.1 == payload.capability, pending.2 > .now,
                      let data = payload.data, data.count <= 2000 else { throw ConnectionFailure.denied }
                status = String(decoding: data, as: UTF8.self)
                failures[message.senderID] = status
                let failure = status ?? "Source request failed."
                onCallFailure?(message.senderID, payload.capability, payload.id, failure)
                onFailure?(message.senderID, failure)
            case "revoke":
                guard incoming != nil || outgoing != nil else { return }
                var next = ledger
                next.granted.removeAll { $0.peerID == message.senderID }
                next.removeReceivedGrant(from: message.senderID)
                if commit(next) {
                    #if os(iOS) && !targetEnvironment(macCatalyst)
                    localProjections[message.senderID] = nil
                    #endif
                    latestResults[message.senderID] = nil; onDisconnected?(message.senderID); status = "The other app disconnected." }
            default: throw ConnectionFailure.invalidMessage
            }
            seen[payload.id] = payload.expiresAt
        } catch { if !background { status = error.localizedDescription } }
    }
    private func reply(_ response: ConnectionPayload, to message: ConnectionMessage, background: Bool) {
        do {
            // Re-read permissions after an async handler: revocation must prevent disclosure.
            try synchronizePermissions()
            if response.kind != "error" {
                guard let grant = ledger.granted.first(where: { $0.peerID == message.senderID }) else { return }
                try authorize(grant, capability: response.capability, supported: supported, publicKey: message.publicKey)
            }
            let reply = try ConnectionMessage(senderID: app.id, recipientID: message.senderID, privateKey: key(), peerKey: message.publicKey, payload: response)
            if background { broadcast(reply) }
            else if let peer = ConnectedApp.named(message.senderID) { open(try ConnectionWire.url(reply, kind: "message", destination: peer)) }
        } catch { status = error.localizedDescription }
    }
    private func broadcast(_ message: ConnectionMessage) {
        if let testBroadcastSender, let data = try? JSONEncoder().encode(message) { testBroadcastSender(data); return }
        guard !isRuntimeFixture else { return }
        #if os(macOS)
        guard let data = try? JSONEncoder().encode(message), data.count <= 65536 else { return }
        DistributedNotificationCenter.default().postNotificationName(.init(Self.channel), object: data.base64EncodedString(), userInfo: nil, deliverImmediately: true)
        #endif
    }
    private func open(_ url: URL) {
        if let testURLSender { testURLSender(url); return }
        guard !isRuntimeFixture else { return }
        #if DEBUG && os(macOS)
        if app.isFixture || addressesFixture(url) {
            DistributedNotificationCenter.default().postNotificationName(.init(Self.fixtureChannel), object: url.absoluteString, userInfo: nil, deliverImmediately: true)
            return
        }
        #endif
        #if os(macOS)
        // Prefer the running copy of the destination for an explicit Connected Apps URL.
        // Two signed copies with the same identifier (a TestFlight and a development build)
        // can have different Launch Services priority; the one the owner is using is running.
        if url.host == "connected-apps" {
            let handlers = Set(NSWorkspace.shared.urlsForApplications(toOpen: url).map(\.standardizedFileURL))
            var running = NSWorkspace.shared.runningApplications.filter { app in
                app.bundleURL.map { handlers.contains($0.standardizedFileURL) } ?? false
            }
            if running.count > 1 {
                // A development copy (a test build in a worktree) can run beside the installed app.
                // Send to the one installed in an Applications folder when exactly one is.
                let installed = running.filter { Self.isInstalledCopy($0.bundleURL) }
                guard installed.count == 1 else {
                    status = "Quit the duplicate destination app, then try again."
                    return
                }
                running = installed
            }
            if let bundle = running.first?.bundleURL {
                NSWorkspace.shared.open([url], withApplicationAt: bundle, configuration: .init()) { [weak self] _, error in
                    if let error { Task { @MainActor in self?.status = error.localizedDescription } }
                }
                return
            }
        }
        if !NSWorkspace.shared.open(url) { status = "Install and open the updated destination app, then try again." }
        #elseif os(iOS)
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened { Task { @MainActor in self.status = "Install and open the updated destination app, then try again." } }
        }
        #endif
    }
}

public struct ConnectedAppsSettings: View {
    @ObservedObject private var connections = ConnectedApps.shared
    public init() {}
    public var body: some View {
        Section("Connected Apps") {
            if let status = connections.status { Text(status).font(.callout).textSelection(.enabled) }
            Text("App verification code: \(connections.identityCode)").font(.caption.monospaced()).textSelection(.enabled)
            if connections.identityCode == "Unavailable" {
                Button("Show app verification code") { connections.showIdentity() }
            }
            Text("Approve access in the app that owns the data. Compare verification codes in both apps. Disconnecting stops future access; data already copied to another app remains there.")
                .font(.caption).foregroundStyle(.secondary)
            if let problem = connections.permissionState.problem {
                Text(problem.localizedDescription).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(connections.ledger.incoming) { request in
                ConnectionRequestRow(request: request)
            }
            ForEach(connections.ledger.outgoing) { request in
                Text("Waiting for \(ConnectedApp.named(request.providerID)?.name ?? request.providerID) · code \(request.verificationCode)")
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
            ForEach(connections.ledger.granted) { grant in
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(ConnectedApp.named(grant.peerID)?.name ?? grant.peerID) can access this app").font(.headline)
                    Text(grant.capabilities.sorted().joined(separator: ", ")).font(.caption)
                    Button("Revoke access", role: .destructive) { connections.revoke(grant, incoming: true) }
                }
            }
            ForEach(connections.ledger.received) { grant in
                VStack(alignment: .leading, spacing: 6) {
                    Text(ConnectedApp.named(grant.peerID)?.name ?? grant.peerID).font(.headline)
                    if !grant.verified && connections.isAttested(grant) {
                        Text("Finishing connection…").font(.caption)
                    } else if !grant.verified {
                        Text("Compare source code \(grant.verificationCode) with the code shown in the source app's Connected Apps settings.")
                            .font(.caption.monospaced()).textSelection(.enabled)
                        Button("Codes match — finish connecting") { connections.verify(grant) }
                    } else {
                        Text(grant.capabilities.sorted().joined(separator: ", ")).font(.caption)
                        if grant.capabilities.contains("summary.read.v1") {
                            Button("Read now") { connections.read(grant) }
                            Button("Discover available controls") { connections.discover(grant) }
                        }
                        if let manifest = connections.manifests[grant.peerID], let peer = ConnectedApp.named(grant.peerID) {
                            ForEach(manifest.capabilities) { capability in
                                Text("\(capability.title) · \(grant.capabilities.contains(capability.id) ? "approved" : "needs approval")").font(.caption)
                            }
                            Button("Request discovered capabilities…") { connections.request(peer, capabilities: manifest.capabilities.map(\.id)) }
                        }
                        if connections.resultCapabilities[grant.peerID] == "summary.read.v1",
                           let data = connections.latestResults[grant.peerID],
                           let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           let summary = value["summary"] as? String {
                            Text(String(summary.prefix(500))).font(.callout)
                        }
                    }
                    Button("Disconnect", role: .destructive) { connections.revoke(grant, incoming: false) }
                }
            }
            DisclosureGroup("Connect another app") {
                ForEach(ConnectedApp.catalog.filter { $0.id != connections.app.id && $0.id != "home-page" }) { app in
                    Button("Request access to \(app.name)") { connections.request(app) }
                }
            }
            Text("Only implemented capabilities are offered. Read, create, update and delete permissions are separate; new capabilities always need a new approval. Opening a source app or Shortcut follows that app's own confirmation rules.")
                .font(.caption).foregroundStyle(.secondary)
        }
        // A Form/List row must not implicitly invoke its approval/deny buttons
        // when the user taps another control in the same permission row.
        .buttonStyle(.borderless)
    }
}

private struct ConnectionRequestRow: View {
    let request: ConnectionRequest
    @ObservedObject private var connections = ConnectedApps.shared
    @State private var checkedCode = false
    @State private var selected = Set<String>()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(ConnectedApp.named(request.requesterID)?.name ?? request.requesterID) requests access").font(.headline)
            let attested = connections.isAttested(request)
            if attested {
                Text("Signed by the same developer as this app.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Request code: \(request.verificationCode)").font(.caption.monospaced()).textSelection(.enabled)
                Toggle("I checked this code in the requesting app", isOn: $checkedCode)
            }
            ForEach(request.capabilities, id: \.self) { id in
                Toggle(connections.capabilities.first { $0.id == id }?.title ?? id,
                    isOn: Binding(get: { selected.contains(id) }, set: { if $0 { selected.insert(id) } else { selected.remove(id) } }))
            }
            HStack {
                Button("Allow all requested") { connections.approve(request, selection: Set(request.capabilities)) }.disabled(!(checkedCode || attested) || request.expiresAt <= .now)
                Button("Allow selected") { connections.approve(request, selection: selected) }.disabled(!(checkedCode || attested) || selected.isEmpty || request.expiresAt <= .now)
                Button("Deny", role: .destructive) { connections.deny(request) }
            }
        }
    }
}

/// What a pending request shows: the one-step consent for apps of the same developer, otherwise the
/// full Connected Apps settings with code comparison.
struct ConnectionRequestsContent: View {
    @ObservedObject private var connections = ConnectedApps.shared
    var body: some View {
        if let request = connections.ledger.incoming.first(where: { $0.expiresAt > .now && connections.isAttested($0) }) {
            ConnectionConsentView(request: request).id(request.id)
        } else {
            NavigationStack {
                Form { ConnectedAppsSettings() }.formStyle(.grouped)
                    .navigationTitle("Connected Apps")
                    .toolbar { Button("Done") { connections.showRequests = false } }
            }.frame(minWidth: 340, minHeight: 440)
        }
    }
}

/// "Allow Home Page to use your Trackables data?" with what it may read or change, Don't Allow and Allow.
public struct ConnectionConsentView: View {
    let request: ConnectionRequest
    @ObservedObject private var connections = ConnectedApps.shared
    @State private var choosing = false
    @State private var armed = false
    @State private var selected: Set<String>
    public init(request: ConnectionRequest) {
        self.request = request
        _selected = State(initialValue: Set(request.capabilities))
    }
    private var requester: String { ConnectedApp.named(request.requesterID)?.name ?? request.requesterID }
    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label {
                Text("Allow \(requester) to use your \(connections.app.name) data?").font(.title2.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: { Image(systemName: "lock.shield").foregroundStyle(.tint) }
            VStack(alignment: .leading, spacing: 10) {
                Text("\(requester) will be able to:").font(.subheadline).foregroundStyle(.secondary)
                ForEach(request.capabilities, id: \.self) { id in
                    let capability = connections.capabilities.first { $0.id == id }
                    let label = Label(capability?.title ?? id, systemImage: capability?.operation == "read" ? "eye" : "square.and.pencil")
                    if choosing {
                        Toggle(isOn: Binding(get: { selected.contains(id) }, set: { if $0 { selected.insert(id) } else { selected.remove(id) } })) { label }
                    } else { label }
                }
            }
            Text("\(connections.app.name) keeps your data and checks every change. Review or remove this access anytime in \(connections.app.name)'s Connected Apps settings.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                if !choosing { Button("Choose…") { choosing = true } }
                Spacer()
                Button("Don't Allow", role: .cancel) { connections.deny(request) }
                    .keyboardShortcut(.cancelAction)
                // No Return shortcut, and a short pause before Allow works, so a keystroke meant for
                // another app can't grant access as the dialog appears.
                Button(choosing ? "Allow Selected" : "Allow") {
                    connections.approve(request, selection: choosing ? selected : Set(request.capabilities))
                }
                .buttonStyle(.borderedProminent)
                .disabled(!armed || (choosing && selected.isEmpty) || request.expiresAt <= .now)
            }
        }
        .padding(24)
        .frame(minWidth: 360, idealWidth: 440, maxWidth: 520)
        .task { try? await Task.sleep(for: .seconds(1)); armed = true }
    }
}

private struct ConnectedAppsModifier: ViewModifier {
    @ObservedObject private var connections = ConnectedApps.shared
    func body(content: Content) -> some View {
        content.onOpenURL { _ = connections.handle($0) }
            #if os(iOS)
            .sheet(isPresented: $connections.showRequests) { ConnectionRequestsContent() }
            #endif
            .onAppear {
                connections.removeExpiredRequests()
                if connections.ledger.hasPendingIncoming() { connections.presentRequests() }
            }
    }
}
public extension View {
    func connectedApps() -> some View { modifier(ConnectedAppsModifier()) }
}

private extension ConnectionLedger {
    var requiresExistingKey: Bool { !granted.isEmpty || !received.isEmpty || !outgoing.isEmpty }
}


#if os(macOS)
extension ConnectedApps {
    /// Centres the consent window on the screen the owner is using (the one with the pointer) and
    /// keeps it fully inside that screen's visible area. `center()` placed it partly above an
    /// external display on Dec 1, where it went unnoticed until the request expired.
    static func place(_ window: NSWindow) {
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) }) ?? NSScreen.main else { return }
        let area = screen.visibleFrame, size = window.frame.size
        var origin = NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2)
        origin.x = min(max(origin.x, area.minX), area.maxX - size.width)
        origin.y = min(max(origin.y, area.minY), area.maxY - size.height)
        window.setFrameOrigin(origin)
    }

    /// An app bundle directly inside /Applications or ~/Applications (not a build or worktree copy).
    static func isInstalledCopy(_ url: URL?) -> Bool {
        guard let parent = url?.standardizedFileURL.deletingLastPathComponent().path else { return false }
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications").standardizedFileURL.path
        return parent == "/Applications" || parent == home
    }
}
#endif
