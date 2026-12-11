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
    #expect(capped.count == CodexResetCredits.maxCount)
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
    #expect(await resets(50, nil)?.count == CodexResetCredits.maxCount)
}

@Test func resetCreditExpiry() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let soon = ResetCredit(title: "Soon", expiresAt: now.addingTimeInterval(30 * 3_600))
    let later = ResetCredit(title: nil, expiresAt: now.addingTimeInterval(370 * 3_600))
    let unknown = ResetCredit()
    #expect(soon.expiresSoon(at: now) && !later.expiresSoon(at: now) && !unknown.expiresSoon(at: now))
    #expect(!soon.hasExpired(at: now) && soon.hasExpired(at: now.addingTimeInterval(30 * 3_600)))
    #expect(!unknown.hasExpired(at: .distantFuture))
    #expect(ResetCreditRow.expiryText(soon, now: now) == "Expires in 1d 6h")
    #expect(ResetCreditRow.expiryText(later, now: now) == "Expires in 15d 10h")
    #expect(ResetCreditRow.expiryText(soon, now: now.addingTimeInterval(26 * 3_600 + 60)) == "Expires in 3h 59m")
    #expect(ResetCreditRow.expiryText(soon, now: now.addingTimeInterval(29.5 * 3_600)) == "Expires in 30m")
    #expect(ResetCreditRow.expiryText(unknown, now: now) == "Expiry unknown")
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
