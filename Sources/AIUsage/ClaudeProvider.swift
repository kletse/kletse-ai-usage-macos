import CryptoKit
import Foundation

/// Reads Claude Code's own OAuth login and asks the usage endpoint that `/usage` uses.
/// Credential writes and renewal belong to Claude Code, invoked by ClaudeSessionRenewal.
struct ClaudeProvider: Sendable {
    let account: AccountConfig

    private static let defaultDir = expandTilde("~/.claude")
    /// `cedar_ember=1` adds the account's free resets, which the response otherwise leaves out.
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!

    /// Claude Code's own User-Agent. The server lists free resets only for the interactive CLI, and
    /// only from versions that know them, so this names the installed version, which both Homebrew
    /// and the native installer put in the path `claude` links to.
    static func userAgent(executable: URL?) -> String {
        let installed = executable?.resolvingSymlinksInPath().pathComponents
            .last { $0.wholeMatch(of: #/\d+\.\d+\.\d+/#) != nil }
        return "claude-cli/\(installed ?? "2.1.352") (external, cli)"
    }

    /// Claude Code stores credentials under "Claude Code-credentials", plus "-<first 8 hex chars of
    /// sha256(config dir)>" when `CLAUDE_CONFIG_DIR` is set.
    var keychainService: String {
        if let override = account.keychainService { return override }
        let dir = account.expandedDir
        if dir == Self.defaultDir { return "Claude Code-credentials" }
        return Self.hashedService(dir)
    }

    /// `CLAUDE_CONFIG_DIR=~/.claude` is the default dir, but Claude Code still uses the hashed name
    /// for it, so the default login can live under either. The newest one wins.
    var keychainServices: [String] {
        guard account.keychainService == nil, account.expandedDir == Self.defaultDir else { return [keychainService] }
        return [keychainService, Self.hashedService(Self.defaultDir)]
    }

    static func hashedService(_ dir: String) -> String {
        let digest = SHA256.hash(data: Data(dir.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-" + hex.prefix(8)
    }

    /// `~/.claude.json` for the default login, `$CLAUDE_CONFIG_DIR/.claude.json` otherwise.
    var stateFile: String {
        let dir = account.expandedDir
        return dir == Self.defaultDir ? expandTilde("~/.claude.json") : dir + "/.claude.json"
    }

    /// Like `keychainServices`: an explicit `CLAUDE_CONFIG_DIR=~/.claude` uses `~/.claude/.claude.json`.
    private var stateFiles: [String] {
        let dir = account.expandedDir
        return dir == Self.defaultDir ? [stateFile, dir + "/.claude.json"] : [stateFile]
    }

    /// `credentials` is a login the caller has just read; without one it is read here.
    func fetch(credentials provided: ClaudeCredentials? = nil) async throws -> UsageSnapshot {
        let state = readState()
        let credentials: ClaudeCredentials
        if let provided {
            credentials = provided
        } else {
            do {
                credentials = try await readCredentials()
            } catch {
                return try cached(state, reason: "\(error)")
            }
        }
        if let expiresAt = credentials.expiresAt, expiresAt < Date() {
            return try cached(state, reason: "Token expired. Open Claude Code to refresh it.", credentials: credentials)
        }

        var request = URLRequest(url: Self.usageURL)
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        let executable = ClaudeCLIUsage.executable(in: ProcessInfo.processInfo.environment)
        request.setValue(Self.userAgent(executable: executable), forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await sharedSession.data(for: request)
        let http = response as? HTTPURLResponse
        switch http?.statusCode ?? 0 {
        case 200:
            let usage = try JSONDecoder().decode(ClaudeUsage.self, from: data)
            return UsageSnapshot(
                windows: usage.windows(),
                identity: state.identity,
                plan: state.plan(fallingBackTo: credentials),
                fetchedAt: Date(),
                resetCredits: usage.resetCredits(now: Date())
            )
        case 401:
            return try cached(state, reason: "Token rejected. Open Claude Code to refresh it.", credentials: credentials)
        case 429:
            throw FetchError("Rate limited by Anthropic", retryAfter: http.map(retryAfterDate))
        case let code:
            throw FetchError("Anthropic returned HTTP \(code)")
        }
    }

    // MARK: - Credentials

    func readCredentials() async throws -> ClaudeCredentials {
        var found: [ClaudeCredentials] = []
        for service in keychainServices {
            if let blob = try? await Keychain.readGenericPassword(service: service),
               let credentials = ClaudeCredentials.parse(blob, source: .keychain(service)) {
                found.append(credentials)
            }
        }
        if found.isEmpty,
           // Some setups store credentials in a file instead of the keychain.
           let blob = try? Data(contentsOf: URL(fileURLWithPath: account.expandedDir + "/.credentials.json")),
           let credentials = ClaudeCredentials.parse(blob, source: .file) {
            found.append(credentials)
        }
        guard let newest = found.max(by: { ($0.expiresAt ?? .distantPast) < ($1.expiresAt ?? .distantPast) }) else {
            throw FetchError("No Claude Code login found (keychain \"\(keychainService)\")")
        }
        return newest
    }

    // MARK: - .claude.json (account info and Claude Code's own usage cache)

    struct State {
        var identity: String?
        var organizationType: String?
        var rateLimitTier: String?
        var cachedUsage: ClaudeUsage?
        var cachedAt: Date?

        /// What the state file alone says, for a cached fallback without a login.
        var plan: String? { ClaudeProvider.planName(organizationType: organizationType, rateLimitTier: rateLimitTier) }

        /// The state file wins; the login's own record fills in what it doesn't say.
        func plan(fallingBackTo credentials: ClaudeCredentials) -> String? {
            ClaudeProvider.planName(organizationType: organizationType ?? credentials.subscriptionType,
                                    rateLimitTier: rateLimitTier ?? credentials.rateLimitTier)
        }
    }

    func readState() -> State {
        let modified = { (path: String) in
            (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
        }
        let path = stateFiles.max { modified($0) < modified($1) } ?? stateFile
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return State() }

        var state = State()
        if let oauth = json["oauthAccount"] as? [String: Any] {
            state.identity = oauth["emailAddress"] as? String
            state.organizationType = Self.nonEmpty(oauth["organizationType"])
            state.rateLimitTier = Self.nonEmpty(oauth["organizationRateLimitTier"]) ?? Self.nonEmpty(oauth["userRateLimitTier"])
        }
        if let cache = json["cachedUsageUtilization"] as? [String: Any],
           let utilization = cache["utilization"],
           let usageData = try? JSONSerialization.data(withJSONObject: utilization) {
            state.cachedUsage = try? JSONDecoder().decode(ClaudeUsage.self, from: usageData)
            if let ms = cache["fetchedAtMs"] as? Double {
                state.cachedAt = Date(timeIntervalSince1970: ms / 1000)
            }
        }
        return state
    }

    /// Claude Code's own cached usage. `credentials`, when the login could be read, fills in the
    /// plan where the state file doesn't say.
    private func cached(_ state: State, reason: String, credentials: ClaudeCredentials? = nil) throws -> UsageSnapshot {
        guard let usage = state.cachedUsage, let at = state.cachedAt else { throw FetchError(reason) }
        let plan = credentials.map(state.plan(fallingBackTo:)) ?? state.plan
        return UsageSnapshot(windows: usage.windows(), identity: state.identity, plan: plan, fetchedAt: at, staleReason: reason)
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    /// "Max 5x" from `claude_max` (or a bare `max`) and a rate limit tier like `default_claude_max_5x`;
    /// plain "Max" when the tier doesn't say. Other plans ignore the tier.
    static func planName(organizationType: String?, rateLimitTier: String? = nil) -> String? {
        let name: String
        switch organizationType {
        case "claude_max": name = "Max"
        case "claude_pro": name = "Pro"
        case "claude_team": name = "Team"
        case "claude_enterprise": name = "Enterprise"
        case let other?: name = other.replacingOccurrences(of: "claude_", with: "").capitalized
        case nil: return nil
        }
        guard name == "Max", let tier = rateLimitTier,
              let match = tier.firstMatch(of: #/max_(\d{1,3})x$/#), let multiplier = Int(match.1)
        else { return name }
        return "Max \(multiplier)x"
    }
}

/// Secrets stay in memory; only expiry dates are used by the scheduler.
struct ClaudeCredentials: Sendable {
    enum Source: Sendable, Equatable {
        case keychain(String)
        case file
    }

    var accessToken: String
    var expiresAt: Date?
    var subscriptionType: String?
    /// Like `default_claude_max_20x`; names the Max tier. Not a secret.
    var rateLimitTier: String? = nil
    var hasRefreshToken: Bool
    var refreshTokenExpiresAt: Date?
    var source: Source

    static func parse(_ blob: Data, source: Source) -> ClaudeCredentials? {
        guard let json = try? JSONSerialization.jsonObject(with: blob) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        func date(_ key: String) -> Date? {
            guard let value = oauth[key] as? Double, value.isFinite, value > 0 else { return nil }
            return Date(timeIntervalSince1970: value / 1000)
        }
        return ClaudeCredentials(accessToken: token, expiresAt: date("expiresAt"),
                                 subscriptionType: oauth["subscriptionType"] as? String,
                                 rateLimitTier: oauth["rateLimitTier"] as? String,
                                 hasRefreshToken: !(oauth["refreshToken"] as? String ?? "").isEmpty,
                                 refreshTokenExpiresAt: date("refreshTokenExpiresAt"), source: source)
    }
}

// MARK: - Response model

struct ClaudeUsage: Decodable {
    struct Window: Decodable {
        var utilization: Double?
        var resets_at: String?
    }

    struct Limit: Decodable {
        struct Scope: Decodable {
            struct Model: Decodable { var display_name: String? }
            var model: Model?
        }

        var kind: String?
        var group: String?
        var percent: Double?
        var resets_at: String?
        var scope: Scope?
    }

    struct Money: Decodable {
        var amount_minor: Double?
        var currency: String?
        var exponent: Int?
    }

    struct Spend: Decodable {
        var used: Money?
        var limit: Money?
        var percent: Double?
        var enabled: Bool?
    }

    struct ExtraUsage: Decodable {
        var is_enabled: Bool?
        var monthly_limit: Double?
        var used_credits: Double?
        var utilization: Double?
        var currency: String?
    }

    /// The account's free resets, the ones `/limit-reset` offers in Claude Code. An odd entry is
    /// skipped, and an odd block reads as none, rather than failing the whole usage response.
    struct Resets: Decodable {
        struct Grant: Decodable {
            var label: String?
            var resets_left: Int?
            var starts_at: String?
            var ends_at: String?
            /// The limits it refills, e.g. `five_hour` and `seven_day`.
            var clears: [String]?

            private enum CodingKeys: String, CodingKey {
                case label, resets_left, starts_at, ends_at, clears
            }

            init(from decoder: any Decoder) throws {
                guard let container = try? decoder.container(keyedBy: CodingKeys.self) else { return }
                label = try? container.decodeIfPresent(String.self, forKey: .label)
                resets_left = try? container.decodeIfPresent(Int.self, forKey: .resets_left)
                starts_at = try? container.decodeIfPresent(String.self, forKey: .starts_at)
                ends_at = try? container.decodeIfPresent(String.self, forKey: .ends_at)
                clears = try? container.decodeIfPresent([String].self, forKey: .clears)
            }
        }

        var eligible: Bool?
        var grants: [Grant] = []

        private enum CodingKeys: String, CodingKey { case eligible, grants }

        init(from decoder: any Decoder) throws {
            guard let container = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            eligible = try? container.decodeIfPresent(Bool.self, forKey: .eligible)
            grants = (try? container.decodeIfPresent([Grant].self, forKey: .grants)) ?? []
        }
    }

    var five_hour: Window?
    var seven_day: Window?
    var seven_day_opus: Window?
    var seven_day_sonnet: Window?
    var limits: [Limit]?
    var spend: Spend?
    var extra_usage: ExtraUsage?
    var cedar_ember: Resets?

    /// The free resets still to use, one entry each, soonest to expire first. Skips used ones and
    /// those that haven't started or have expired by `now`. Nil when the response doesn't say.
    func resetCredits(now: Date) -> [ResetCredit]? {
        guard let cedar_ember else { return nil }
        guard cedar_ember.eligible != false else { return [] }
        return ResetCredit.soonestFirst(cedar_ember.grants.flatMap { grant -> [ResetCredit] in
            guard let left = grant.resets_left, left > 0 else { return [] }
            if let startsAt = Dates.parseISO(grant.starts_at), startsAt > now { return [] }
            let credit = ResetCredit(title: resetTitle(for: grant), expiresAt: Dates.parseISO(grant.ends_at))
            if credit.hasExpired(at: now) { return [] }
            return Array(repeating: credit, count: min(left, ResetCredit.maxCount))
        })
    }

    /// Says what a reset refills, like Codex's titles do; the service's own label is about why it
    /// was given ("New model launch: …"), so it only stands in for limits not known here.
    private func resetTitle(for grant: Resets.Grant) -> String? {
        let clears = Set(grant.clears ?? [])
        let session = clears.contains("five_hour")
        if clears.contains("seven_day") { return session ? "Full reset (Weekly + 5 hr)" : "Weekly reset" }
        // The weekly limit of the one model that has its own, which `limits` names.
        let models = (limits ?? []).filter { $0.kind == "weekly_scoped" }.compactMap { $0.scope?.model?.display_name }
        if clears.contains("seven_day_overage_included"), models.count == 1 {
            return session ? "\(models[0]) reset (\(models[0]) + 5 hr)" : "\(models[0]) reset"
        }
        if clears == ["five_hour"] { return "5-hour reset" }
        return ResetCredit.title(from: grant.label)
    }

    func windows() -> [UsageWindow] {
        var result: [UsageWindow] = []

        if let limits, !limits.isEmpty {
            for limit in limits {
                guard let percent = limit.percent else { continue }
                result.append(UsageWindow(label: Self.label(for: limit), usedPercent: percent, resetsAt: Dates.parseISO(limit.resets_at),
                                          period: Self.period(for: limit), kind: Self.kind(for: limit)))
            }
        } else {
            let legacy: [(String, TimeInterval, UsageWindow.Kind, Window?)] = [
                ("Session", Self.session, .session, five_hour), ("Week", Self.week, .week, seven_day),
                ("Week · Opus", Self.week, .scopedWeek, seven_day_opus),
                ("Week · Sonnet", Self.week, .scopedWeek, seven_day_sonnet),
            ]
            for (label, period, kind, window) in legacy {
                guard let window, let used = window.utilization else { continue }
                result.append(UsageWindow(label: label, usedPercent: used, resetsAt: Dates.parseISO(window.resets_at),
                                          period: period, kind: kind))
            }
        }

        // Spend cap, e.g. the Enterprise monthly limit. The API gives no reset date, so assume the 1st.
        if let spend, spend.enabled == true, let limit = spend.limit?.amount_minor, limit > 0 {
            let used = spend.used?.amount_minor ?? 0
            let exponent = spend.limit?.exponent ?? 2
            let currency = spend.limit?.currency ?? spend.used?.currency ?? "USD"
            result.append(UsageWindow(
                label: "Monthly spend",
                usedPercent: used / limit * 100,
                resetsAt: Dates.startOfNextMonth(),
                detail: "\(Self.money(used, exponent: exponent, currency: currency)) of \(Self.money(limit, exponent: exponent, currency: currency))",
                resetIsEstimate: true,
                period: Self.month,
                kind: .spend
            ))
        } else if let extra = extra_usage, extra.is_enabled == true, let limit = extra.monthly_limit, limit > 0 {
            let used = extra.used_credits ?? 0
            let currency = extra.currency ?? "USD"
            result.append(UsageWindow(
                label: "Monthly spend",
                usedPercent: extra.utilization ?? used / limit * 100,
                resetsAt: Dates.startOfNextMonth(),
                detail: "\(Self.money(used, exponent: 2, currency: currency)) of \(Self.money(limit, exponent: 2, currency: currency))",
                resetIsEstimate: true,
                period: Self.month,
                kind: .spend
            ))
        }
        return result
    }

    private static let session: TimeInterval = 5 * 3_600
    private static let week: TimeInterval = 7 * 86_400
    private static let month: TimeInterval = 30 * 86_400

    private static func period(for limit: Limit) -> TimeInterval? {
        switch limit.kind {
        case "session": session
        case "weekly_all", "weekly_scoped": week
        default: nil
        }
    }

    private static func kind(for limit: Limit) -> UsageWindow.Kind? {
        switch limit.kind {
        case "session": .session
        case "weekly_all": .week
        case "weekly_scoped": .scopedWeek
        default: nil
        }
    }

    private static func label(for limit: Limit) -> String {
        let base: String = switch limit.kind {
        case "session": "Session"
        case "weekly_all": "Week"
        case "weekly_scoped": "Week"
        default: (limit.group ?? limit.kind ?? "Limit").replacingOccurrences(of: "_", with: " ").capitalized
        }
        if let model = limit.scope?.model?.display_name { return "\(base) · \(model)" }
        return base
    }

    private static func money(_ minor: Double, exponent: Int, currency: String) -> String {
        let amount = minor / pow(10, Double(exponent))
        return amount.formatted(.currency(code: currency))
    }
}
