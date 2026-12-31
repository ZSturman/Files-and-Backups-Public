import Foundation

/// What a location's disk holds, by use. Generic shares report only total and
/// free space; Home Services 1.7+ also reports each managed area, its owner,
/// and the Files/Backups allocations set by the owner.
public struct StorageUsage: Hashable, Sendable {
    public enum Policy: String, Hashable, Sendable {
        /// New data is refused once the limit is reached.
        case rejectWhenFull = "reject_when_full"
        /// The oldest data is removed to make room (backups, recordings).
        case deleteOldest = "delete_oldest"
        /// Removed automatically after a fixed time (Trash).
        case expires
        /// Space the server keeps free or holds for in-flight work.
        case reserved
        /// Data the server does not manage (other folders on the disk).
        case unmanaged
        case unknown
    }

    public struct Category: Identifiable, Hashable, Sendable {
        public var id: String
        public var name: String
        /// The app or service that writes this data, e.g. "files-backups".
        public var owner: String?
        public var usedBytes: Int64?
        public var limitBytes: Int64?
        public var policy: Policy
        public var detail: String?
        public var parts: [Category]

        public init(id: String, name: String, owner: String? = nil, usedBytes: Int64?, limitBytes: Int64? = nil,
                    policy: Policy = .unknown, detail: String? = nil, parts: [Category] = []) {
            self.id = id
            self.name = name
            self.owner = owner
            self.usedBytes = usedBytes
            self.limitBytes = limitBytes
            self.policy = policy
            self.detail = detail
            self.parts = parts
        }

        /// Written by this app (or its Mac companion) rather than another app.
        public var belongsToFilesBackups: Bool { owner?.hasPrefix("files-backups") == true }
    }

    public struct Allocation: Hashable, Sendable {
        /// nil means no limit beyond the disk itself.
        public var limitBytes: Int64?
        public var usedBytes: Int64?
        public var policy: Policy

        public init(limitBytes: Int64?, usedBytes: Int64?, policy: Policy) {
            self.limitBytes = limitBytes
            self.usedBytes = usedBytes
            self.policy = policy
        }

        public var availableBytes: Int64? {
            guard let limitBytes else { return nil }
            return max(0, limitBytes - (usedBytes ?? 0))
        }

        public var isFull: Bool { availableBytes == 0 }
    }

    public var totalBytes: Int64
    public var freeBytes: Int64
    /// When per-area sizes were last measured (nil: not measured yet).
    public var measuredAt: Date?
    public var categories: [Category]
    public var files: Allocation?
    public var backups: Allocation?
    /// Largest combined Files + Backups allocation the server accepts.
    public var allocatableBytes: Int64?

    public init(totalBytes: Int64, freeBytes: Int64, measuredAt: Date? = nil, categories: [Category] = [],
                files: Allocation? = nil, backups: Allocation? = nil, allocatableBytes: Int64? = nil) {
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.measuredAt = measuredAt
        self.categories = categories
        self.files = files
        self.backups = backups
        self.allocatableBytes = allocatableBytes
    }

    public init(capacity: StorageCapacity) {
        self.init(totalBytes: capacity.totalBytes, freeBytes: capacity.availableBytes)
    }

    public var usedBytes: Int64 { max(0, totalBytes - freeBytes) }

    public var supportsAllocations: Bool { files != nil || backups != nil }
}

/// The share of a backup allocation one repository writer must respect.
public struct BackupAllocation: Hashable, Sendable {
    public var limitBytes: Int64?
    public var usedBytes: Int64?
    public var measuredAt: Date?

    public init(limitBytes: Int64?, usedBytes: Int64?, measuredAt: Date?) {
        self.limitBytes = limitBytes
        self.usedBytes = usedBytes
        self.measuredAt = measuredAt
    }
}
