import Foundation
import Testing
@testable import AIUsage

/// Counts watcher callbacks so a test can wait for the next one.
private final class Changes: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func record() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }

    /// Waits until `target` callbacks have arrived, for at most `timeout` seconds.
    func reach(_ target: Int, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while value < target {
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Gives a stray callback time to arrive, then reports whether the count is still `expected`.
    func stays(_ expected: Int) async -> Bool {
        try? await Task.sleep(for: .milliseconds(300))
        return value == expected
    }
}

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeInPlace(_ text: String, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data(text.utf8))
}

@Test func watcherFollowsReplacedDeletedAndRecreatedFile() async throws {
    let root = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("accounts.json")
    try Data("[]".utf8).write(to: url, options: .atomic)
    let changes = Changes()
    let watcher = ConfigWatcher(path: url.path, delay: 0.05) { changes.record() }

    try Data("[1]".utf8).write(to: url, options: .atomic)
    #expect(await changes.reach(1))
    // Still watching after the file was swapped for a new one.
    try Data("[1, 2]".utf8).write(to: url, options: .atomic)
    #expect(await changes.reach(2))
    try writeInPlace("[1, 2, 3]", to: url)
    #expect(await changes.reach(3))
    try FileManager.default.removeItem(at: url)
    #expect(await changes.reach(4))
    try Data("[]".utf8).write(to: url, options: .atomic)
    #expect(await changes.reach(5))
    // Other files in the folder, like the snapshot cache, don't count.
    try Data("{}".utf8).write(to: root.appendingPathComponent("snapshots.json"), options: .atomic)
    #expect(await changes.stays(5))
    withExtendedLifetime(watcher) {}
}

@Test func watcherFollowsSymlinkToAnotherFolder() async throws {
    let root = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appendingPathComponent("config")
    let dotfiles = root.appendingPathComponent("dotfiles")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
    let link = config.appendingPathComponent("accounts.json")
    let target = dotfiles.appendingPathComponent("accounts.json")
    try Data("[]".utf8).write(to: target, options: .atomic)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../dotfiles/accounts.json")
    #expect(ConfigWatcher.chain(of: link.path).count == 2)
    let changes = Changes()
    let watcher = ConfigWatcher(path: link.path, delay: 0.05) { changes.record() }

    try Data("[1]".utf8).write(to: target, options: .atomic)
    #expect(await changes.reach(1))
    try writeInPlace("[1, 2]", to: target)
    #expect(await changes.reach(2))
    // Pointing the link elsewhere counts, and the new target is watched from then on.
    let other = dotfiles.appendingPathComponent("other.json")
    try Data("[3]".utf8).write(to: other, options: .atomic)
    #expect(await changes.stays(2))
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: other.path)
    #expect(await changes.reach(3))
    try Data("[3, 4]".utf8).write(to: other, options: .atomic)
    #expect(await changes.reach(4))
    // A dangling link is watched too, so the target coming back counts.
    try FileManager.default.removeItem(at: other)
    #expect(await changes.reach(5))
    try Data("[]".utf8).write(to: other, options: .atomic)
    #expect(await changes.reach(6))
    withExtendedLifetime(watcher) {}
}

@Test func watcherNoticesConfigInFolderCreatedLater() async throws {
    let root = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("ai-usage")
    let url = folder.appendingPathComponent("accounts.json")
    let changes = Changes()
    let watcher = ConfigWatcher(path: url.path, delay: 0.05) { changes.record() }

    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("[]".utf8).write(to: url, options: .atomic)
    #expect(await changes.reach(1))
    try Data("[1]".utf8).write(to: url, options: .atomic)
    #expect(await changes.reach(2))
    withExtendedLifetime(watcher) {}
}

@Test func watcherIsReleasedAndStopsCalling() async throws {
    let root = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("accounts.json")
    try Data("[]".utf8).write(to: url, options: .atomic)
    let changes = Changes()
    weak var released: ConfigWatcher?
    do {
        let watcher = ConfigWatcher(path: url.path, delay: 0.05) { changes.record() }
        released = watcher
    }
    #expect(released == nil)
    try Data("[1]".utf8).write(to: url, options: .atomic)
    #expect(await changes.stays(0))
}

@Test @MainActor func configEditKeepsUsageAndFetchesOnlyNewAccounts() throws {
    let snapshot = UsageSnapshot(windows: [], fetchedAt: Date(timeIntervalSince1970: 100))
    let claude = AccountConfig(name: "Claude", group: "Work", provider: .claude, dir: "/fixture/claude")
    let codex = AccountConfig(name: "Codex", group: "Work", provider: .codex, dir: "/fixture/codex")
    let store = UsageStore(fixed: [(claude, snapshot), (codex, snapshot)])

    // Reordered, regrouped and a new usage type: usage stays and nothing needs fetching.
    var weekly = claude
    weekly.group = "Personal"
    weekly.claudeUsageType = .week
    #expect(store.reloadConfig { [codex, weekly] })
    #expect(store.accounts == [codex, weekly])
    #expect(store.states[claude.id]?.snapshot != nil)
    #expect(store.states[codex.id]?.snapshot != nil)
    let now = Date()
    #expect(UsageStore.due(store.accounts, states: store.states, retryAfter: [:], now: now, fetchingAll: false).isEmpty)
    #expect(UsageStore.due(store.accounts, states: store.states, retryAfter: [:], now: now, fetchingAll: true).count == 2)

    // A new account is the only one due, unless it is backing off.
    let added = AccountConfig(name: "Second", provider: .claude, dir: "/fixture/second")
    #expect(store.reloadConfig { [codex, weekly, added] })
    #expect(UsageStore.due(store.accounts, states: store.states, retryAfter: [:], now: now, fetchingAll: false) == [added])
    #expect(UsageStore.due(store.accounts, states: store.states, retryAfter: [added.id: now.addingTimeInterval(60)],
                           now: now, fetchingAll: false).isEmpty)

    // A file that doesn't parse shows an error and keeps what's shown.
    #expect(!store.reloadConfig { throw FetchError("Synthetic parse failure") })
    #expect(store.configError != nil)
    #expect(store.accounts == [codex, weekly, added])
    #expect(store.states[codex.id]?.snapshot != nil)
    #expect(store.reloadConfig { [codex, weekly, added] })
    #expect(store.configError == nil)

    // Removed accounts drop out; one switched to another provider starts over.
    var switched = codex
    switched.provider = .claude
    #expect(store.reloadConfig { [switched] })
    #expect(store.states[claude.id] == nil)
    #expect(store.states[codex.id] == nil)
    #expect(UsageStore.due(store.accounts, states: store.states, retryAfter: [:], now: now, fetchingAll: false) == [switched])
}
