import Foundation

/// Lets a copy-style backup go on past items it cannot read, such as a photo
/// whose iCloud original does not download, instead of stopping at the same
/// item in every run. Several failures in a row mean something larger is wrong
/// (no network, no free space), so then the run stops with the last error.
public struct UnreadableItems: Sendable {
    public private(set) var names: [String] = []
    private var inARow = 0
    private let limitInARow: Int

    public init(limitInARow: Int = 10) { self.limitInARow = limitInARow }

    public mutating func read() { inARow = 0 }

    /// Counts the item as skipped, or rethrows when the run should stop.
    public mutating func skip(_ name: String, because error: any Error) throws {
        if error is CancellationError { throw error }
        inARow += 1
        guard inARow < limitInARow else { throw error }
        names.append(name)
    }

    /// What to tell the user, or nil when everything was read.
    public var summary: String? {
        guard let first = names.first else { return nil }
        return names.count == 1
            ? "“\(first)” couldn't be read and is not backed up. It is tried again next time."
            : "\(names.count) items, such as “\(first)”, couldn't be read and are not backed up. They are tried again next time."
    }
}
