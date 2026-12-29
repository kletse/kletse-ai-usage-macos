import AppKit
import SwiftUI

struct AccountEditor: View {
    let store: UsageStore
    let saver: AccountsAutosaver
    @ViewState private var rows: [Row] = []
    @ViewState private var selection: UUID?
    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var showingAnimations = false
    @AppStorage(MenuBarSettings.colorKey) private var colorIcon = true
    @AppStorage(MenuBarSettings.animateKey) private var animate = true
    @AppStorage(MenuBarSettings.levelColorKey) private var colorNumbers = true

    /// The sidebar tag of the Menu Bar page, alongside the account rows' IDs.
    private static let menuBarPage = UUID()

    /// `showMenuBar` opens on the Menu Bar page instead of the first account.
    init(store: UsageStore, saver: AccountsAutosaver, showMenuBar: Bool = false) {
        self.store = store
        self.saver = saver
        // The saver has already loaded, so the window doesn't redraw from an empty state as it opens.
        let initialRows = saver.savedAccounts.map { Row(account: $0) }
        _rows = State(initialValue: initialRows)
        _selection = State(initialValue: showMenuBar ? Self.menuBarPage : initialRows.first?.id)
    }

    private struct Row: Identifiable {
        let id = UUID()
        var account: AccountConfig
    }

    /// Consecutive rows that share a group, the same runs the dropdown shows under one heading.
    private struct Section: Identifiable {
        /// Distinct from the row IDs, which the list uses as selection tags.
        let id: String
        let title: String?
        let rows: [Row]
    }

    private var sections: [Section] {
        var result: [Section] = []
        for row in rows {
            let title = row.account.group.flatMap { $0.isEmpty ? nil : $0 }
            if let last = result.last, last.title == title {
                result[result.count - 1] = Section(id: last.id, title: title, rows: last.rows + [row])
            } else {
                result.append(Section(id: "section-\(row.id)", title: title, rows: [row]))
            }
        }
        return result
    }

    private var loaded: Bool { saver.loadError == nil }
    private var hasProblems: Bool { rows.contains { problem(for: $0) != nil } }

    var body: some View {
        // The split view is the window's root so the sidebar and toolbar span the title bar.
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebar
                .frame(width: 240)
                .navigationSplitViewColumnWidth(240)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
                .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
                // One surface from the title bar down, instead of a darker strip above the form.
                .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
                .hiddenToolbarBackground()
        }
        .navigationTitle("AI Usage Settings")
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 760, minHeight: 560)
        .sheet(isPresented: $showingAnimations) { AnimationGallery(store: store) }
        // Changes save on their own once every account is complete.
        .onChange(of: rows.map(\.account)) { _, accounts in
            if !hasProblems { saver.schedule(accounts) }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selection) {
            Label("Menu Bar", systemImage: "menubar.rectangle")
                .padding(.vertical, 3)
                .tag(Self.menuBarPage)
            ForEach(sections) { section in
                SwiftUI.Section {
                    ForEach(section.rows) { row in
                        sidebarRow(row).tag(row.id)
                            .contextMenu {
                                Button("Remove", role: .destructive) { remove(row.id) }
                            }
                    }
                } header: {
                    if let title = section.title { Text(title) }
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Accounts")
        .onDeleteCommand { if let selection { remove(selection) } }
        .softScrollEdges()
        .bottomBar { sidebarFooter }
    }

    private var sidebarFooter: some View {
        HStack(spacing: 2) {
            Menu {
                Button { add(.claude) } label: { Text("Claude") }
                Button { add(.codex) } label: { Text("Codex") }
            } label: {
                Image(systemName: "plus").frame(width: 22, height: 20)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add an account")
            .accessibilityLabel("Add account")
            .disabled(!loaded)
            Button {
                if let selection { remove(selection) }
            } label: {
                Image(systemName: "minus").frame(width: 22, height: 20)
            }
            .buttonStyle(.borderless)
            .help("Remove the selected account")
            .accessibilityLabel("Remove account")
            .disabled(selection == nil || selection == Self.menuBarPage)
            Spacer()
            Group {
                if hasProblems {
                    Text("Not saved").help("Fix the highlighted accounts to save your changes.")
                } else {
                    Text(rows.count == 1 ? "1 account" : "\(rows.count) accounts")
                }
            }
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            .lineLimit(1).fixedSize()
            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: AppConfig.path))
            } label: {
                Image(systemName: "doc.text").frame(width: 22, height: 20)
            }
            .buttonStyle(.borderless)
            .help("Open the config file")
            .accessibilityLabel("Open config file")
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }

    private func sidebarRow(_ row: Row) -> some View {
        HStack(spacing: 10) {
            ProviderIconView(provider: row.account.provider)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.account.name.isEmpty ? "New account" : row.account.name)
                    .lineLimit(1)
                Text(row.account.dir.isEmpty ? "No login directory" : row.account.dir)
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if problem(for: row) != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(problem(for: row) ?? "")
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if selection == Self.menuBarPage {
            menuBarSettings
        } else if let index = rows.firstIndex(where: { $0.id == selection }) {
            accountDetails($rows[index])
                .id(rows[index].id)
        } else if let error = saver.loadError {
            ContentUnavailableView {
                Label("Couldn’t load accounts", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error).textSelection(.enabled)
            }
        } else {
            ContentUnavailableView {
                Label(rows.isEmpty ? "No accounts yet" : "No account selected",
                      systemImage: "person.crop.circle.badge.plus")
            } description: {
                Text(rows.isEmpty ? "Add a Claude or Codex login to track its usage in the menu bar."
                     : "Select an account in the sidebar to edit it.")
            } actions: {
                if rows.isEmpty && loaded {
                    HStack {
                        Button("Add Claude") { add(.claude) }
                        Button("Add Codex") { add(.codex) }
                    }
                }
            }
        }
    }

    private func accountDetails(_ row: Binding<Row>) -> some View {
        let account = row.wrappedValue.account
        return Form {
            SwiftUI.Section {
                HStack(spacing: 14) {
                    ProviderIconView(provider: account.provider, height: 22)
                        .frame(width: 48, height: 48)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(account.name.isEmpty ? "New account" : account.name)
                            .font(.title3.weight(.semibold))
                            .lineLimit(1)
                        status(for: account)
                    }
                    Spacer()
                    Button("Remove", role: .destructive) { remove(row.wrappedValue.id) }
                        .help("Remove this account from AI Usage")
                }
                .padding(.vertical, 4)
            }

            if let error = saver.error {
                SwiftUI.Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            SwiftUI.Section {
                TextField("Display name", text: row.account.name, prompt: Text("e.g. Claude Work"))
                TextField("Group", text: optional(row.account.group), prompt: Text("Optional, e.g. Work"))
            } footer: {
                footnote("Accounts in the same group sit together; a dot separates groups in the menu bar.")
            }

            SwiftUI.Section {
                Picker("Provider", selection: provider(row)) {
                    Text("Claude").tag(Provider.claude)
                    Text("Codex").tag(Provider.codex)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                if account.provider == .claude {
                    Picker("Usage type", selection: row.account.claudeUsageType) {
                        Text("Session").tag(ClaudeUsageType.session)
                        Text("Week").tag(ClaudeUsageType.week)
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .help("Choose the usage shown in the menu bar and account headline. Week uses the overall weekly allowance.")
                }
                LabeledContent("Login directory") {
                    HStack(spacing: 8) {
                        TextField("Login directory", text: row.account.dir,
                                  prompt: Text(defaultDir(account.provider)))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospaced())
                        Button("Choose…") { chooseDirectory(row) }
                            .controlSize(.small)
                    }
                }
            } footer: {
                if let problem = problem(for: row.wrappedValue) {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    footnote(account.provider == .claude
                             ? "The folder Claude Code uses as CLAUDE_CONFIG_DIR."
                             : "The folder Codex uses as CODEX_HOME.")
                }
            }

            if account.provider == .claude {
                SwiftUI.Section {
                    TextField("Keychain service", text: optional(row.account.keychainService),
                              prompt: Text("Default"))
                } header: {
                    Text("Advanced")
                } footer: {
                    footnote("Leave blank unless this login stores its token under a custom keychain service.")
                }
            }

        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .softScrollEdges()
    }

    private var menuBarSettings: some View {
        Form {
            SwiftUI.Section {
                VStack(spacing: 10) {
                    Image(nsImage: MenuBarImage.render(store.menuBarSegments, dark: colorScheme == .dark,
                                                       colorClaude: colorIcon, colorNumbers: colorNumbers))
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text("Menu Bar").font(.title3.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            SwiftUI.Section {
                Picker("Claude icon", selection: $colorIcon) {
                    Text("Color").tag(true)
                    Text("Black & White").tag(false)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            } footer: {
                footnote("Black & white matches the other icons in the menu bar.")
            }

            SwiftUI.Section {
                Toggle("Color numbers at 75% and 90%", isOn: $colorNumbers)
            } footer: {
                footnote("Numbers turn orange at 75% and red at 90%, like the dropdown. A number fades while it is a cached copy, its last refresh failed, or it hasn't updated in a while.")
            }

            SwiftUI.Section {
                Toggle("Animate the Claude icon", isOn: $animate)
                LabeledContent("Animations") {
                    Button("Try Them…") { showingAnimations = true }
                        .disabled(!store.accounts.contains { $0.provider == .claude })
                }
            } footer: {
                footnote("A mascot plays a random animation when its usage changes, and about every ten minutes one plays one just because. Reduce Motion in System Settings also stops them.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .softScrollEdges()
    }

    /// The account's result from the last refresh; edits that change its name or folder clear it.
    @ViewBuilder
    private func status(for account: AccountConfig) -> some View {
        let state = store.states[account.id]
        HStack(spacing: 6) {
            Circle().frame(width: 7, height: 7)
                .foregroundStyle(state?.snapshot != nil ? Color.green : state?.error != nil ? .red : .secondary.opacity(0.5))
            Group {
                if let snapshot = state?.snapshot {
                    Text([snapshot.identity, snapshot.plan].compactMap { $0 }.joined(separator: " · ")
                         .nonEmpty ?? "Signed in")
                } else if let error = state?.error {
                    Text(error)
                } else {
                    Text(saver.savedAccounts.contains(account) ? "Not checked yet" : "Not saved yet")
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.tail)
        }
        .help(state?.error ?? "")
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Editing

    private func problem(for row: Row) -> String? {
        let account = row.account
        if account.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a display name." }
        if account.dir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a login directory." }
        if rows.contains(where: { $0.id != row.id && $0.account.id == account.id }) {
            return "Another account has the same name and login directory."
        }
        return nil
    }

    private func defaultDir(_ provider: Provider) -> String {
        provider == .claude ? "~/.claude" : "~/.codex"
    }

    /// Switching provider also switches the folder while it is still the other provider's default.
    private func provider(_ row: Binding<Row>) -> Binding<Provider> {
        Binding(get: { row.wrappedValue.account.provider }, set: { provider in
            let account = row.wrappedValue.account
            if account.dir == defaultDir(account.provider) { row.wrappedValue.account.dir = defaultDir(provider) }
            if account.name == account.provider.rawValue.capitalized {
                row.wrappedValue.account.name = provider.rawValue.capitalized
            }
            // Usage type is Claude only; don't leave a hidden choice behind on Codex.
            if provider != .claude { row.wrappedValue.account.usageType = nil }
            row.wrappedValue.account.provider = provider
        })
    }

    private func chooseDirectory(_ row: Binding<Row>) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder containing this account’s CLI login."
        let current = row.wrappedValue.account.expandedDir
        panel.directoryURL = URL(fileURLWithPath: current.isEmpty ? NSHomeDirectory() : current)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let home = NSHomeDirectory()
        let path = url.path
        row.wrappedValue.account.dir = path == home ? "~"
            : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private func optional(_ binding: Binding<String?>) -> Binding<String> {
        Binding(get: { binding.wrappedValue ?? "" }, set: { binding.wrappedValue = $0.isEmpty ? nil : $0 })
    }

    private func add(_ provider: Provider) {
        // New accounts join the selected account's group, right after it.
        let selected = rows.firstIndex { $0.id == selection }
        let row = Row(account: AccountConfig(
            name: provider.rawValue.capitalized, group: selected.flatMap { rows[$0].account.group },
            provider: provider, dir: defaultDir(provider)))
        rows.insert(row, at: selected.map { $0 + 1 } ?? rows.endIndex)
        selection = row.id
    }

    private func remove(_ id: UUID) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows.remove(at: index)
        selection = rows.isEmpty ? nil : rows[min(index, rows.count - 1)].id
    }
}

/// Writes the Accounts window's edits to the config shortly after they stop, then refreshes
/// usage. Owned by the window rather than the view, so a pending write still lands on close.
@MainActor
@Observable
final class AccountsAutosaver {
    /// What the config file holds as far as this window knows.
    private(set) var savedAccounts: [AccountConfig] = []
    private(set) var loadError: String?
    private(set) var error: String?

    @ObservationIgnored private let store: UsageStore
    /// Sample savers render previews and never touch the config.
    @ObservationIgnored private let writes: Bool
    @ObservationIgnored private var savedData: Data?
    @ObservationIgnored private var pending: [AccountConfig]?
    @ObservationIgnored private var delay: Task<Void, Never>?

    init(store: UsageStore, sampleAccounts: [AccountConfig]? = nil) {
        self.store = store
        writes = sampleAccounts == nil
        if let sampleAccounts {
            savedAccounts = sampleAccounts
            return
        }
        do {
            savedAccounts = try AppConfig.load()
            savedData = try Data(contentsOf: URL(fileURLWithPath: AppConfig.path))
        } catch {
            loadError = "Could not load accounts: \(error.localizedDescription)"
        }
    }

    /// Saves after a short pause, so typing a path doesn't refresh against every partial folder.
    func schedule(_ accounts: [AccountConfig]) {
        pending = accounts
        delay?.cancel()
        delay = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private static func withoutUsageType(_ accounts: [AccountConfig]) -> [AccountConfig] {
        accounts.map { var account = $0; account.usageType = nil; return account }
    }

    /// Writes any pending change now.
    func flush() {
        delay?.cancel()
        guard let accounts = pending else { return }
        pending = nil
        guard writes, loadError == nil, accounts != savedAccounts else { return }
        do {
            let url = URL(fileURLWithPath: AppConfig.path)
            guard try Data(contentsOf: url) == savedData else {
                error = "The config changed outside this window, so these edits weren’t saved. Close and reopen Accounts to load those changes."
                return
            }
            try AppConfig.save(accounts)
            savedData = try Data(contentsOf: url)
            // A usage type change only re-picks the headline from usage already loaded.
            let displayOnly = Self.withoutUsageType(accounts) == Self.withoutUsageType(savedAccounts)
            savedAccounts = accounts
            error = nil
            if displayOnly {
                store.reloadConfig()
            } else {
                Task { await store.refresh() }
            }
        } catch {
            self.error = (error as? FetchError)?.description ?? error.localizedDescription
        }
    }
}

private extension View {
    /// A bar pinned under scrolling content: the system scroll-edge bar on macOS 26, a divider before.
    @ViewBuilder
    func bottomBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        if #available(macOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0, content: bar)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider()
                    bar()
                }
                .background(.bar)
            }
        }
    }

    /// Lets the form run up under the title bar, as in System Settings, instead of a separate strip.
    @ViewBuilder
    func hiddenToolbarBackground() -> some View {
        if #available(macOS 15.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            self
        }
    }

    @ViewBuilder
    func softScrollEdges() -> some View {
        if #available(macOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
