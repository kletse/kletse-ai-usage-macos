import Foundation

/// A single limit, e.g. the 5-hour session or the weekly cap.
struct UsageWindow: Codable, Sendable, Identifiable, Hashable {
    var label: String
    var usedPercent: Double
    var resetsAt: Date?
    /// Extra context, e.g. "$120.00 of $500.00".
    var detail: String?
    /// True when the reset time is a guess (e.g. the Enterprise monthly cap).
    var resetIsEstimate = false
    /// Length of the limit window in seconds, e.g. 18 000 for a 5-hour session. Nil when unknown.
    var period: TimeInterval?
    /// What the limit measures, set by providers that report it. Selection by usage type relies on
    /// this rather than on the display label.
    var kind: Kind?

    enum Kind: String, Codable, Sendable {
        /// The 5-hour session.
        case session
        /// The overall weekly allowance.
        case week
        /// A weekly limit scoped to a model or other subset.
        case scopedWeek
        /// A monthly spend cap.
        case spend
    }

    var id: String { label }
    /// Used percentage clamped to 0...100 for display.
    var displayUsedPercent: Double { max(0, min(100, usedPercent)) }
}

struct UsageSnapshot: Codable, Sendable {
    var windows: [UsageWindow]
    /// Who is logged in, e.g. an email address.
    var identity: String?
    /// Plan name, e.g. "Max" or "Team".
    var plan: String?
    var fetchedAt: Date
    /// Set when this came from a local cache instead of a live request.
    var staleReason: String?
    /// The free limit resets the account holds, soonest to expire first. Nil when the service
    /// doesn't say, and in snapshots cached before resets were read.
    var resetCredits: [ResetCredit]?

    /// The window with the shortest period (session > week > month), taking the first listed on a
    /// tie. Windows with an unknown period come last. Views want `headlineWindow(for:)` instead.
    var shortestPeriodWindow: UsageWindow? {
        windows.enumerated().min { a, b in
            let (pa, pb) = (a.element.period ?? .infinity, b.element.period ?? .infinity)
            return pa != pb ? pa < pb : a.offset < b.offset
        }?.element
    }

    /// Use Claude's selected allowance consistently in the menu bar and dropdown headline.
    /// A missing allowance never displays another allowance, such as a per-model week; only the
    /// monthly spend cap stands in for it.
    func headlineWindow(for account: AccountConfig) -> UsageWindow? {
        guard account.provider == .claude else { return shortestPeriodWindow }
        let selected: UsageWindow.Kind = switch account.claudeUsageType {
        case .session: .session
        case .week: .week
        }
        // Plans that only report a monthly spend cap (e.g. Enterprise) headline that cap.
        return window(selected) ?? window(.spend)
    }

    private func window(_ kind: UsageWindow.Kind) -> UsageWindow? {
        if let match = windows.first(where: { $0.kind == kind }) { return match }
        // Snapshots cached before limits carried a kind have none at all. Until the first live
        // fetch replaces them, go by the label, and only when it is unambiguous.
        guard windows.allSatisfy({ $0.kind == nil }) else { return nil }
        let label: String? = switch kind {
        case .session: "Session"
        case .week: "Week"
        case .spend: "Monthly spend"
        case .scopedWeek: nil
        }
        let matches = windows.filter { $0.label == label }
        return matches.count == 1 ? matches[0] : nil
    }
}

/// A free reset of an account's limits, which the account can use in Claude Code or Codex before
/// it expires. The app only shows them; it never uses one.
struct ResetCredit: Codable, Sendable, Hashable {
    /// What it resets, e.g. "Full reset (Weekly + 5 hr)". Nil when the service doesn't say.
    var title: String?
    var expiresAt: Date?

    /// Within this long of its expiry a reset is shown as a warning, so it isn't wasted.
    static let expiresSoonInterval: TimeInterval = 2 * 86_400

    /// At most this many are kept, so an odd response can't fill the dropdown.
    static let maxCount = 20

    /// Soonest to expire first and those without a date last, up to `maxCount`. Equal and unknown
    /// dates keep the response's order.
    static func soonestFirst(_ credits: [ResetCredit]) -> [ResetCredit] {
        let sorted = credits.enumerated().sorted { a, b in
            let (ea, eb) = (a.element.expiresAt ?? .distantFuture, b.element.expiresAt ?? .distantFuture)
            return ea != eb ? ea < eb : a.offset < b.offset
        }
        return Array(sorted.map(\.element).prefix(maxCount))
    }

    /// The service's own text as a title: trimmed, kept to a sane length, and nil when blank.
    static func title(from text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(80))
    }

    /// A reset with no known expiry never counts as expired.
    func hasExpired(at now: Date) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }

    func expiresSoon(at now: Date) -> Bool {
        expiresAt.map { $0.timeIntervalSince(now) <= Self.expiresSoonInterval } ?? false
    }
}

struct FetchError: Error, CustomStringConvertible {
    var description: String
    /// If set, don't call the API again before this time.
    var retryAfter: Date?

    init(_ description: String, retryAfter: Date? = nil) {
        self.description = description
        self.retryAfter = retryAfter
    }
}

enum Dates {
    // ISO8601DateFormatter supports concurrent reads after configuration.
    nonisolated(unsafe) private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Parses ISO 8601 dates with or without fractional seconds of any length.
    static func parseISO(_ string: String?) -> Date? {
        guard let string else { return nil }
        let trimmed = string.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return isoFormatter.date(from: trimmed)
    }

    static func startOfNextMonth(after date: Date = Date()) -> Date? {
        let calendar = Calendar.current
        guard let start = calendar.date(from: calendar.dateComponents([.year, .month], from: date)) else { return nil }
        return calendar.date(byAdding: .month, value: 1, to: start)
    }
}

/// Decodes the payload of a JWT without verifying it. Only used for non-secret claims like email.
func jwtClaims(_ token: String) -> [String: Any]? {
    let parts = token.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    guard let data = Data(base64Encoded: payload) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

let sharedSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 30
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
}()

func retryAfterDate(_ response: HTTPURLResponse) -> Date {
    if let value = response.value(forHTTPHeaderField: "Retry-After"), let seconds = Double(value) {
        return Date().addingTimeInterval(max(60, seconds))
    }
    return Date().addingTimeInterval(10 * 60)
}
