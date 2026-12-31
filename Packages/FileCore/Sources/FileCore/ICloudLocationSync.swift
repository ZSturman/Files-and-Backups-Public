import Foundation
import Security

/// Shares chosen locations with the owner's other devices through iCloud
/// Keychain: one synchronizable generic-password item per location holding
/// the profile and its secret, end-to-end encrypted by iCloud Keychain.
/// Devices signed in to the same Apple Account with iCloud Keychain on, and
/// running this app (same team and Keychain access group), receive them.
///
/// Mac folder bookmarks are device-specific and never sync.
public protocol LocationSyncStore: Sendable {
    func publish(_ profile: ConnectionProfile, secret: String?) throws
    func withdraw(_ id: UUID) throws
    /// Every location currently shared. Throws rather than returning an
    /// empty list when the Keychain cannot be read.
    func fetchAll() throws -> [SyncedLocation]
}

public struct SyncedLocation: Codable, Hashable, Sendable {
    public var profile: ConnectionProfile
    public var secret: String?
    public var updatedAt: Date

    public init(profile: ConnectionProfile, secret: String?, updatedAt: Date = Date()) {
        self.profile = profile
        self.secret = secret
        self.updatedAt = updatedAt
    }
}

public final class ICloudKeychainLocationSync: LocationSyncStore, @unchecked Sendable {
    private let service: String
    private let accessGroup: String?

    public init(service: String = "com.zacharysturman.filesbackups.synced-location", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private var baseQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    public static func syncable(_ profile: ConnectionProfile) -> Bool { profile.kind != .localFolder }

    public func publish(_ profile: ConnectionProfile, secret: String?) throws {
        guard Self.syncable(profile) else { throw FileCoreError.unsupported("folders on this Mac stay on this Mac") }
        var shared = profile
        shared.bookmark = nil
        shared.iCloudSync = true
        let data = try JSONEncoder.fileCore.encode(SyncedLocation(profile: shared, secret: secret))
        var query = baseQuery
        query[kSecAttrAccount as String] = profile.id.uuidString
        let update: [String: Any] = [kSecValueData as String: data, kSecAttrLabel as String: "Files & Backups location: \(profile.name)"]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query.merging(update) { _, new in new }
            // Synchronizable items cannot be ThisDeviceOnly.
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
    }

    public func withdraw(_ id: UUID) throws {
        var query = baseQuery
        query[kSecAttrAccount as String] = id.uuidString
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.keychain(status) }
    }

    public func fetchAll() throws -> [SyncedLocation] {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw CredentialError.keychain(status) }
        return items.compactMap { item in
            guard let data = item[kSecValueData as String] as? Data else { return nil }
            return try? JSONDecoder.fileCore.decode(SyncedLocation.self, from: data)
        }
    }
}

/// In-memory sync store for tests and UI-test isolation.
public final class InMemoryLocationSync: LocationSyncStore, @unchecked Sendable {
    private var items: [UUID: SyncedLocation] = [:]
    private let lock = NSLock()

    public init() {}

    public func publish(_ profile: ConnectionProfile, secret: String?) throws {
        var shared = profile
        shared.bookmark = nil
        shared.iCloudSync = true
        lock.withLock { items[profile.id] = SyncedLocation(profile: shared, secret: secret) }
    }

    public func withdraw(_ id: UUID) throws {
        lock.withLock { items[id] = nil }
    }

    public func fetchAll() throws -> [SyncedLocation] {
        lock.withLock { Array(items.values) }
    }
}

/// Decides how this device's saved locations change to match iCloud.
public enum LocationSyncMerge {
    public struct Plan: Equatable, Sendable {
        public var add: [SyncedLocation] = []
        public var update: [SyncedLocation] = []
        public var remove: [UUID] = []
        /// Shared from this device but gone from iCloud (withdrawn elsewhere
        /// or iCloud Keychain cleared): keep the location, stop sharing it.
        public var unshare: [UUID] = []
    }

    /// - Parameters:
    ///   - local: locations saved on this device.
    ///   - remote: locations currently shared through iCloud.
    ///   - previouslySeen: IDs this device saw in iCloud before. A synced local
    ///     location missing from iCloud is removed only if it was seen there
    ///     before (removed on another device), never because iCloud has not
    ///     delivered it yet.
    ///   - sharedFromHere: IDs this device published itself. Those are never
    ///     deleted here; they only stop being shared.
    public static func plan(local: [ConnectionProfile], localSecrets: (UUID) -> String?, remote: [SyncedLocation],
                            previouslySeen: Set<UUID>, sharedFromHere: Set<UUID> = []) -> Plan {
        var plan = Plan()
        let localByID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for item in remote {
            guard let existing = localByID[item.profile.id] else {
                plan.add.append(item)
                continue
            }
            var incoming = item.profile
            incoming.bookmark = existing.bookmark
            if existing.syncsWithICloud, incoming != existing || (item.secret != nil && item.secret != localSecrets(existing.id)) {
                plan.update.append(SyncedLocation(profile: incoming, secret: item.secret, updatedAt: item.updatedAt))
            }
        }
        let remoteIDs = Set(remote.map(\.profile.id))
        for profile in local where profile.syncsWithICloud && !remoteIDs.contains(profile.id) && previouslySeen.contains(profile.id) {
            if sharedFromHere.contains(profile.id) { plan.unshare.append(profile.id) } else { plan.remove.append(profile.id) }
        }
        return plan
    }
}
