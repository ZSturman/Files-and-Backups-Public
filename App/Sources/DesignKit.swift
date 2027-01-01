import FileCore
import SwiftUI

/// The five states used everywhere, always as symbol + word + color. The same
/// rules apply in Home Services and Camera Monitor (Home Services docs/REDESIGN.md).
enum Health: Int, Comparable {
    case healthy, working, unknown, attention, failed

    static func < (a: Health, b: Health) -> Bool { a.rawValue < b.rawValue }

    var symbol: String {
        switch self {
        case .healthy: return "checkmark.circle.fill"
        case .working: return "arrow.triangle.2.circlepath"
        case .unknown: return "questionmark.circle"
        case .attention: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    var color: Color {
        switch self {
        case .healthy: return .green
        case .working: return .blue
        case .unknown: return .secondary
        case .attention: return .orange
        case .failed: return .red
        }
    }
}

/// Status line of a row: the symbol carries the color, the text stays readable.
struct StatusText: View {
    let health: Health
    let text: String

    var body: some View {
        Label {
            Text(text).foregroundStyle(health >= .attention ? .primary : .secondary)
        } icon: {
            Image(systemName: health.symbol).foregroundStyle(health.color)
        }
        .labelStyle(TightLabelStyle())
        .font(.subheadline)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// Icon and text that wrap together and keep the icon on the first line.
struct TightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// A large state at the top of an overview screen.
struct StatusHeader: View {
    let health: Health
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: health.symbol)
                .font(.largeTitle)
                .foregroundStyle(health.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.weight(.semibold))
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

/// Icon, name and one or two lines: the row used for places, backups and transfers.
struct RowLabel<Detail: View>: View {
    let symbol: String
    let title: String
    var tint: Color = .accentColor
    @ViewBuilder var detail: Detail

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            RowIcon(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(2)
                detail
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

/// A row's leading symbol. Its column grows with the text size, up to a point
/// where the words need the room more.
struct RowIcon: View {
    let symbol: String
    var tint: Color = .accentColor
    @ScaledMetric(relativeTo: .title2) private var size = 22.0

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: min(size, 34)))
            .foregroundStyle(tint)
            .frame(width: min(size * 1.45, 48))
            .accessibilityHidden(true)
    }
}

enum When {
    /// "9 hours ago", "yesterday at 2:04 AM", "Dec 12 at 2:04 AM".
    static func past(_ date: Date, now: Date = Date()) -> String {
        let age = now.timeIntervalSince(date)
        if age < 60 { return "just now" }
        if age < 12 * 3600 { return date.formatted(.relative(presentation: .numeric, unitsStyle: .wide)) }
        return day(date)
    }

    static func day(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "today at \(time)" }
        if calendar.isDateInYesterday(date) { return "yesterday at \(time)" }
        if calendar.isDateInTomorrow(date) { return "tomorrow at \(time)" }
        return "\(date.formatted(date: .abbreviated, time: .omitted)) at \(time)"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : (seconds >= 60 ? [.minute] : [.second])
        formatter.unitsStyle = .short
        return formatter.string(from: max(1, seconds)) ?? ""
    }
}

/// What went wrong in plain words, and what to do. `place` is the location's name.
enum Friendly {
    static func message(_ error: any Error, place: String? = nil) -> String {
        let name = place ?? "The location"
        guard let error = error as? FileCoreError else {
            if let url = error as? URLError {
                return url.code == .notConnectedToInternet ? "This device is offline." : "\(name) can’t be reached right now."
            }
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        switch error {
        case .unreachable: return "\(name) can’t be reached. Check that it is turned on and that this device is on the same network, or that Tailscale is connected."
        case .authenticationFailed: return "\(name) did not accept the saved password. Edit the location and enter it again."
        case .missingCredential: return "No password is saved for \(name). Edit the location and enter it again."
        case .notFound: return "This folder or file is no longer there. It may have been moved, renamed or deleted."
        case .alreadyExists(let path): return "“\(path.name)” already exists here. Choose another name."
        case .permissionDenied: return "You don’t have permission to do this on \(name)."
        case .insufficientSpace: return "\(name) is full. Free up space there and try again."
        case .insufficientLocalSpace, .stagingQuotaExceeded, .allocationExceeded, .sourceChanged, .invalidPath: return error.errorDescription ?? ""
        case .verificationFailed: return "The copy did not match the original, so it was not kept. Try again."
        case .unsupported: return "\(name) doesn’t support this."
        case .protocolError: return "\(name) reported a problem. Try again in a moment."
        case .invalidConfiguration(let reason): return "The settings for \(name) need attention: \(reason)."
        case .notADirectory, .cancelled: return error.errorDescription ?? ""
        }
    }

    /// The exact error, for a Details disclosure.
    static func technical(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}

/// A problem with the button that fixes it.
struct ProblemRow: View {
    let message: String
    var technical: String?
    var actionTitle = "Try Again"
    var action: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: Health.attention.symbol).foregroundStyle(Health.attention.color)
            }
            if let technical, technical != message {
                DisclosureGroup("Details") { Text(technical).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                    .font(.caption)
            }
            if let action { Button(actionTitle, action: action).buttonStyle(.bordered) }
        }
        .padding(.vertical, 4)
    }
}
