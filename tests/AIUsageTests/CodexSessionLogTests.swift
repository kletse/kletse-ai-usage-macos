import Foundation
import Testing
@testable import AIUsage

private func temporaryDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// Every line `firstLineFromEnd` hands over, in the order it hands them over.
private func linesFromEnd(_ contents: Data, chunkSize: Int) throws -> [Data] {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("log.jsonl")
    try contents.write(to: file)
    var lines: [Data] = []
    let found: Bool? = try firstLineFromEnd(of: file, chunkSize: chunkSize) { line in
        lines.append(Data(line))
        return nil
    }
    #expect(found == nil)
    return lines
}

@Test(arguments: [
    ("", [String]()),
    ("\n\n", []),
    ("a", ["a"]),
    ("a\n", ["a"]),
    ("first\nsecond\nthird", ["third", "second", "first"]),
    ("first\nsecond\nthird\n", ["third", "second", "first"]),
    ("\n\nfirst\n\n\nsecond\n\n", ["second", "first"]),
    ("short\n\(String(repeating: "x", count: 50))\nend", ["end", String(repeating: "x", count: 50), "short"]),
])
func linesFromEndAtEveryChunkSize(text: String, expected: [String]) throws {
    // Small chunks put every line across chunk boundaries, and some lines across several chunks.
    for chunkSize in [1, 2, 3, 4, 5, 7, 16, 64 * 1024] {
        let lines = try linesFromEnd(Data(text.utf8), chunkSize: chunkSize)
        #expect(lines == expected.map { Data($0.utf8) }, "chunk size \(chunkSize)")
    }
}

@Test func linesFromEndKeepRawBytesAndStopAtAMatch() throws {
    let invalid = Data([0x66, 0xFF, 0xFE, 0x67])
    let contents = Data("one\n".utf8) + invalid + Data("\ntwo\nthree\n".utf8)
    #expect(try linesFromEnd(contents, chunkSize: 3) == [Data("three".utf8), Data("two".utf8), invalid, Data("one".utf8)])

    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("log.jsonl")
    try contents.write(to: file)
    var seen = 0
    let match = try firstLineFromEnd(of: file, chunkSize: 2) { line -> String? in
        seen += 1
        return line == Data("two".utf8) ? "found" : nil
    }
    #expect(match == "found")
    #expect(seen == 2)
    #expect(throws: (any Error).self) {
        try firstLineFromEnd(of: root.appendingPathComponent("missing.jsonl")) { _ in true }
    }
}

private func rateLimitsLine(used: Int, timestamp: String = "2026-01-02T00:00:00Z") -> String {
    #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":\#(used),"window_minutes":300,"resets_at":100},"secondary":{"used_percent":4,"window_minutes":10080},"plan_type":"plus"}}}"#
}

private func writeLog(_ contents: Data, named name: String, in sessions: URL, modified: Date) throws {
    let file = sessions.appendingPathComponent(name)
    try contents.write(to: file)
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
}

private func fallbackSnapshot(_ root: URL) async throws -> UsageSnapshot {
    // No auth.json, so `fetch` goes straight to the session logs and never to the network.
    try await CodexProvider(account: AccountConfig(name: "Test", provider: .codex, dir: root.path)).fetch()
}

@Test func sessionFallbackReadsTheNewestEntryFromTheEnd() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let sessions = root.appendingPathComponent("sessions/2026/01/02")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

    // A long log: the entry wanted is near the end, after a turn with a line longer than a
    // chunk, and an older entry and invalid UTF-8 sit further back.
    let filler = #"{"type":"response_item","payload":{"text":"\#(String(repeating: "y", count: 2000))"}}"#
    var log = Data((rateLimitsLine(used: 1, timestamp: "2026-01-01T00:00:00Z") + "\n").utf8)
    log += Data([0xFF, 0xFE, 0x0A])
    log += Data(String(repeating: filler + "\n", count: 400).utf8)
    log += Data((rateLimitsLine(used: 42) + "\n").utf8)
    log += Data(#"{"type":"response_item","payload":{"text":"\#(String(repeating: "z", count: 100_000))"}}"#.utf8)
    try writeLog(log, named: "rollout-a.jsonl", in: sessions, modified: Date(timeIntervalSince1970: 1_000))

    let snapshot = try await fallbackSnapshot(root)
    #expect(snapshot.windows.map(\.usedPercent) == [42, 4])
    #expect(snapshot.windows.map(\.label) == ["5-hour", "Week"])
    #expect(snapshot.windows.first?.resetsAt == Date(timeIntervalSince1970: 100))
    #expect(snapshot.plan == "Plus")
    #expect(snapshot.fetchedAt == Dates.parseISO("2026-01-02T00:00:00Z"))
    #expect(snapshot.staleReason?.contains("auth.json") == true)
}

@Test func sessionFallbackFindsAnEntryOnTheFirstLineOrWithBadBytes() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let sessions = root.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

    // The only entry is the first line, with nothing after it but a long tail.
    let tail = String(repeating: #"{"payload":{"other":true}}"# + "\n", count: 5_000)
    try writeLog(Data((rateLimitsLine(used: 7) + "\n" + tail).utf8), named: "first.jsonl",
                 in: sessions, modified: Date(timeIntervalSince1970: 1_000))
    #expect(try await fallbackSnapshot(root).windows.first?.usedPercent == 7)

    // Invalid UTF-8 inside the entry's own line is replaced, and the entry still counts.
    var damaged = Data(rateLimitsLine(used: 9).replacingOccurrences(of: "token_count", with: "token_\u{1}").utf8)
    damaged[damaged.firstIndex(of: 0x01)!] = 0xFF
    try writeLog(damaged, named: "damaged.jsonl", in: sessions, modified: Date(timeIntervalSince1970: 2_000))
    #expect(try await fallbackSnapshot(root).windows.first?.usedPercent == 9)
}

@Test func sessionFallbackMovesOnToOlderLogs() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let sessions = root.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

    try writeLog(Data((rateLimitsLine(used: 15) + "\n").utf8), named: "older.jsonl",
                 in: sessions, modified: Date(timeIntervalSince1970: 1_000))
    // Newer logs without a usable entry: a session that hasn't finished a turn, an empty file, a
    // broken entry and one that can't be opened.
    try writeLog(Data(#"{"payload":{"type":"session_meta"}}"#.utf8), named: "fresh.jsonl",
                 in: sessions, modified: Date(timeIntervalSince1970: 2_000))
    try writeLog(Data(), named: "empty.jsonl", in: sessions, modified: Date(timeIntervalSince1970: 3_000))
    try writeLog(Data(#"{"payload":{"rate_limits":"#.utf8), named: "broken.jsonl",
                 in: sessions, modified: Date(timeIntervalSince1970: 4_000))
    let locked = sessions.appendingPathComponent("locked.jsonl")
    try writeLog(Data((rateLimitsLine(used: 99) + "\n").utf8), named: "locked.jsonl",
                 in: sessions, modified: Date(timeIntervalSince1970: 5_000))
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }

    #expect(try await fallbackSnapshot(root).windows.first?.usedPercent == 15)

    // Only the five newest logs are read.
    try writeLog(Data(), named: "newest.jsonl", in: sessions, modified: Date(timeIntervalSince1970: 6_000))
    await #expect(throws: FetchError.self) { try await fallbackSnapshot(root) }
}
