import Foundation

/// Keeps a repository inside a size limit by removing its oldest snapshots.
///
/// Rules: only after a successful backup; only when a limit was explicitly
/// set (locally or as the Home Services Backups allocation); the newest
/// snapshot of every series (host + tags + paths) is never removed; a round
/// removes a bounded number of the oldest eligible snapshots, prunes, and
/// measures again. If the newest snapshots alone exceed the limit, it stops
/// and reports that the limit is too small instead of deleting more.
public enum SizeRetention {
    public struct Plan: Equatable, Sendable {
        public var forget: [ResticSnapshot]
        /// Snapshots kept because they are the newest of their series.
        public var protected: [ResticSnapshot]
    }

    static func seriesKey(_ snapshot: ResticSnapshot) -> String {
        "\(snapshot.hostname)|\((snapshot.tags ?? []).sorted().joined(separator: ","))|\(snapshot.paths.sorted().joined(separator: ","))"
    }

    /// The oldest removable snapshots for one round: about a quarter of the
    /// eligible ones (at least one, at most `maxPerRound`).
    public static func plan(_ snapshots: [ResticSnapshot], maxPerRound: Int = 10) -> Plan {
        let newest = Dictionary(grouping: snapshots, by: seriesKey).compactMapValues { $0.max { $0.time < $1.time } }
        let protectedIDs = Set(newest.values.map(\.id))
        let eligible = snapshots.filter { !protectedIDs.contains($0.id) }.sorted { $0.time < $1.time }
        let count = eligible.isEmpty ? 0 : min(maxPerRound, max(1, eligible.count / 4))
        return Plan(forget: Array(eligible.prefix(count)), protected: snapshots.filter { protectedIDs.contains($0.id) })
    }

    public struct Result: Equatable, Sendable {
        public var removed: [String]
        public var sizeBefore: Int64
        public var sizeAfter: Int64
        public var budget: Int64
        public var message: String
    }
}

/// The Backups allocation as Home Services reports it to a snapshot writer.
public struct BackupAllocationReport: Equatable, Sendable {
    public var limitBytes: Int64?
    public var usedBytes: Int64?
    /// What the companion's own repository used at the last measurement.
    public var companionBytes: Int64?

    public init(limitBytes: Int64?, usedBytes: Int64?, companionBytes: Int64?) {
        self.limitBytes = limitBytes
        self.usedBytes = usedBytes
        self.companionBytes = companionBytes
    }

    /// The companion's share: the limit minus every other backup on the disk.
    public var companionBudget: Int64? {
        guard let limitBytes else { return nil }
        let others = max(0, (usedBytes ?? 0) - (companionBytes ?? 0))
        return max(0, limitBytes - others)
    }
}

extension StatusReporter {
    /// `GET /api/v1/backups/allocation` (contract 1.7). nil when the server
    /// is older, unreachable, or no Backups limit is set.
    public func backupAllocation() async -> BackupAllocationReport? {
        guard let url = URL(string: configuration.baseURL)?.appendingPathComponent("api/v1/backups/allocation"), url.scheme == "https" else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("1", forHTTPHeaderField: "Home-Services-Contract")
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let repositories = object["repositories"] as? [[String: Any]] ?? []
            let companion = repositories.first { $0["id"] as? String == "companion" }
            return BackupAllocationReport(limitBytes: (object["limit_bytes"] as? NSNumber)?.int64Value,
                                          usedBytes: (object["used_bytes"] as? NSNumber)?.int64Value,
                                          companionBytes: (companion?["used_bytes"] as? NSNumber)?.int64Value)
        } catch {
            log("reporting: backup allocation unavailable (\(error.localizedDescription))")
            return nil
        }
    }
}

#if os(macOS)
extension BackupRunner {
    /// Stored size of the job's repository (`restic stats --mode raw-data`).
    public func repositorySize(_ job: BackupJobConfiguration) async throws -> Int64 {
        let data = try await runCapturing(ResticCommand.rawDataStats, job: job)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let total = (object["total_size"] as? NSNumber)?.int64Value else {
            throw BackupError.resticFailed(code: 0, message: "restic stats returned no total_size")
        }
        return total
    }

    /// The size limit that applies to `job`: the smaller of its local limit
    /// and its share of the Home Services Backups allocation.
    func effectiveSizeLimit(_ job: BackupJobConfiguration, reporter: StatusReporter?) async -> Int64? {
        var limits: [Int64] = []
        if let local = job.sizeLimitBytes { limits.append(local) }
        if let reporter, let budget = await reporter.backupAllocation()?.companionBudget { limits.append(budget) }
        return limits.min()
    }

    /// What `enforceSizeLimit` would remove in its first round (read-only).
    public func sizeRetentionPreview(_ job: BackupJobConfiguration) async throws
        -> (limit: Int64?, size: Int64, plan: SizeRetention.Plan, allocation: BackupAllocationReport?, reporting: Bool) {
        let reporter = makeReporter(for: job)
        let allocation = await reporter?.backupAllocation()
        let limit = await effectiveSizeLimit(job, reporter: reporter)
        let size = try await repositorySize(job)
        let plan = SizeRetention.plan(try await snapshots(job, allSeries: true))
        return (limit, size, size > (limit ?? .max) ? plan : SizeRetention.Plan(forget: [], protected: plan.protected), allocation, reporter != nil)
    }

    /// Removes the oldest snapshots until the repository fits its limit.
    /// Returns nil when no limit applies or the repository already fits.
    @discardableResult
    public func enforceSizeLimit(_ job: BackupJobConfiguration, limit: Int64, maxRounds: Int = 5) async throws -> SizeRetention.Result? {
        let before = try await repositorySize(job)
        guard before > limit else { return nil }
        var size = before
        var removed: [String] = []
        for _ in 0..<maxRounds where size > limit {
            let plan = SizeRetention.plan(try await snapshots(job, allSeries: true))
            guard !plan.forget.isEmpty else { break }
            _ = try await runCapturing(try ResticCommand.forget(plan.forget.map(\.id)), job: job)
            _ = try await runCapturing(ResticCommand.prune, job: job)
            removed += plan.forget.map(\.id)
            size = try await repositorySize(job)
            logger.log("job \(job.id): size limit: removed \(plan.forget.count) oldest snapshot(s); repository \(size) of \(limit) bytes")
        }
        let fmt = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        let message = size <= limit
            ? "Removed \(removed.count) oldest snapshot(s) to fit the \(fmt(limit)) limit; the repository is now \(fmt(size))."
            : "The newest backups alone need \(fmt(size)), more than the \(fmt(limit)) limit. Raise the Backups limit; nothing more was removed."
        return SizeRetention.Result(removed: removed, sizeBefore: before, sizeAfter: size, budget: limit, message: message)
    }

    /// Every snapshot in the job's repository (all series), for size rules.
    func snapshots(_ job: BackupJobConfiguration, allSeries: Bool) async throws -> [ResticSnapshot] {
        guard allSeries else { return try await snapshots(job) }
        return try ResticOutput.parseSnapshots(try await runCapturing(["snapshots", "--json"], job: job))
    }
}
#endif

/// An owner-approved removal of a retired series in this companion's
/// repository, recorded by Home Services (contract 1.7).
public struct RemovalRequest: Equatable, Sendable {
    public var id: String
    public var tags: [String]
    public var snapshotIDs: [String]
}

extension StatusReporter {
    public func pendingRemovals() async -> [RemovalRequest] {
        guard var components = URL(string: configuration.baseURL).flatMap({ URLComponents(url: $0.appendingPathComponent("api/v1/backups/removal-requests"), resolvingAgainstBaseURL: false) }),
              components.scheme == "https" else { return [] }
        components.queryItems = [URLQueryItem(name: "repository", value: "companion")]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("1", forHTTPHeaderField: "Home-Services-Contract")
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return (object["requests"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let id = entry["id"] as? String, let ids = entry["snapshot_ids"] as? [String] else { return nil }
            return RemovalRequest(id: id, tags: entry["tags"] as? [String] ?? [], snapshotIDs: ids)
        }
    }

    public func reportRemoval(_ id: String, removed: [String], error: String?) async {
        var body: [String: Any] = ["state": error == nil ? "succeeded" : "failed", "removed": removed]
        if let error { body["error"] = String(error.prefix(500)) }
        do { _ = try await call("POST", "backups/removal-requests/\(id)/result", json: body) } catch {
            log("reporting: removal result for \(id) not recorded (\(error.localizedDescription))")
        }
    }
}

#if os(macOS)
extension BackupRunner {
    /// Carries out approved removals for this repository. A series an enabled
    /// job still writes is never removed, whatever the request says.
    func processRemovalRequests(_ job: BackupJobConfiguration, reporter: StatusReporter) async {
        let requests = await reporter.pendingRemovals()
        guard !requests.isEmpty else { return }
        let activeTags = Set(configuration.jobs.filter(\.enabled).map { "job-\($0.id)" })
        for request in requests {
            if !activeTags.isDisjoint(with: request.tags) {
                await reporter.reportRemoval(request.id, removed: [], error: "an enabled companion job still writes this series")
                continue
            }
            do {
                let present = Set(try await snapshots(job, allSeries: true).map(\.id))
                let ids = request.snapshotIDs.filter(present.contains)
                if !ids.isEmpty {
                    _ = try await runCapturing(try ResticCommand.forget(ids), job: job)
                    _ = try await runCapturing(ResticCommand.prune, job: job)
                }
                logger.log("removal \(request.id): removed \(ids.count) approved snapshot(s)")
                await reporter.reportRemoval(request.id, removed: ids, error: nil)
            } catch {
                await reporter.reportRemoval(request.id, removed: [], error: redact(error.localizedDescription, sourcePath: job.sourcePath))
            }
        }
    }
}
#endif
