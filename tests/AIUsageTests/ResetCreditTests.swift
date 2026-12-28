import Foundation
import Testing
@testable import AIUsage

private func decode<T: Decodable>(_ text: String, as type: T.Type) throws -> T {
    try JSONDecoder().decode(type, from: Data(text.utf8))
}

@Test func codexResetCount() throws {
    #expect(try decode("{}", as: CodexUsage.self).resetCount == nil)
    #expect(try decode(#"{"rate_limit_reset_credits":{}}"#, as: CodexUsage.self).resetCount == nil)
    #expect(try decode(#"{"rate_limit_reset_credits":{"available_count":0}}"#, as: CodexUsage.self).resetCount == 0)
    #expect(try decode(#"{"rate_limit_reset_credits":{"available_count":2}}"#, as: CodexUsage.self).resetCount == 2)
    #expect(try decode(#"{"rate_limit_reset_credits":{"available_count":-1}}"#, as: CodexUsage.self).resetCount == 0)
}

@Test func codexResetCreditsListing() throws {
    let now = try #require(Dates.parseISO("2026-12-10T12:00:00Z"))
    let long = String(repeating: "x", count: 200)
    let listing = try decode("""
    {"credits":[
      {"status":"available","is_supported_by_plan":true,"title":"Full reset (Weekly + 5 hr)","expires_at":"2026-12-26T04:40:09.215427Z"},
      {"status":"available","title":"Sooner","expires_at":"2026-12-12T20:02:54.664305Z"},
      {"status":"redeemed","title":"Used","expires_at":"2026-12-20T00:00:00Z"},
      {"status":"available","is_supported_by_plan":false,"title":"Other plan","expires_at":"2026-12-20T00:00:00Z"},
      {"status":"available","title":"Expired","expires_at":"2026-12-01T00:00:00Z"},
      {"status":"available","title":"\(long)"},
      {"status":"available","title":"  ","expires_at":"2026-12-24T00:00:00Z"},
      {"status":"available","title":7,"expires_at":"not a date"},
      "junk"
    ]}
    """, as: CodexResetCredits.self)
    let credits = listing.available(now: now)
    #expect(credits.map(\.title) == ["Sooner", nil, "Full reset (Weekly + 5 hr)", String(long.prefix(80)), nil])
    #expect(credits[0].expiresAt == Dates.parseISO("2026-12-12T20:02:54Z"))
    #expect(credits[1].expiresAt == Dates.parseISO("2026-12-24T00:00:00Z"))
    // Unknown expiries come last, in the order listed.
    #expect(credits[3].expiresAt == nil && credits[4].expiresAt == nil)

    let many = (0..<30).map { #"{"status":"available","expires_at":"2026-12-\#(String(format: "%02d", 31 - $0 % 20))T00:00:00Z"}"# }
    let capped = try decode(#"{"credits":[\#(many.joined(separator: ","))]}"#, as: CodexResetCredits.self).available(now: now)
    #expect(capped.count == ResetCredit.maxCount)
    #expect(capped.map { $0.expiresAt! } == capped.map { $0.expiresAt! }.sorted())

    #expect(try decode(#"{"credits":"no"}"#, as: CodexResetCredits.self).available(now: now).isEmpty)
    #expect(try decode("{}", as: CodexResetCredits.self).available(now: now).isEmpty)
}

@Test func codexResetCreditsFetch() async throws {
    let now = try #require(Dates.parseISO("2026-12-10T12:00:00Z"))
    let listing = Data(#"{"credits":[{"status":"available","title":"Full reset","expires_at":"2026-12-12T00:00:00Z"}]}"#.utf8)
    var asked = 0
    func resets(_ count: Int?, _ response: (Data, Int)?) async -> [ResetCredit]? {
        await CodexResetCredits.resetCredits(count: count, now: now) {
            asked += 1
            return response
        }
    }

    // The listing is only asked for when the usage response says there is something in it.
    #expect(await resets(nil, (listing, 200)) == nil)
    #expect(await resets(0, (listing, 200)) == [])
    #expect(asked == 0)
    #expect(await resets(2, (listing, 200)) == [ResetCredit(title: "Full reset", expiresAt: Dates.parseISO("2026-12-12T00:00:00Z"))])
    #expect(asked == 1)

    // A listing that can't be read still shows the count, without titles or dates.
    let placeholders = [ResetCredit(), ResetCredit()]
    #expect(await resets(2, (Data(), 500)) == placeholders)
    #expect(await resets(2, (listing, 429)) == placeholders)
    #expect(await resets(2, nil) == placeholders)
    #expect(await resets(2, (Data("not json".utf8), 200)) == placeholders)
    #expect(await resets(50, nil)?.count == ResetCredit.maxCount)
}

@Test func claudeResets() throws {
    let now = try #require(Dates.parseISO("2026-12-20T12:00:00Z"))
    let limits = #"{"kind":"weekly_scoped","percent":6,"scope":{"model":{"display_name":"Fable"}}}"#
    func resets(_ grants: String, eligible: Bool = true, limits: String = limits) throws -> [ResetCredit]? {
        try decode(#"{"limits":[\#(limits)],"cedar_ember":{"eligible":\#(eligible),"grants":[\#(grants)]}}"#, as: ClaudeUsage.self)
            .resetCredits(now: now)
    }
    let fable = #"{"label":"New model launch: one Fable reset","resets_left":1,"starts_at":"2026-11-09T18:00:00+00:00","ends_at":"2027-03-09T07:59:00+00:00","clears":["five_hour","seven_day_overage_included"]}"#
    let full = #"{"label":"One full limit reset","resets_left":2,"ends_at":"2026-12-25T07:59:00+00:00","clears":["five_hour","seven_day","seven_day_overage_included"]}"#
    let hidden = """
    {"label":"Used","resets_left":0,"ends_at":"2027-03-09T07:59:00+00:00","clears":["five_hour"]},
    {"label":"Expired","resets_left":1,"ends_at":"2026-12-20T12:00:00+00:00","clears":["five_hour"]},
    {"label":"Not started","resets_left":1,"starts_at":"2026-12-21T00:00:00+00:00","clears":["five_hour"]},
    {"label":"No count"}, "junk"
    """

    // Each reset left gets its own entry, soonest to expire first, named after what it refills.
    let held = try #require(try resets("\(fable),\(hidden),\(full)"))
    #expect(held.map(\.title) == ["Full reset (Weekly + 5 hr)", "Full reset (Weekly + 5 hr)", "Fable reset (Fable + 5 hr)"])
    #expect(held.first?.expiresAt == Dates.parseISO("2026-12-25T07:59:00Z"))
    #expect(held.last?.expiresAt == Dates.parseISO("2027-03-09T07:59:00Z"))

    func title(_ clears: String) throws -> String? {
        try resets(#"{"label":" Gift ","resets_left":1,"clears":[\#(clears)]}"#)?.first?.title
    }
    #expect(try title(#""seven_day""#) == "Weekly reset")
    #expect(try title(#""seven_day_overage_included""#) == "Fable reset")
    #expect(try title(#""five_hour""#) == "5-hour reset")
    // Limits not known here, or a model the response doesn't name, leave the service's label.
    #expect(try title(#""five_hour","new_limit""#) == "Gift")
    #expect(try title("") == "Gift")
    #expect(try resets(fable, limits: "")?.first?.title == "New model launch: one Fable reset")

    #expect(try resets("") == [])
    #expect(try resets(fable, eligible: false) == [])
    #expect(try resets(#"{"resets_left":50}"#)?.count == ResetCredit.maxCount)
}

@Test func claudeResetsNeverCostTheUsage() throws {
    let now = Date()
    let limits = #""limits":[{"kind":"session","percent":12}]"#
    #expect(try decode("{\(limits)}", as: ClaudeUsage.self).resetCredits(now: now) == nil)
    #expect(try decode(#"{\#(limits),"cedar_ember":null}"#, as: ClaudeUsage.self).resetCredits(now: now) == nil)
    for odd in [#""no""#, "[]", #"{"grants":"no"}"#, #"{"eligible":"no","grants":[7]}"#] {
        let usage = try decode(#"{\#(limits),"cedar_ember":\#(odd)}"#, as: ClaudeUsage.self)
        #expect(usage.windows().map(\.usedPercent) == [12])
        #expect(usage.resetCredits(now: now) == [])
    }
}

@Test func claudeUserAgentNamesTheInstalledVersion() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-usage-ua-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    // Homebrew keeps the binary in a folder named after the version; the native installer names
    // the binary itself after it.
    for target in ["claude-code/2.1.400/claude", "versions/2.1.400"] {
        let binary = root.appendingPathComponent(target)
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: binary)
        let link = root.appendingPathComponent("claude")
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)
        #expect(ClaudeProvider.userAgent(executable: link) == "claude-cli/2.1.400 (external, cli)")
    }
    let fallback = ClaudeProvider.userAgent(executable: nil)
    #expect(fallback.wholeMatch(of: #/claude-cli/\d+\.\d+\.\d+ \(external, cli\)/#) != nil)
    #expect(ClaudeProvider.userAgent(executable: URL(fileURLWithPath: "/usr/local/bin/claude-without-version")) == fallback)
}

@Test func resetCreditExpiry() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let soon = ResetCredit(title: "Soon", expiresAt: now.addingTimeInterval(30 * 3_600))
    let later = ResetCredit(title: nil, expiresAt: now.addingTimeInterval(370 * 3_600))
    let unknown = ResetCredit()
    #expect(soon.expiresSoon(at: now) && !later.expiresSoon(at: now) && !unknown.expiresSoon(at: now))
    #expect(!soon.hasExpired(at: now) && soon.hasExpired(at: now.addingTimeInterval(30 * 3_600)))
    #expect(!unknown.hasExpired(at: .distantFuture))
    #expect(ResetCreditRow.expiryText(soon, now: now) == "1d 6h")
    #expect(ResetCreditRow.expiryText(later, now: now) == "15d 10h")
    #expect(ResetCreditRow.expiryText(soon, now: now.addingTimeInterval(26 * 3_600 + 60)) == "3h 59m")
    #expect(ResetCreditRow.expiryText(soon, now: now.addingTimeInterval(29.5 * 3_600)) == "30m")
    #expect(ResetCreditRow.expiryText(unknown, now: now) == "–")
}

@Test func resetCreditsSurviveTheSnapshotCache() throws {
    let snapshot = UsageSnapshot(
        windows: [], fetchedAt: Date(timeIntervalSince1970: 100),
        resetCredits: [ResetCredit(title: "Full reset", expiresAt: Date(timeIntervalSince1970: 200)), ResetCredit()])
    let decoded = try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(snapshot))
    #expect(decoded.resetCredits == snapshot.resetCredits)

    // Snapshots cached before resets were read have no such field.
    let old = try decode(#"{"windows":[],"fetchedAt":100,"identity":"sample@example.com"}"#, as: UsageSnapshot.self)
    #expect(old.resetCredits == nil)
    #expect(old.identity == "sample@example.com")
}
