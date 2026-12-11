import Foundation
import Testing
@testable import AIUsage

private func temporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func permissions(_ path: String) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber).intValue
}

private func contents(of directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
}

private let account = AccountConfig(name: "Claude", provider: .claude, dir: "~/.claude")

@Test func configSaveWritesThroughASymlinkAndKeepsItsMode() throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dotfiles = root.appendingPathComponent("dotfiles")
    let target = dotfiles.appendingPathComponent("accounts.json")
    try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
    try Data(#"[{"name":"Old","provider":"codex","dir":"~/.codex"}]"#.utf8).write(to: target)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    let config = root.appendingPathComponent("config")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    let link = config.appendingPathComponent("accounts.json")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)

    try AppConfig.save([account], to: link)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
    #expect(try AppConfig.decode(Data(contentsOf: target)) == [account])
    #expect(try permissions(target.path) == 0o600)
    #expect(try contents(of: dotfiles) == ["accounts.json"])
    #expect(try contents(of: config) == ["accounts.json"])
}

@Test func configSaveFollowsChainedRelativeAndAbsoluteLinks() throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    for folder in ["config", "middle", "dotfiles"] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    let target = root.appendingPathComponent("dotfiles/accounts.json")
    try Data("[]".utf8).write(to: target)
    let middle = root.appendingPathComponent("middle/accounts.json")
    try FileManager.default.createSymbolicLink(atPath: middle.path, withDestinationPath: target.path)
    let link = root.appendingPathComponent("config/accounts.json")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../middle/accounts.json")

    try AppConfig.save([account], to: link)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "../middle/accounts.json")
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: middle.path) == target.path)
    #expect(try AppConfig.decode(Data(contentsOf: target)) == [account])
}

@Test func configSaveKeepsAFilesModeAndGivesANewOneReadableMode() throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let existing = root.appendingPathComponent("existing.json")
    try Data("[]".utf8).write(to: existing)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: existing.path)
    try AppConfig.save([account], to: existing)
    #expect(try permissions(existing.path) == 0o600)

    let new = root.appendingPathComponent("new/accounts.json")
    try AppConfig.save([account], to: new)
    #expect(try permissions(new.path) == 0o644)
    #expect(try AppConfig.decode(Data(contentsOf: new)) == [account])
}

@Test func firstRunFillsInADanglingSymlink() throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("dotfiles/ai-usage/accounts.json")
    let link = root.appendingPathComponent("accounts.json")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
    #expect(!FileManager.default.fileExists(atPath: link.path))

    #expect(try AppConfig.load(from: link.path, defaults: [account]) == [account])
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
    #expect(try AppConfig.decode(Data(contentsOf: target)) == [account])
    #expect(try permissions(target.path) == 0o644)
    // Once the target exists, the link reads as an ordinary config.
    #expect(try AppConfig.load(from: link.path, defaults: []) == [account])
}

@Test func configSaveRefusesALinkLoop() throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let link = root.appendingPathComponent("accounts.json")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "accounts.json")
    #expect(throws: FetchError.self) { try AppConfig.save([account], to: link) }
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "accounts.json")
}

@Test func configSaveWritesKeysInTheReadmesOrder() throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("accounts.json")
    let full = AccountConfig(name: "Work", group: "Office", short: "W", provider: .claude, dir: "~/.claude-work",
                             keychainService: "custom", usageType: .week)
    let plain = AccountConfig(name: "Codex", provider: .codex, dir: "~/.codex")
    try AppConfig.save([full, plain], to: url)
    #expect(try String(contentsOf: url, encoding: .utf8) == """
        [
          {
            "name" : "Work",
            "group" : "Office",
            "provider" : "claude",
            "dir" : "~/.claude-work",
            "usageType" : "week",
            "keychainService" : "custom",
            "short" : "W"
          },
          {
            "name" : "Codex",
            "provider" : "codex",
            "dir" : "~/.codex"
          }
        ]

        """)
}

@Test func configSaveRoundTripsAwkwardText() throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("accounts.json")
    let accounts = [
        AccountConfig(name: #"Quote " and \ back"#, group: "Café ☕️", provider: .claude, dir: "/a/b c/\td",
                      usageType: .session),
        AccountConfig(name: "Line\nbreak", provider: .codex, dir: "~/.codex"),
    ]
    try AppConfig.save(accounts, to: url)
    #expect(try AppConfig.decode(Data(contentsOf: url)) == accounts)
    #expect(try String(contentsOf: url, encoding: .utf8).contains(#""dir" : "/a/b c/\td""#))
    try AppConfig.save([], to: url)
    #expect(try AppConfig.decode(Data(contentsOf: url)).isEmpty)
}
