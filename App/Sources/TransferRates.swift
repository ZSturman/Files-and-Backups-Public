import FileCore
import Foundation

extension TransferJobState {
    var isActive: Bool { [.queued, .transferring, .verifying, .paused].contains(self) }
}

/// Speed and time left, from the bytes moved in the last few seconds. Says
/// nothing until there is enough to go on.
struct TransferRates {
    private var samples: [UUID: [(time: Date, bytes: Int64)]] = [:]
    static let window: TimeInterval = 15
    static let minimum: TimeInterval = 3

    mutating func record(_ transfers: [(UUID, Int64)], at now: Date = Date()) {
        let current = Set(transfers.map(\.0))
        samples = samples.filter { current.contains($0.key) }
        for (id, bytes) in transfers {
            var list = samples[id] ?? []
            // A restarted file moves the count backwards: start measuring again.
            if let last = list.last, bytes < last.bytes { list = [] }
            if let last = list.last, last.bytes == bytes { continue }
            list.append((now, bytes))
            samples[id] = list.filter { now.timeIntervalSince($0.time) <= Self.window }
        }
    }

    func bytesPerSecond(_ id: UUID, now: Date = Date()) -> Double? {
        guard let list = samples[id], let first = list.first, let last = list.last else { return nil }
        let seconds = last.time.timeIntervalSince(first.time)
        guard seconds >= Self.minimum, now.timeIntervalSince(last.time) < 10, last.bytes > first.bytes else { return nil }
        return Double(last.bytes - first.bytes) / seconds
    }

    /// "12 MB/s · about 3 min left"
    func summary(_ id: UUID, remaining: Int64, now: Date = Date()) -> String? {
        guard let rate = bytesPerSecond(id, now: now) else { return nil }
        let speed = "\(Format.bytes(Int64(rate)))/s"
        let left = Double(remaining) / rate
        return left < 86_400 ? "\(speed) · about \(When.duration(left)) left" : speed
    }
}
