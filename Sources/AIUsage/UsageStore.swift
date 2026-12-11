import AppKit
import Foundation
import Observation
import OSLog

/// A request to play a mascot animation in the menu bar; each one is distinct, so repeats replay.
struct AnimationPreview: Equatable {
    let id = UUID()
    /// Nil picks a different one for each mascot, as a usage change does.
    let animation: ClawdAnimation?
}

struct AccountState: Sendable {
    var snapshot: UsageSnapshot?
    var error: String?
}

@MainActor
@Observable
final class UsageStore {
    static let refreshInterval: TimeInterval = 5 * 60

    private(set) var accounts: [AccountConfig] = []
    private(set) var states: [String: AccountState] = [:]
    private(set) var configError: String?
    private(set) var isRefreshing = false
    private(set) var lastRefresh: Date?
    /// The latest animation preview asked for in the Accounts window.
    private(set) var animationPreview: AnimationPreview?

    @ObservationIgnored private var retryAfter: [String: Date] = [:]
    /// The usage fetch's own latest problem per account, kept apart from renewal problems.
    @ObservationIgnored private var fetchErrors: [String: String] = [:]
    @ObservationIgnored private var wakeObserver: WakeObserver?
    @ObservationIgnored private var configWatcher: ConfigWatcher?
    @ObservationIgnored private var cache: SnapshotCache?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var renewalTask: Task<Void, Never>?
    @ObservationIgnored private let claudeRenewal = ClaudeSessionRenewal()
    @ObservationIgnored private var refreshQueued = false
    /// A config edit arrived mid-run; afterwards, fetch only the accounts it added.
    @ObservationIgnored private var newAccountsQueued = false

    /// A store with fixed data and no polling, for rendering screenshots.
    init(fixed: [(AccountConfig, UsageSnapshot)]) {
        accounts = fixed.map(\.0)
        states = Dictionary(uniqueKeysWithValues: fixed.map { ($0.0.id, AccountState(snapshot: $0.1)) })
        lastRefresh = Date()
    }

    init() {
        let cache = SnapshotCache(url: URL(fileURLWithPath: AppConfig.directory)
            .appendingPathComponent("snapshots.json"))
        self.cache = cache
        do {
            accounts = try AppConfig.load()
            states = cache.load(accounts: accounts).mapValues {
                AccountState(snapshot: $0)
            }
        } catch {
            configError = "Could not read \(AppConfig.path): \(error.localizedDescription)"
        }
        wakeObserver = WakeObserver { [weak self] in
            Task { @MainActor [weak self] in
                await self?.refresh()
            }
        }
        configWatcher = ConfigWatcher(path: AppConfig.path) { [weak self] in
            Task { @MainActor [weak self] in
                await self?.applyConfigChange()
            }
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                await self?.refresh()
                try? await Task.sleep(for: .seconds(Self.refreshInterval))
            }
        }
    }

    /// Plays `animation` on every Claude mascot in the menu bar, or a random one on each.
    func previewAnimation(_ animation: ClawdAnimation?) {
        animationPreview = AnimationPreview(animation: animation)
    }

    /// How old a snapshot can get before the menu bar fades it: two missed refreshes, and at least
    /// a quarter of an hour.
    static let staleAge: TimeInterval = max(2 * refreshInterval, 15 * 60)

    /// Menu bar content as of now; see `menuBarSegments(at:)`.
    var menuBarSegments: [MenuBarSegment] { menuBarSegments(at: Date()) }

    /// Menu bar content as of `now`. `fetchErrors` isn't observed, but every fetch also sets
    /// `states`, so views reading this still update when it changes.
    func menuBarSegments(at now: Date) -> [MenuBarSegment] {
        Self.menuBarSegments(accounts: accounts, states: states, fetchErrors: fetchErrors, now: now)
    }

    /// Menu bar content in config order: a provider icon plus the used percentage of the
    /// selected Claude allowance (shortest-period limit for Codex), with a dot between groups.
    /// A number is stale while it's a cached copy, its account's last usage fetch failed, or it is
    /// older than `staleAge`. Renewal problems alone don't count: the usage may still be current.
    static func menuBarSegments(accounts: [AccountConfig], states: [String: AccountState],
                                fetchErrors: [String: String], now: Date) -> [MenuBarSegment] {
        var segments: [MenuBarSegment] = []
        for (index, account) in accounts.enumerated() {
            if index > 0, account.group != accounts[index - 1].group { segments.append(.separator) }
            guard let snapshot = states[account.id]?.snapshot,
                  let used = snapshot.headlineWindow(for: account)?.displayUsedPercent
            else {
                segments.append(.account(account.provider, "–"))
                continue
            }
            let stale = snapshot.staleReason != nil || fetchErrors[account.id] != nil
                || now.timeIntervalSince(snapshot.fetchedAt) > staleAge
            segments.append(.account(account.provider, "\(Int(used.rounded()))%",
                                     level: UsageLevel(used: used), stale: stale))
        }
        return segments
    }

    func refresh() async {
        await refresh(fetchingAll: true)
    }

    /// Applies an edit to accounts.json straight away: the menu shows the new order, names and
    /// groups at once, and only accounts without usage yet are fetched. An unchanged list, such
    /// as the Accounts window's own save, does nothing.
    func applyConfigChange() async {
        // Most likely an editor midway through a save; if it stays gone, the next refresh
        // writes the defaults as usual.
        guard FileManager.default.fileExists(atPath: AppConfig.path) else { return }
        // The run under way may have read the file before this edit, so look again after it.
        guard !isRefreshing else { newAccountsQueued = true; return }
        // A file that doesn't parse shows the config error and keeps the usage already shown.
        guard reloadConfig(),
              !Self.due(accounts, states: states, retryAfter: retryAfter, now: Date(), fetchingAll: false).isEmpty
        else { return }
        await refresh(fetchingAll: false)
    }

    private func refresh(fetchingAll: Bool) async {
        // A refresh asked for mid-run runs again afterwards, so it sees a config saved meanwhile.
        guard !isRefreshing else {
            if fetchingAll { refreshQueued = true } else { newAccountsQueued = true }
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        var fetchingAll = fetchingAll
        repeat {
            refreshQueued = false
            newAccountsQueued = false
            await refreshOnce(fetchingAll: fetchingAll)
            if fetchingAll { lastRefresh = Date() }
            fetchingAll = refreshQueued
        } while refreshQueued || newAccountsQueued
    }

    /// Rereads accounts.json without fetching, e.g. after a display-only edit. Returns false and
    /// sets `configError` when the file can't be read.
    @discardableResult
    func reloadConfig(from load: () throws -> [AccountConfig] = AppConfig.load) -> Bool {
        do {
            let updated = try load()
            // An unchanged list, such as a save already applied, leaves the menu alone.
            guard updated != accounts || configError != nil else { return true }
            let previous = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
            let unchanged = Set(updated.filter {
                previous[$0.id]?.provider == $0.provider
                    && previous[$0.id]?.keychainService == $0.keychainService
            }.map(\.id))
            states = states.filter { unchanged.contains($0.key) }
            retryAfter = retryAfter.filter { unchanged.contains($0.key) }
            fetchErrors = fetchErrors.filter { unchanged.contains($0.key) }
            accounts = updated
            configError = nil
            return true
        } catch {
            configError = "Could not read \(AppConfig.path): \(error.localizedDescription)"
            return false
        }
    }

    /// Accounts a refresh fetches now: all that aren't backing off, or for a config edit only
    /// those it added, which have no usage yet.
    static func due(_ accounts: [AccountConfig], states: [String: AccountState], retryAfter: [String: Date],
                    now: Date, fetchingAll: Bool) -> [AccountConfig] {
        accounts.filter {
            (retryAfter[$0.id] ?? .distantPast) <= now && (fetchingAll || states[$0.id] == nil)
        }
    }

    private func refreshOnce(fetchingAll: Bool) async {
        // Reload the config each time so edits apply without restarting.
        guard reloadConfig() else {
            // A config edit that doesn't parse keeps the renewal schedule for the regular refresh.
            if fetchingAll {
                renewalTask?.cancel()
                renewalTask = nil
            }
            return
        }
        // Reloading already updated the menu, so a queued edit that adds no account is done.
        guard fetchingAll || !Self.due(accounts, states: states, retryAfter: retryAfter,
                                       now: Date(), fetchingAll: false).isEmpty else { return }

        // Credential maintenance is independent of usage API Retry-After backoff. Every check
        // rereads the login, so external CLI renewals replace an obsolete scheduled deadline.
        let renewal = await claudeRenewal.check(accounts: accounts)
        scheduleRenewal(at: renewal.values.compactMap(\.nextCheck).min())

        let due = Self.due(accounts, states: states, retryAfter: retryAfter, now: Date(), fetchingAll: fetchingAll)
        let results = await withTaskGroup(of: (String, Result<UsageSnapshot, Error>).self) { group in
            for account in due {
                let credentials = renewal[account.id]?.credentials
                group.addTask {
                    do { return (account.id, .success(try await fetchSnapshot(for: account, claudeCredentials: credentials))) }
                    catch { return (account.id, .failure(error)) }
                }
            }
            var results: [(String, Result<UsageSnapshot, Error>)] = []
            for await result in group { results.append(result) }
            return results
        }

        for (id, result) in results {
            var state = states[id] ?? AccountState()
            switch result {
            case .success(let snapshot):
                // Don't replace fresher live data with an older cached copy.
                if snapshot.staleReason == nil || (state.snapshot?.fetchedAt ?? .distantPast) <= snapshot.fetchedAt {
                    state.snapshot = snapshot
                }
                fetchErrors[id] = snapshot.staleReason
                retryAfter[id] = nil
            case .failure(let error):
                fetchErrors[id] = (error as? FetchError)?.description ?? error.localizedDescription
                retryAfter[id] = (error as? FetchError)?.retryAfter
            }
            states[id] = state
        }
        // A renewal problem says what to do about it, so it wins over the fetch's own message.
        // Covering every account keeps it current for those waiting out a Retry-After too.
        for account in accounts {
            guard var state = states[account.id] else { continue }
            let error = renewal[account.id]?.error ?? fetchErrors[account.id]
            if state.error != error {
                state.error = error
                states[account.id] = state
            }
        }
        // Forget accounts that were removed from the config.
        let ids = Set(accounts.map(\.id))
        states = states.filter { ids.contains($0.key) }
        retryAfter = retryAfter.filter { ids.contains($0.key) }
        fetchErrors = fetchErrors.filter { ids.contains($0.key) }
        // Cache failures must not turn a successful fetch into an account error.
        try? cache?.save(accounts: accounts, snapshots: states.compactMapValues(\.snapshot))
    }

    private func scheduleRenewal(at date: Date?) {
        renewalTask?.cancel()
        renewalTask = nil
        guard let date else { return }
        ClaudeSessionRenewal.log.info("Scheduled Claude renewal check at: \(date.timeIntervalSince1970, privacy: .public)")
        renewalTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(1, date.timeIntervalSinceNow))) }
            catch { return }
            guard !Task.isCancelled else { return }
            // Clear before refresh so rescheduling doesn't cancel this task's own requests.
            self?.renewalTask = nil
            await self?.refresh()
        }
    }
}

/// Owns the observer registration so fixed-data diagnostics never subscribe to wake events.
private final class WakeObserver {
    private let token: NSObjectProtocol

    init(onWake: @escaping @Sendable () -> Void) {
        token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in onWake() }
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(token)
    }
}
