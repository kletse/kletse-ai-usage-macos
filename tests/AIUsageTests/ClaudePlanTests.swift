import Foundation
import Testing
@testable import AIUsage

private func login(_ oauth: String) -> ClaudeCredentials? {
    ClaudeCredentials.parse(Data(#"{"claudeAiOauth":{"accessToken":"fixture-token",\#(oauth)}}"#.utf8), source: .file)
}

/// A Claude account whose `CLAUDE_CONFIG_DIR` holds only the given `.claude.json`.
private func withStateFile<T>(_ json: String, _ body: (ClaudeProvider) async throws -> T) async throws -> T {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try json.write(to: root.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
    return try await body(ClaudeProvider(account: AccountConfig(name: "Test", provider: .claude, dir: root.path)))
}

@Test func claudePlanNames() {
    #expect(ClaudeProvider.planName(organizationType: "claude_max") == "Max")
    #expect(ClaudeProvider.planName(organizationType: "claude_pro") == "Pro")
    #expect(ClaudeProvider.planName(organizationType: "claude_team") == "Team")
    #expect(ClaudeProvider.planName(organizationType: "claude_enterprise") == "Enterprise")
    #expect(ClaudeProvider.planName(organizationType: "claude_free") == "Free")
    #expect(ClaudeProvider.planName(organizationType: "max") == "Max")
    #expect(ClaudeProvider.planName(organizationType: nil) == nil)
}

@Test func claudeMaxTiers() {
    #expect(ClaudeProvider.planName(organizationType: "claude_max", rateLimitTier: "default_claude_max_5x") == "Max 5x")
    #expect(ClaudeProvider.planName(organizationType: "claude_max", rateLimitTier: "default_claude_max_20x") == "Max 20x")
    #expect(ClaudeProvider.planName(organizationType: "max", rateLimitTier: "default_claude_max_20x") == "Max 20x")
    #expect(ClaudeProvider.planName(organizationType: "claude_max", rateLimitTier: nil) == "Max")
    for malformed in ["default_claude_max_bogus", "default_claude_max_x", "default_claude_max_1000x",
                      "default_claude_max_20x_beta", "default_claude_max_20", ""] {
        #expect(ClaudeProvider.planName(organizationType: "claude_max", rateLimitTier: malformed) == "Max")
    }
    #expect(ClaudeProvider.planName(organizationType: "claude_pro", rateLimitTier: "default_claude_max_5x") == "Pro")
    #expect(ClaudeProvider.planName(organizationType: "claude_team", rateLimitTier: "default_claude_max_20x") == "Team")
    #expect(ClaudeProvider.planName(organizationType: nil, rateLimitTier: "default_claude_max_5x") == nil)
}

@Test func claudeCredentialsRateLimitTier() throws {
    let credentials = try #require(login(#""subscriptionType":"max","rateLimitTier":"default_claude_max_20x""#))
    #expect(credentials.subscriptionType == "max")
    #expect(credentials.rateLimitTier == "default_claude_max_20x")
    #expect(try #require(login(#""subscriptionType":"pro""#)).rateLimitTier == nil)
}

@Test func claudePlanFromStateAndLogin() async throws {
    let maxLogin = try #require(login(#""subscriptionType":"max","rateLimitTier":"default_claude_max_20x""#))
    let bareLogin = try #require(login(#""subscriptionType":"pro""#))

    // The state file's organization and tier win over the login's.
    try await withStateFile(#"{"oauthAccount":{"organizationType":"claude_max","organizationRateLimitTier":"default_claude_max_5x"}}"#) { provider in
        let state = provider.readState()
        #expect(state.plan == "Max 5x")
        #expect(state.plan(fallingBackTo: maxLogin) == "Max 5x")
    }
    // The user tier stands in when the organization doesn't name one.
    try await withStateFile(#"{"oauthAccount":{"organizationType":"claude_max","organizationRateLimitTier":"","userRateLimitTier":"default_claude_max_20x"}}"#) { provider in
        #expect(provider.readState().plan == "Max 20x")
    }
    // The login fills in the tier, or the whole plan, when the state file doesn't say.
    try await withStateFile(#"{"oauthAccount":{"organizationType":"claude_max"}}"#) { provider in
        let state = provider.readState()
        #expect(state.plan == "Max")
        #expect(state.plan(fallingBackTo: maxLogin) == "Max 20x")
        #expect(state.plan(fallingBackTo: bareLogin) == "Max")
    }
    try await withStateFile("{}") { provider in
        let state = provider.readState()
        #expect(state.plan == nil)
        #expect(state.plan(fallingBackTo: maxLogin) == "Max 20x")
        #expect(state.plan(fallingBackTo: bareLogin) == "Pro")
    }
}

@Test func claudeCachedPlanUsesStateFile() async throws {
    let state = #"{"oauthAccount":{"emailAddress":"you@example.com","organizationType":"claude_max","userRateLimitTier":"default_claude_max_5x"},"cachedUsageUtilization":{"fetchedAtMs":1800000000000,"utilization":{"five_hour":{"utilization":12}}}}"#
    var expired = try #require(login(#""rateLimitTier":"default_claude_max_20x""#))
    expired.expiresAt = Date(timeIntervalSince1970: 1)
    let snapshot = try await withStateFile(state) { try await $0.fetch(credentials: expired) }
    #expect(snapshot.plan == "Max 5x")
    #expect(snapshot.identity == "you@example.com")
    #expect(snapshot.staleReason != nil)
}

@Test func claudeCachedPlanFallsBackToTheLogin() async throws {
    // The state file says Max without a tier; the expired login still names it.
    let state = #"{"oauthAccount":{"emailAddress":"you@example.com","organizationType":"claude_max"},"cachedUsageUtilization":{"fetchedAtMs":1800000000000,"utilization":{"five_hour":{"utilization":12}}}}"#
    var expired = try #require(login(#""rateLimitTier":"default_claude_max_20x""#))
    expired.expiresAt = Date(timeIntervalSince1970: 1)
    let snapshot = try await withStateFile(state) { try await $0.fetch(credentials: expired) }
    #expect(snapshot.plan == "Max 20x")
    #expect(snapshot.staleReason != nil)
}
