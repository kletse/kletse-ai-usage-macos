# AI Usage

A tiny macOS menu bar app that shows how much of your **Claude Code** and **Codex** subscription
limits you've used, for **several accounts at once**.

<p align="center">
  <img src="docs/menubar.gif" alt="Menu bar item showing four accounts, with the Claude mascots animating as their usage goes up" width="452"><br><br>
  <img src="docs/panel.png" alt="Dropdown with usage per account" width="452">
</p>

If you switch between logins with `CLAUDE_CONFIG_DIR` or `CODEX_HOME` (a work account and a
personal one, say), this shows all of them side by side. It reads the logins the CLIs already have,
so there's nothing to sign in to.

## Features

- **One number per account in the menu bar:** Claude's session or overall weekly usage (your
  choice, defaulting to Session), or Codex's shortest-period limit, with a provider icon and a dot
  between groups of accounts.
- **Every limit in the dropdown**, with the time until it resets:
  - **Claude:** 5-hour session, weekly, per-model weekly (e.g. Fable), and the monthly spend
    cap on Enterprise plans. Max plans show their tier, "Max 5x" or "Max 20x".
  - **Codex:** 5-hour, weekly, and any extra per-model limits.
- **Free resets** for both: the free limit resets you hold, what each refills, and how long until
  it expires (in orange within two days).
- **Colour-coded:** meters and the menu bar's numbers turn orange at 75% and red at 90%. A
  number in the menu bar fades while it is a cached copy, its last fetch failed, or it hasn't
  updated in 15 minutes.
- **Pace:** each meter marks where an even pace would be by now, and says when the limit runs
  out if you keep going at the current rate and that comes before it resets. Hover a percentage
  for the details.
- **An animated mascot:** each Claude mascot plays one of 35 little animations when its usage
  changes, and now and then for no reason. See [The mascot](#the-mascot).
- **Automatic Claude renewal:** schedules a Claude Code `/usage` call four minutes before token
  expiry, verifies the saved replacement token, and schedules again from its new expiry.
  Claude Code owns all credential writes. See [Safety](#safety).
- **Small and native:** SwiftUI `MenuBarExtra` with a rounded Liquid Glass panel on macOS 26+
  (a translucent material on older versions), no Dock icon, no dependencies, and no Xcode
  project (just SwiftPM).

## Requirements

- macOS 14 (Sonoma) or later
- Swift 6 toolchain (Xcode or the Command Line Tools)
- A Claude Code and/or Codex CLI login on the Mac

## Install

```sh
git clone https://github.com/kletse/kletse-ai-usage-macos.git
cd kletse-ai-usage-macos
scripts/bundle.sh
```

`bundle.sh` builds a release binary, wraps it in `AIUsage.app` (ad-hoc signed), installs it to
`~/Applications`, and starts it. Run it again to update. The app turns on *Open at login* the
first time it starts; you can switch that off in System Settings → General → Login Items.

The app is ad-hoc signed (no Apple Developer ID), which macOS accepts for an app you built
locally. A prebuilt copy that arrived another way (downloaded, AirDropped, …) is quarantined, and
Gatekeeper blocks it as an unidentified developer. Right-click the app and choose *Open* once, or
clear the quarantine attribute:

```sh
xattr -dr com.apple.quarantine ~/Applications/AIUsage.app
```

## Configure your accounts

Use the gear button in the menu bar panel to add, edit, or remove accounts. Changes save
automatically once every account has a name and login directory, and usage refreshes. You can
also edit the JSON file directly.

For Claude accounts, **Usage type** below **Provider** chooses **Session** (the default) or
**Week** for the menu bar percentage and dropdown headline. Week uses the overall weekly
allowance, not a per-model limit. All limits remain visible in the dropdown. If the selected
usage is not reported, the monthly spend cap is shown when there is one, otherwise a dash. The
selection saves automatically for each account.

<p align="center">
  <img src="docs/accounts.png" alt="Accounts window with a sidebar of accounts and the selected account's settings" width="560">
</p>

On first run the app creates `~/.config/ai-usage/accounts.json`. Edit it to match your logins;
changes apply at once. The app watches the file, so the menu bar and dropdown follow an edit
within a moment, and an account you add is fetched straight away without refetching the others.
Initial accounts are discovered from existing `~/.claude` and `~/.codex` directories. If neither
exists, the account list starts empty.

`accounts.json` may be a symlink, such as one a dotfiles manager puts in place. The app writes
through it to the file it points at, so the link stays a link and the file keeps its permissions,
and it writes each account's keys in the order of the table below.

Usage snapshots are saved to `snapshots.json` beside the config and displayed as cached on
launch while a fresh request runs. The app also refreshes when the Mac wakes, respecting API
rate-limit backoff. The cache includes account identity and usage, but no credentials; deleting
it clears saved usage.

```json
[
  { "name": "Claude", "group": "Work",     "provider": "claude", "dir": "~/.claude-work" },
  { "name": "Codex",  "group": "Work",     "provider": "codex",  "dir": "~/.codex-work" },
  { "name": "Claude", "group": "Personal", "provider": "claude", "dir": "~/.claude" },
  { "name": "Codex",  "group": "Personal", "provider": "codex",  "dir": "~/.codex" }
]
```

| Field | Meaning |
| --- | --- |
| `name` | Shown in the dropdown. |
| `provider` | `claude` or `codex`. |
| `dir` | That login's `CLAUDE_CONFIG_DIR` or `CODEX_HOME`. Use `~/.claude` / `~/.codex` for the default login. |
| `group` | Optional. Accounts in a group are shown together under a header, with a dot between groups in the menu bar. |
| `keychainService` | Optional, Claude only. Overrides the keychain item name (see below). |
| `usageType` | Optional, Claude only. `session` (default) or `week` for the menu bar and dropdown headline. |
| `short` | Optional legacy label; reserved for compatibility. |

The order of the list is the order in the menu bar and the dropdown. For example, with shell
aliases like these you would add `~/.claude-work` and `~/.codex-work` as above:

```sh
alias cc='CLAUDE_CONFIG_DIR=~/.claude-work claude'
alias co='CODEX_HOME=~/.codex-work codex'
```

## The mascot

Each Claude account's icon in the menu bar is the Claude Code mascot. When an account's usage
changes, its mascot plays a random animation (two that change together never play the same one),
and about every ten minutes one mascot plays one just because.

<p align="center">
  <img src="docs/animations.gif" alt="All 35 mascot animations playing in a grid" width="728">
</p>

The **Menu Bar** page at the top of the Accounts window switches the mascot between color and
black and white (to match the other menu bar icons), keeps the numbers in the menu bar's text
color instead of orange and red, and turns the animations off. **Try Them…** opens a sheet where
you can play each animation, in the sheet and in the menu bar. Reduce Motion in System Settings
also stops the animations.

<p align="center">
  <img src="docs/menubar-settings.png" alt="The Menu Bar settings page" width="560">
</p>

## How it works

### Claude Code

- **Endpoint:** `GET https://api.anthropic.com/api/oauth/usage`, the same one `/usage` uses.
- **Free resets:** in that same response, when asked for with `?cedar_ember=1`. The server only
  lists them for a recent interactive Claude Code, so the request carries its User-Agent with the
  version you have installed. Only reads: using a reset is up to you, with `/limit-reset`.
- **Token:** read from the login keychain with `/usr/bin/security`, the tool Claude Code itself
  uses to store it, so macOS doesn't show a keychain prompt.
- **Keychain item name:** `Claude Code-credentials` for the default `~/.claude`. With
  `CLAUDE_CONFIG_DIR` set, Claude Code adds a suffix: the first 8 hex characters of the SHA-256 of
  the absolute config path, e.g. `Claude Code-credentials-1a2b3c4d`. The app works this out for
  you.
- **Plan:** from `.claude.json`, with the Max tier ("Max 5x", "Max 20x") from the rate limit tier
  Claude Code keeps there; the login's own record fills in what that file doesn't say.
- **Enterprise plans** report a monthly spend cap instead of session and weekly windows. The API
  doesn't say when it resets, so the app assumes the 1st of the month (shown as `~`).
- **Four minutes before token expiry**, a separate timer runs Claude Code's noninteractive local
  `/usage` command. The app then rereads the credentials and requires a different access token
  with a later expiry before confirming renewal and scheduling the next attempt. Normal polls
  detect renewals made by another CLI session, and waking the Mac rechecks missed deadlines.
- **If renewal fails**, attempts back off from 30 seconds up to five minutes. CLI exit code zero
  alone is not considered success. Existing usage and cached data remain available.
- **Final login expiry** still requires `claude auth login`; automatic renewal cannot extend it.
  Claude Code must be installed, and arbitrary custom `keychainService` overrides cannot be
  renewed automatically. This command path was tested with Claude Code 2.1.325.

### Codex

- **Endpoint:** `GET https://chatgpt.com/backend-api/wham/usage`, the data behind `/status`.
- **Free resets:** when that response says you hold any, `GET
  https://chatgpt.com/backend-api/wham/rate-limit-reset-credits` lists them with their expiry
  dates. Only reads: using a reset is up to you, in Codex.
- **Token:** the ChatGPT login from `$CODEX_HOME/auth.json`.
- **If the request fails**, the app shows the newest rate-limit snapshot Codex wrote to
  `$CODEX_HOME/sessions/`, marked as cached. It reads each log back from the end, so logs of many
  megabytes cost next to nothing.

## Safety

- **CLI-owned credentials.** The app never directly writes to CLI config files or keychain items
  or calls the OAuth refresh endpoint. It asks Claude Code to renew its own login, then reads
  the result. Codex credentials remain read-only.
- **Bounded local command.** Renewal runs `/usage` without model prompts, tools, hooks, MCP,
  Chrome, or conversation persistence. Subprocess output is discarded and runtime is bounded.
  Claude Code may still show its own macOS Keychain permission prompt if access is not granted.
- **No secrets in output.** Tokens stay in memory. Errors show HTTP status codes, never response
  bodies or tokens.
- **Gentle on the APIs.** It polls every 5 minutes and backs off when asked to (`429` +
  `Retry-After`).

These are private, undocumented endpoints that the official CLIs use. They can change at any
time, which may break the app until it's updated.

## Development

Write `@ViewState` where you would write `@State`. From the macOS 27 SDK on, `@State` needs a
compiler plugin that comes with Xcode but not with the Command Line Tools.

```sh
swift build
swift test
python3 tests/check_claude_renewal.py                  # disposable OAuth + real installed Claude CLI
python3 tests/check_diagnostics.py                    # verify diagnostic privacy
swift run AIUsage --dump                              # print sample usage as text
swift run AIUsage --render-panel panel.png --dark     # render a sample dropdown
swift run AIUsage --render-menubar menubar.png --dark # render a sample menu bar
swift run AIUsage --render-accounts accounts.png      # render the account editor with sample data
swift run AIUsage --render-menubar-settings menubar-settings.png --dark  # the Menu Bar page
swift run AIUsage --render-menubar-gif menubar.gif --dark                # the mascots animating
swift run AIUsage --render-animations animations.gif --dark              # every animation in a grid
AI_USAGE_CONFIG=/tmp/test.json swift run AIUsage      # use another config in the live app
```

All diagnostic commands use synthetic accounts and usage, and never read your account config,
credentials, or session logs or call usage APIs. `--sample` remains accepted for compatibility,
but sample data is mandatory even without it. Invalid command-line arguments exit without
starting the live app. Image-write failures show a generic error without filesystem paths.
The screenshots and GIFs in `docs/` contain only sample data.


| File | Purpose |
| --- | --- |
| `Sources/AIUsage/ClaudeProvider.swift` | Claude keychain lookup, usage request, cache fallback |
| `Sources/AIUsage/ClaudeSessionRenewal.swift` | Expiry scheduling, CLI renewal, credential readback |
| `Sources/AIUsage/CodexProvider.swift` | Codex `auth.json`, usage request, session-log fallback |
| `Sources/AIUsage/UsageStore.swift` | Polling, back-off, state per account |
| `Sources/AIUsage/Views.swift` | Menu bar extra and dropdown UI |
| `Sources/AIUsage/Icons.swift` | Provider icons and the menu bar image |
| `Sources/AIUsage/Config.swift` | `accounts.json` loading, defaults and writes through symlinks |
| `Sources/AIUsage/ConfigWatcher.swift` | Notices edits to `accounts.json` so they apply at once |
| `Sources/AIUsage/Pace.swift` | Pace against an even rate, and the duration text |
| `scripts/bundle.sh` | Builds, signs, installs and launches the `.app` |

## Credits

- Inspired by [CodexBar](https://github.com/steipete/CodexBar) by Peter Steinberger, whose source
  showed how to read these endpoints safely.
- The Codex icon is the OpenAI knot as shipped in CodexBar (MIT). The Claude icon is drawn from
  the block characters Claude Code prints on startup.

Not affiliated with or endorsed by Anthropic or OpenAI. Claude and Claude Code are trademarks of
Anthropic; Codex and OpenAI are trademarks of OpenAI.

## License

[MIT](LICENSE) © 2026 Ward Werbrouck
