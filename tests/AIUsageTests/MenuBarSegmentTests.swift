import Foundation
import Testing
@testable import AIUsage

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let codex = AccountConfig(name: "Codex", provider: .codex, dir: "~/.codex")

private func snapshot(used: Double, age: TimeInterval = 0, staleReason: String? = nil) -> UsageSnapshot {
    UsageSnapshot(windows: [UsageWindow(label: "5-hour", usedPercent: used, period: 18000)],
                  fetchedAt: now.addingTimeInterval(-age), staleReason: staleReason)
}

@MainActor private func segment(_ state: AccountState?, fetchError: String? = nil) -> MenuBarSegment? {
    UsageStore.menuBarSegments(accounts: [codex], states: state.map { [codex.id: $0] } ?? [:],
                               fetchErrors: fetchError.map { [codex.id: $0] } ?? [:], now: now).first
}

@Test(arguments: [(0, UsageLevel.normal), (74.9, .normal), (75, .warning), (89.9, .warning),
                  (90, .critical), (100, .critical), (130, .critical)])
@MainActor func numberLevelFollowsTheMeterThresholds(used: Double, level: UsageLevel) {
    let result = segment(AccountState(snapshot: snapshot(used: used)))
    guard case .account(.codex, _, let actual, let stale) = result else {
        Issue.record("Expected an account segment")
        return
    }
    #expect(actual == level)
    #expect(!stale)
}

@Test @MainActor func cachedSnapshotIsStale() {
    let result = segment(AccountState(snapshot: snapshot(used: 40, staleReason: "Saved usage")))
    #expect(result == .account(.codex, "40%", level: .normal, stale: true))
}

@Test @MainActor func failedFetchIsStale() {
    let result = segment(AccountState(snapshot: snapshot(used: 80), error: "Timed out"), fetchError: "Timed out")
    #expect(result == .account(.codex, "80%", level: .warning, stale: true))
}

/// A renewal problem shows as the account's error, but the usage it has was still fetched.
@Test @MainActor func renewalErrorAloneIsNotStale() {
    let result = segment(AccountState(snapshot: snapshot(used: 80), error: "Log in again"))
    #expect(result == .account(.codex, "80%", level: .warning, stale: false))
}

@Test @MainActor func oldSnapshotIsStale() {
    #expect(UsageStore.staleAge == 15 * 60)
    let fresh = segment(AccountState(snapshot: snapshot(used: 20, age: UsageStore.staleAge)))
    #expect(fresh == .account(.codex, "20%", level: .normal, stale: false))
    let old = segment(AccountState(snapshot: snapshot(used: 20, age: UsageStore.staleAge + 1)))
    #expect(old == .account(.codex, "20%", level: .normal, stale: true))
}

@Test @MainActor func missingNumberIsNeitherColoredNorFaded() {
    #expect(segment(nil, fetchError: "Timed out") == .account(.codex, "–", level: .normal, stale: false))
    let empty = UsageSnapshot(windows: [], fetchedAt: now.addingTimeInterval(-3_600), staleReason: "Saved usage")
    #expect(segment(AccountState(snapshot: empty)) == .account(.codex, "–", level: .normal, stale: false))
}

@Test @MainActor func storeSegmentsUseTheirSnapshotsAge() {
    let store = UsageStore(fixed: [(codex, snapshot(used: 95, age: 3_600))])
    #expect(store.menuBarSegments(at: now) == [.account(.codex, "95%", level: .critical, stale: true)])
    #expect(store.menuBarSegments(at: now.addingTimeInterval(-3_600))
        == [.account(.codex, "95%", level: .critical, stale: false)])
}
