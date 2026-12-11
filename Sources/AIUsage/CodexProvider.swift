import Foundation

/// Reads the Codex CLI's ChatGPT login from `$CODEX_HOME/auth.json` (read-only) and asks the
/// usage endpoint behind `/status`. It never refreshes the token; the Codex CLI does that itself.
struct CodexProvider: Sendable {
    let account: AccountConfig

    private static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    private static let resetCreditsURL = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!

    func fetch() async throws -> UsageSnapshot {
        let auth: Auth
        do {
            auth = try readAuth()
        } catch {
            return try sessionLogSnapshot(reason: "\(error)")
        }
        if let expiresAt = auth.expiresAt, expiresAt < Date() {
            return try sessionLogSnapshot(reason: "Token expired. Run Codex to refresh it.", auth: auth)
        }

        var request = URLRequest(url: Self.usageURL)
        request.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        if let accountID = auth.accountID {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.setValue("ai-usage", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await sharedSession.data(for: request)
        let http = response as? HTTPURLResponse
        switch http?.statusCode ?? 0 {
        case 200:
            let usage = try JSONDecoder().decode(CodexUsage.self, from: data)
            let resetCredits = await CodexResetCredits.resetCredits(count: usage.resetCount, now: Date()) {
                // Same login and headers as the usage call. Any failure, a 429 included, only
                // costs the titles and dates: the usage itself is in, so the account keeps its
                // normal schedule instead of backing off.
                var listing = request
                listing.url = Self.resetCreditsURL
                guard let (data, response) = try? await sharedSession.data(for: listing) else { return nil }
                return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            return UsageSnapshot(
                windows: usage.windows(),
                identity: auth.email,
                plan: Self.planName(usage.plan_type ?? auth.plan),
                fetchedAt: Date(),
                resetCredits: resetCredits
            )
        case 401, 403:
            return try sessionLogSnapshot(reason: "Token rejected. Run Codex to refresh it.", auth: auth)
        case 429:
            throw FetchError("Rate limited by ChatGPT", retryAfter: http.map(retryAfterDate))
        case let code:
            throw FetchError("ChatGPT returned HTTP \(code)")
        }
    }

    // MARK: - auth.json

    private struct Auth {
        var accessToken: String
        var accountID: String?
        var email: String?
        var plan: String?
        var expiresAt: Date?
    }

    private func readAuth() throws -> Auth {
        let path = account.expandedDir + "/auth.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty
        else {
            throw FetchError("No ChatGPT login in \(account.dir)/auth.json")
        }

        var auth = Auth(accessToken: accessToken, accountID: tokens["account_id"] as? String)
        if let claims = jwtClaims(accessToken), let exp = claims["exp"] as? Double {
            auth.expiresAt = Date(timeIntervalSince1970: exp)
        }
        if let idToken = tokens["id_token"] as? String, let claims = jwtClaims(idToken) {
            auth.email = claims["email"] as? String
            let openAI = claims["https://api.openai.com/auth"] as? [String: Any]
            auth.plan = openAI?["chatgpt_plan_type"] as? String
            if auth.accountID == nil { auth.accountID = openAI?["chatgpt_account_id"] as? String }
        }
        return auth
    }

    // MARK: - Session log fallback

    /// Codex writes a `rate_limits` snapshot into its session logs after each turn.
    private func sessionLogSnapshot(reason: String, auth: Auth? = nil) throws -> UsageSnapshot {
        // The newest log may be a session that hasn't finished a turn yet, so look at a few.
        for (file, modified) in newestSessionFiles(limit: 5) {
            guard let entry = Self.newestRateLimits(in: file), let limits = entry.payload?.rate_limits else { continue }
            let windows = [limits.primary, limits.secondary].compactMap { window -> UsageWindow? in
                guard let window, let used = window.used_percent else { return nil }
                return UsageWindow(
                    label: CodexUsage.label(seconds: (window.window_minutes ?? 0) * 60),
                    usedPercent: used,
                    resetsAt: window.resets_at.map { Date(timeIntervalSince1970: $0) },
                    period: window.window_minutes.map { TimeInterval($0 * 60) }
                )
            }
            return UsageSnapshot(
                windows: windows,
                identity: auth?.email,
                plan: Self.planName(limits.plan_type ?? auth?.plan),
                fetchedAt: Dates.parseISO(entry.timestamp) ?? modified,
                staleReason: reason
            )
        }
        throw FetchError(reason)
    }

    private static let rateLimitsKey = Data(#""rate_limits""#.utf8)

    /// The last `rate_limits` entry in one session log, read from the end: logs run to many
    /// megabytes, and the entry wanted is near the end. Nil if there is none or the file can't be
    /// read. Invalid UTF-8 in the entry's line is replaced rather than costing the whole entry.
    private static func newestRateLimits(in file: URL) -> SessionEntry? {
        try? firstLineFromEnd(of: file) { line -> SessionEntry? in
            guard line.range(of: rateLimitsKey) != nil else { return nil }
            let text = String(decoding: line, as: UTF8.self)
            guard let entry = try? JSONDecoder().decode(SessionEntry.self, from: Data(text.utf8)),
                  entry.payload?.rate_limits != nil
            else { return nil }
            return entry
        }
    }

    private func newestSessionFiles(limit: Int) -> [(URL, Date)] {
        let root = URL(fileURLWithPath: account.expandedDir + "/sessions").resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        var files: [(URL, Date)] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let date = try? url.resourceValues(forKeys: Set(keys)).contentModificationDate else { continue }
            files.append((url, date))
        }
        return Array(files.sorted { $0.1 > $1.1 }.prefix(limit))
    }

    private struct SessionEntry: Decodable {
        struct Payload: Decodable { var rate_limits: Limits? }
        struct Limits: Decodable {
            var primary: Window?
            var secondary: Window?
            var plan_type: String?
        }
        struct Window: Decodable {
            var used_percent: Double?
            var window_minutes: Int?
            var resets_at: Double?
        }

        var timestamp: String?
        var payload: Payload?
    }

    private static func planName(_ raw: String?) -> String? {
        switch raw {
        case "prolite": "Pro Lite"
        case let other?: other.capitalized
        case nil: nil
        }
    }
}

// MARK: - Response model

struct CodexUsage: Decodable {
    struct Window: Decodable {
        var used_percent: Double?
        var limit_window_seconds: Int?
        var reset_at: Double?
    }

    struct RateLimit: Decodable {
        var primary_window: Window?
        var secondary_window: Window?
    }

    struct Additional: Decodable {
        var limit_name: String?
        var rate_limit: RateLimit?
    }

    struct ResetCredits: Decodable {
        var available_count: Int?
    }

    var plan_type: String?
    var rate_limit: RateLimit?
    var additional_rate_limits: [Additional]?
    var rate_limit_reset_credits: ResetCredits?

    /// How many free resets the account holds; nil when the response doesn't say.
    var resetCount: Int? {
        rate_limit_reset_credits?.available_count.map { max(0, $0) }
    }

    func windows() -> [UsageWindow] {
        var result = Self.windows(from: rate_limit, prefix: nil)
        for extra in additional_rate_limits ?? [] {
            result += Self.windows(from: extra.rate_limit, prefix: extra.limit_name)
        }
        return result
    }

    private static func windows(from limit: RateLimit?, prefix: String?) -> [UsageWindow] {
        [limit?.primary_window, limit?.secondary_window].compactMap { window in
            guard let window, let used = window.used_percent else { return nil }
            let label = Self.label(seconds: window.limit_window_seconds ?? 0)
            return UsageWindow(
                label: prefix.map { "\(label) · \($0)" } ?? label,
                usedPercent: used,
                resetsAt: window.reset_at.map { Date(timeIntervalSince1970: $0) },
                period: window.limit_window_seconds.map(TimeInterval.init)
            )
        }
    }

    static func label(seconds: Int) -> String {
        switch seconds {
        case 18_000: "5-hour"
        case 604_800: "Week"
        case let s where s > 0 && s % 86_400 == 0: "\(s / 86_400)-day"
        case let s where s > 0 && s % 3_600 == 0: "\(s / 3_600)-hour"
        case let s where s > 0 && s % 60 == 0: "\(s / 60)-minute"
        case let s where s > 0: "\(s)-second"
        default: "Limit"
        }
    }
}

/// The listing behind `/wham/rate-limit-reset-credits`: the account's free resets, used or not,
/// with when each expires. Odd entries are skipped rather than failing the whole list.
struct CodexResetCredits: Decodable {
    struct Credit: Decodable {
        var status: String?
        var is_supported_by_plan: Bool?
        var title: String?
        var expires_at: String?

        private enum CodingKeys: String, CodingKey {
            case status, is_supported_by_plan, title, expires_at
        }

        init(from decoder: any Decoder) throws {
            guard let container = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            status = try? container.decodeIfPresent(String.self, forKey: .status)
            is_supported_by_plan = try? container.decodeIfPresent(Bool.self, forKey: .is_supported_by_plan)
            title = try? container.decodeIfPresent(String.self, forKey: .title)
            expires_at = try? container.decodeIfPresent(String.self, forKey: .expires_at)
        }
    }

    var credits: [Credit]

    private enum CodingKeys: String, CodingKey { case credits }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        credits = (try? container.decodeIfPresent([Credit].self, forKey: .credits)) ?? []
    }

    /// At most this many are kept, so an odd response can't fill the dropdown.
    static let maxCount = 20

    /// The resets still to use, soonest to expire first and those without a date last. Skips
    /// used ones, those the plan can't use, and those that expired by `now`.
    func available(now: Date) -> [ResetCredit] {
        let result = credits.compactMap { credit -> ResetCredit? in
            guard credit.status == "available", credit.is_supported_by_plan != false else { return nil }
            let expiresAt = Dates.parseISO(credit.expires_at)
            if let expiresAt, expiresAt <= now { return nil }
            let title = credit.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ResetCredit(title: title.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }, expiresAt: expiresAt)
        }
        // Equal and unknown dates keep the response's order.
        let sorted = result.enumerated().sorted { a, b in
            let (ea, eb) = (a.element.expiresAt ?? .distantFuture, b.element.expiresAt ?? .distantFuture)
            return ea != eb ? ea < eb : a.offset < b.offset
        }
        return Array(sorted.map(\.element).prefix(Self.maxCount))
    }

    /// The resets to show for an account the usage response says holds `count` of them. The
    /// listing is only asked for, through `fetchListing` (body and HTTP status, nil when the
    /// request failed), when there are some. If it can't be read, the count still shows, as
    /// resets without titles or dates.
    static func resetCredits(count: Int?, now: Date,
                             fetchListing: () async -> (Data, Int)?) async -> [ResetCredit]? {
        guard let count else { return nil }
        guard count > 0 else { return [] }
        if let (data, status) = await fetchListing(), status == 200,
           let listing = try? JSONDecoder().decode(CodexResetCredits.self, from: data) {
            return listing.available(now: now)
        }
        return Array(repeating: ResetCredit(), count: min(count, maxCount))
    }
}
