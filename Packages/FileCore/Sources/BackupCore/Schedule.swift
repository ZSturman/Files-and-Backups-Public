import Foundation

/// A daily wall-clock time in the Mac's local time zone (default 02:00).
public struct DailySchedule: Codable, Hashable, Sendable {
    public var hour: Int
    public var minute: Int

    public static let `default` = DailySchedule(hour: 2, minute: 0)

    public init(hour: Int, minute: Int) {
        self.hour = hour
        self.minute = minute
    }

    /// The slot for the calendar day containing `date`. On a spring-forward
    /// day where the time does not exist, the slot moves to the next valid
    /// time (02:00 → 03:00); on a fall-back day the first occurrence is used.
    public func slot(onDayOf date: Date, calendar: Calendar) -> Date {
        let start = calendar.startOfDay(for: date)
        let components = DateComponents(hour: hour, minute: minute, second: 0)
        return calendar.nextDate(after: start.addingTimeInterval(-1), matching: components, matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward) ?? start
    }

    /// Most recent slot at or before `now`.
    public func mostRecentSlot(atOrBefore now: Date, calendar: Calendar) -> Date {
        let today = slot(onDayOf: now, calendar: calendar)
        if today <= now { return today }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
        return slot(onDayOf: yesterday, calendar: calendar)
    }

    public func nextSlot(after now: Date, calendar: Calendar) -> Date {
        let today = slot(onDayOf: now, calendar: calendar)
        if today > now { return today }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86_400)
        return slot(onDayOf: tomorrow, calendar: calendar)
    }
}

/// Scheduler bookkeeping persisted per job.
public struct SchedulerState: Codable, Hashable, Sendable {
    /// The scheduled slot most recently started (successful or not).
    public var lastHandledSlot: Date?
    public var lastAttemptAt: Date?
    /// Last successful snapshot created by any trigger.
    public var lastSuccessAt: Date?
    public var lastSuccessSnapshotID: String?
    /// Last successful snapshot started by the daily schedule or catch-up.
    public var lastScheduledSuccessAt: Date?
    /// The startup/wake/reconnect event that the last catch-up consumed.
    public var lastCatchUpTrigger: Date?
    /// Failed scheduled/catch-up runs since the last success (bounded retry).
    public var consecutiveFailures: Int = 0
    public var lastFailureAt: Date?
    /// Destination availability at the previous tick (reconnect detection).
    public var destinationWasAvailable: Bool?
    public var lastReconnectAt: Date?
    /// Failed runs since the current slot (or catch-up) started. Unlike
    /// `consecutiveFailures` this starts again every day, so a bad night does
    /// not use up the next day's retries.
    public var slotFailures: Int = 0
    /// The interrupted run that was already counted as a failure.
    public var lastInterruptedRunID: String?

    public init() {}

    enum CodingKeys: String, CodingKey {
        case lastHandledSlot, lastAttemptAt, lastSuccessAt, lastSuccessSnapshotID, lastScheduledSuccessAt
        case lastCatchUpTrigger, consecutiveFailures, lastFailureAt, destinationWasAvailable, lastReconnectAt
        case slotFailures, lastInterruptedRunID
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lastHandledSlot = try c.decodeIfPresent(Date.self, forKey: .lastHandledSlot)
        lastAttemptAt = try c.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        lastSuccessAt = try c.decodeIfPresent(Date.self, forKey: .lastSuccessAt)
        lastSuccessSnapshotID = try c.decodeIfPresent(String.self, forKey: .lastSuccessSnapshotID)
        lastScheduledSuccessAt = try c.decodeIfPresent(Date.self, forKey: .lastScheduledSuccessAt)
        lastCatchUpTrigger = try c.decodeIfPresent(Date.self, forKey: .lastCatchUpTrigger)
        consecutiveFailures = try c.decodeIfPresent(Int.self, forKey: .consecutiveFailures) ?? 0
        lastFailureAt = try c.decodeIfPresent(Date.self, forKey: .lastFailureAt)
        destinationWasAvailable = try c.decodeIfPresent(Bool.self, forKey: .destinationWasAvailable)
        lastReconnectAt = try c.decodeIfPresent(Date.self, forKey: .lastReconnectAt)
        slotFailures = try c.decodeIfPresent(Int.self, forKey: .slotFailures) ?? consecutiveFailures
        lastInterruptedRunID = try c.decodeIfPresent(String.self, forKey: .lastInterruptedRunID)
    }
}

public enum RunReason: String, Codable, Sendable {
    case scheduled
    case catchUp
    /// Automatic retry after a failed scheduled or catch-up run.
    case retry
    case manual
}

public enum ScheduleDecision: Equatable, Sendable {
    case run(RunReason, slot: Date?)
    case wait(until: Date)
    case waitForDestination
}

public enum ProtectionStatus: Equatable, Sendable {
    /// No successful snapshot has been recorded for this source.
    case unprotected
    case current(lastSuccess: Date)
    /// More than 26 hours since the last successful snapshot.
    case overdue(lastSuccess: Date, hours: Int)

    public static let warningInterval: TimeInterval = 26 * 3600

    public static func evaluate(lastSuccess: Date?, now: Date) -> ProtectionStatus {
        guard let lastSuccess else { return .unprotected }
        let age = now.timeIntervalSince(lastSuccess)
        if age > warningInterval { return .overdue(lastSuccess: lastSuccess, hours: Int(age / 3600)) }
        return .current(lastSuccess: lastSuccess)
    }
}

public enum Scheduler {
    /// A slot started within this window counts as on time; later it is
    /// reported as a late (catch-up) run. It never stops being due.
    public static let slotGrace: TimeInterval = 3600
    public static let catchUpInterval: TimeInterval = 24 * 3600

    /// Decides what a periodic tick should do.
    ///
    /// The most recent daily slot stays due until a run has started for it, no
    /// matter how late the Mac notices: another job running for hours, a
    /// metered network, or a disconnected disk delay a backup, never drop it.
    ///
    /// - Parameters:
    ///   - systemEvent: Most recent startup or wake time.
    ///   - destinationAvailable: Whether the backup destination validated.
    public static func decide(
        now: Date, schedule: DailySchedule, state: SchedulerState, systemEvent: Date?,
        destinationAvailable: Bool, calendar: Calendar
    ) -> (ScheduleDecision, SchedulerState) {
        var state = state
        let wasAvailable = state.destinationWasAvailable
        state.destinationWasAvailable = destinationAvailable
        // A clock that was ahead must not block backups until it catches up.
        if let handled = state.lastHandledSlot, handled > now { state.lastHandledSlot = nil }
        if let success = state.lastScheduledSuccessAt, success > now.addingTimeInterval(300) { state.lastScheduledSuccessAt = nil }
        guard destinationAvailable else { return (.waitForDestination, state) }
        if wasAvailable == false { state.lastReconnectAt = now }

        let slot = schedule.mostRecentSlot(atOrBefore: now, calendar: calendar)
        let trigger = [systemEvent, state.lastReconnectAt].compactMap { $0 }.filter { $0 <= now }.max()
        func start(_ reason: RunReason) -> (ScheduleDecision, SchedulerState) {
            state.lastHandledSlot = max(slot, state.lastHandledSlot ?? slot)
            state.lastAttemptAt = now
            state.slotFailures = 0
            // This run also answers the last startup, wake or reconnect.
            if let trigger { state.lastCatchUpTrigger = max(trigger, state.lastCatchUpTrigger ?? trigger) }
            return (.run(reason, slot: reason == .scheduled ? slot : nil), state)
        }

        if isDue(slot: slot, state: state) {
            return start(now.timeIntervalSince(slot) <= slotGrace ? .scheduled : .catchUp)
        }

        // The slot was started. Is there a backup to show for it?
        let covered = state.lastScheduledSuccessAt.map { $0 >= slot } ?? false
        let old = state.lastScheduledSuccessAt.map { now.timeIntervalSince($0) >= catchUpInterval } ?? true
        let unprotected = old || (!covered && state.slotFailures > 0)
        if unprotected, let trigger, state.lastCatchUpTrigger.map({ $0 < trigger }) ?? true {
            return start(.catchUp)
        }

        // Bounded retry after a transient failure (network blip, Pi reboot,
        // interrupted run): up to `retryDelays.count` attempts per slot.
        if !covered, state.slotFailures > 0, state.slotFailures <= retryDelays.count,
           let failedAt = state.lastFailureAt,
           now.timeIntervalSince(failedAt) >= retryDelays[state.slotFailures - 1] {
            state.lastAttemptAt = now
            return (.run(.retry, slot: nil), state)
        }

        return (.wait(until: schedule.nextSlot(after: now, calendar: calendar)), state)
    }

    /// No run has started for this slot and no later backup covers it.
    static func isDue(slot: Date, state: SchedulerState) -> Bool {
        if let handled = state.lastHandledSlot, handled >= slot { return false }
        if let success = state.lastScheduledSuccessAt, success >= slot { return false }
        return true
    }

    public static let retryDelays: [TimeInterval] = [15 * 60, 30 * 60, 60 * 60]

    /// When the next automatic retry is allowed, if one is left.
    public static func nextRetry(state: SchedulerState) -> Date? {
        guard state.slotFailures > 0, state.slotFailures <= retryDelays.count, let failedAt = state.lastFailureAt else { return nil }
        return failedAt.addingTimeInterval(retryDelays[state.slotFailures - 1])
    }

    /// Records a finished run.
    public static func record(success: Bool, reason: RunReason, snapshotID: String?, finishedAt: Date, state: SchedulerState) -> SchedulerState {
        var state = state
        guard success else {
            // Manual runs never trigger automatic retries.
            if reason != .manual {
                state.consecutiveFailures += 1
                state.slotFailures += 1
                state.lastFailureAt = finishedAt
            }
            return state
        }
        state.consecutiveFailures = 0
        state.slotFailures = 0
        state.lastFailureAt = nil
        state.lastSuccessAt = finishedAt
        state.lastSuccessSnapshotID = snapshotID
        if reason != .manual { state.lastScheduledSuccessAt = finishedAt }
        return state
    }

    /// Counts a run that stopped without reporting a result (crash, power
    /// loss, logout) as one failure, so it is retried like any other. Each
    /// interrupted run counts once; manual runs are never retried.
    public static func recordInterruption(runID: String?, reason: RunReason?, at date: Date, state: SchedulerState) -> SchedulerState {
        guard let runID, state.lastInterruptedRunID != runID else { return state }
        var state = record(success: false, reason: reason ?? .scheduled, snapshotID: nil, finishedAt: date, state: state)
        state.lastInterruptedRunID = runID
        return state
    }
}
