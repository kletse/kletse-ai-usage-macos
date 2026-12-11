import Foundation

enum Provider: String, Codable, Sendable {
    case claude
    case codex
}

enum ClaudeUsageType: String, Codable, Sendable {
    case session
    case week

    /// A hand-edited value that isn't recognised falls back to Session instead of failing the
    /// whole accounts file over one display preference.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ClaudeUsageType(rawValue: raw.lowercased()) ?? .session
    }
}

/// One entry in `~/.config/ai-usage/accounts.json`.
struct AccountConfig: Codable, Sendable, Identifiable, Hashable {
    /// Name shown in the dropdown.
    var name: String
    /// Accounts with the same group sit together; a dot separates groups in the menu bar.
    var group: String?
    /// Optional legacy short label, retained for config compatibility.
    var short: String?
    var provider: Provider
    /// Claude: the `CLAUDE_CONFIG_DIR` (use "~/.claude" for the default login).
    /// Codex: the `CODEX_HOME` (use "~/.codex" for the default login).
    var dir: String
    /// Optional override for the Claude keychain service name.
    var keychainService: String?
    /// Claude headline preference. Missing in older configs means Session.
    var usageType: ClaudeUsageType?

    var claudeUsageType: ClaudeUsageType {
        get { usageType ?? .session }
        set { usageType = newValue }
    }

    var id: String { name + "|" + dir }

    var expandedDir: String { expandTilde(dir) }
}

enum AppConfig {
    /// `AI_USAGE_CONFIG` overrides the location, for the live app; diagnostic commands never load it.
    static let path = ProcessInfo.processInfo.environment["AI_USAGE_CONFIG"].map(expandTilde)
        ?? expandTilde("~/.config/ai-usage/accounts.json")
    static var directory: String { (path as NSString).deletingLastPathComponent }

    static var defaults: [AccountConfig] {
        discoveredDefaults { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: expandTilde(path), isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
    }

    static func discoveredDefaults(exists: (String) -> Bool) -> [AccountConfig] {
        [
            AccountConfig(name: "Claude", provider: .claude, dir: "~/.claude"),
            AccountConfig(name: "Codex", provider: .codex, dir: "~/.codex"),
        ].filter { exists($0.dir) }
    }

    struct DuplicateAccount: LocalizedError {
        let name: String
        var errorDescription: String? { "Duplicate account: \(name). Each name and directory pair must be unique." }
    }

    static func decode(_ data: Data) throws -> [AccountConfig] {
        let accounts = try JSONDecoder().decode([AccountConfig].self, from: data)
        var ids = Set<String>()
        for account in accounts where !ids.insert(account.id).inserted {
            throw DuplicateAccount(name: account.name)
        }
        return accounts
    }

    static func save(_ accounts: [AccountConfig], to url: URL = URL(fileURLWithPath: path)) throws {
        for account in accounts {
            guard !account.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !account.dir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw FetchError("Each account needs a name and directory.")
            }
        }
        let data = try encode(accounts)
        // The rows are written by hand below, so check they read back as exactly what was saved.
        guard try decode(data) == accounts else {
            throw FetchError("The accounts could not be written as JSON.")
        }
        try writeThroughLinks(data, to: url.path)
    }

    /// The accounts as pretty-printed JSON, each row's keys in the README's order: name, group,
    /// provider, dir, usageType, then keychainService and short. Absent optional keys are left out.
    /// `JSONEncoder` only sorts keys or leaves them in hash order, so the rows are put together
    /// here, with the encoder still quoting each value.
    static func encode(_ accounts: [AccountConfig]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let rows = try accounts.map { account in
            let fields: [(String, String?)] = [
                ("name", account.name),
                ("group", account.group),
                ("provider", account.provider.rawValue),
                ("dir", account.dir),
                ("usageType", account.usageType?.rawValue),
                ("keychainService", account.keychainService),
                ("short", account.short),
            ]
            let lines = try fields.compactMap { key, value in
                try value.map { "    \"\(key)\" : " + String(decoding: try encoder.encode($0), as: UTF8.self) }
            }
            return "  {\n" + lines.joined(separator: ",\n") + "\n  }"
        }
        return Data(("[\n" + rows.joined(separator: ",\n") + "\n]\n").utf8)
    }

    /// Replaces the file at `path` in one step, so a reader never sees half of it. A symlink (one a
    /// dotfiles manager links into place, say) is followed to its final target and that file is
    /// replaced, so the link stays a link; a dangling one gets its target created. An existing
    /// file keeps its permissions, and a new one is readable by everyone but written only by you.
    static func writeThroughLinks(_ data: Data, to path: String) throws {
        let fm = FileManager.default
        let target = try linkTarget(of: path)
        let directory = (target as NSString).deletingLastPathComponent
        let permissions = (try? fm.attributesOfItem(atPath: target)[.posixPermissions] as? NSNumber)?.intValue
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let temporary = directory + "/." + (target as NSString).lastPathComponent + "." + UUID().uuidString + ".tmp"
        do {
            try data.write(to: URL(fileURLWithPath: temporary), options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: (permissions ?? 0o644) & 0o7777], ofItemAtPath: temporary)
            guard rename(temporary, target) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [
                    NSFilePathErrorKey: target,
                    NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO),
                ])
            }
        } catch {
            try? fm.removeItem(atPath: temporary)
            throw error
        }
    }

    /// The file a chain of symlinks at `path` ends at, or `path` itself when it isn't a link.
    /// Relative link targets are taken from the link's own folder, as the system does. The last
    /// target may not exist yet. This looks at the links themselves rather than asking whether the
    /// file exists, which is false for a dangling link and would get the link replaced.
    static func linkTarget(of path: String) throws -> String {
        let fm = FileManager.default
        var current = path
        for _ in 0..<32 {
            guard let type = try? fm.attributesOfItem(atPath: current)[.type] as? FileAttributeType,
                  type == .typeSymbolicLink else {
                return current
            }
            let destination = try fm.destinationOfSymbolicLink(atPath: current)
            if destination.hasPrefix("/") {
                current = destination
            } else {
                // Not `appendingPathComponent` or URL resolution: those drop `..` by text, while
                // the system steps back from wherever the folder really is.
                let folder = (current as NSString).deletingLastPathComponent
                current = folder.isEmpty ? destination : folder + "/" + destination
            }
        }
        throw FetchError("Too many symbolic links at \(path).")
    }

    /// Loads the account list, writing the defaults on first run. A dangling symlink counts as no
    /// config yet: the defaults go to the file it points at.
    static func load() throws -> [AccountConfig] {
        try load(from: path, defaults: defaults)
    }

    /// `load()` for a given file and defaults, so tests can point it at a temporary folder.
    static func load(from path: String, defaults: @autoclosure () -> [AccountConfig]) throws -> [AccountConfig] {
        let url = URL(fileURLWithPath: path)
        if !FileManager.default.fileExists(atPath: path) {
            let defaults = defaults()
            try save(defaults, to: url)
            if defaults.isEmpty {
                // JSON has no comments; keep the hint in an adjacent text file.
                try "# Add accounts to accounts.json using name, provider (claude or codex), and dir.\n# Example: [{\"name\":\"Claude\",\"provider\":\"claude\",\"dir\":\"~/.claude\"}]\n"
                    .write(to: url.deletingLastPathComponent().appendingPathComponent("accounts.json.example"),
                           atomically: true, encoding: .utf8)
            }
            return defaults
        }
        let data = try Data(contentsOf: url)
        return try decode(data)
    }
}

func expandTilde(_ path: String) -> String {
    var expanded = (path as NSString).expandingTildeInPath
    while expanded.count > 1 && expanded.hasSuffix("/") {
        expanded.removeLast()
    }
    return expanded
}
