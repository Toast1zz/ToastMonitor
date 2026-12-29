# ToastMonitor

[![macOS](https://img.shields.io/badge/macOS-13.0+-blue)](https://github.com/Toast1zz/ToastMonitor)
[![Swift](https://img.shields.io/badge/Swift-5.10-orange)](Package.swift)
[![License: MIT](https://img.shields.io/github/license/Toast1zz/ToastMonitor)](LICENSE)

A native macOS menu-bar monitor for AI coding usage. It reads the local logs of **Claude Code, Codex, OpenCode, Hermes, Oh My Pi, DeepSeek Harness and Antigravity (the app and the `agy` command)**, checks your subscription quotas and prepaid balances, and keeps today's token total in the menu bar. SwiftUI and the system SQLite, no third-party dependencies.

<p align="center">
  <img src="docs/images/popover.png" width="800" alt="ToastMonitor menu-bar panel in light and dark appearance: usage card with period switch, quota bars, balances and activity heatmap">
</p>

<sub>Screenshots use made-up demo data.</sub>

## What you get

**The menu bar** shows today's tokens. Click it for the panel.

**The panel** separates what you used from what you have left:

- **Usage** — pick Today, 7 Days, 30 Days or All Time. You get the token total, what you actually spent, what the same calls would cost at API list prices, and the share of each tool. The period switch sits inside this card because it changes only these numbers.
- **Quota** — one bar per subscription window (Claude 5h and weekly, OpenCode Go, Codex, Command Code, Grok, Antigravity, Vercel Token Pass) with its reset countdown. The darker part of each track shows how much of the window's time has passed, so a bar that runs past it means you are using the quota faster than time.
- **Balance** — OpenRouter and DeepSeek prepaid credit, one short line each. An account gets its own highlighted line only when it will run out within about a week at your recent pace, is empty, or cannot be read.
- **Activity** — the last 24 weeks as a heatmap, or the last 60 days as a trend line.

When an account cannot refresh, a small question mark appears next to it; click it for what went wrong and how to fix it. `Settings → Appearance → Customize…` chooses which cards and accounts appear.

**The dashboard** has five pages that each fit the window without scrolling:

- **Overview** — period figures, tool and model breakdowns, a year of activity
- **Analysis** — tokens or estimated cost per day by tool or model over 7, 30 or 90 days, with CSV export
- **Performance** — output speed and time to first token per model, by day
- **Plans** — one card per connected account with its quota windows, balance and history
- **Sessions** — every session, newest first, grouped by day

<p align="center">
  <img src="docs/images/dashboard.png" width="800" alt="ToastMonitor dashboard Overview page in light and dark appearance">
</p>

**Settings** (⌘, or the panel's gear) is a standard macOS settings window: General, Appearance, Sources, Accounts, Data and Updates. Updates are signed and installed in place after you confirm.

<p align="center">
  <img src="docs/images/settings.png" width="800" alt="ToastMonitor settings window in light and dark appearance">
</p>

## Data sources

| Tool | Read from this Mac | Remote |
|---|---|---|
| Claude Code | `~/.claude/projects/*/*.jsonl`, plus Claude Desktop Cowork sessions run in local agent mode | VPS feed |
| Codex | `~/.codex/sessions` and `archived_sessions` rollouts, compressed ones included, + `state_5.sqlite` | VPS feed |
| OpenCode | `~/.local/share/opencode/opencode.db` | VPS feed |
| Hermes | `~/.hermes/state.db` | VPS feed |
| Oh My Pi | `~/.omp/agent/sessions/**/*.jsonl` | — |
| DeepSeek Harness | `$DSH_HOME` (default `~/.dsh`) session logs and projection cache | — |
| Antigravity | Conversation databases of the app, the IDE and `agy` under `~/.gemini` | Devices over SSH |
| OpenRouter | Cloud API (key and credit snapshots) | — |
| DeepSeek account | Platform balance and account-wide billing, or balance only with an API key | — |

Under **Settings → Sources**, choose Local or Remote separately for Claude Code, Codex, OpenCode and Hermes. Saving an empty feed URL switches all four to Local. No feed address is preconfigured.

**Devices** (same page) pull usage from other computers over SSH, for example a Steam Deck that runs `agy`. Only conversation databases are copied, never sign-in files. Removing a device stops future pulls and keeps the recorded history. Turn on “Same Google account” only for a device that uses this account; its usage counts toward the quota from that moment.

Quota percentages and reset times come from the service. Token limits are worked out from your own usage at list prices. When a model mix cannot be priced, expand the bar to see recorded usage.

**Claude usage outside this Mac.** Cowork, claude.ai chat and Claude Code on other machines leave no local transcript. ToastMonitor estimates their tokens from how far the shared Claude quota rises beyond what this Mac's own usage explains, and shows the result as the "Cowork & web" row. It is included in the headline token count, the menu bar and the Overview. Calls, cost, Analysis and Sessions count recorded usage only. It is an estimate and likely a lower bound: the quota is only sampled while the panel or dashboard is open.

## Accounts and quotas

All quotas are built in; no opencode-quota install is needed.

- **Claude** (opt-in, off by default) — 5h, weekly and weekly-Opus windows from `api.anthropic.com/api/oauth/usage`, using the login Claude Code already saved on this Mac. Nothing to paste. The login is read from `~/.claude/.credentials.json` and the `Claude Code-credentials` Keychain item without ever prompting, and ToastMonitor never changes that item. When the login has expired, ToastMonitor starts `claude` once in the background to refresh it, unless macOS has quarantined that `claude` binary (for example right after a Homebrew update); then it asks you to run `claude` in Terminal instead of triggering a Gatekeeper dialog.
- **Grok** (opt-in) — off on a fresh install; an existing database keeps it on. The weekly pool your Grok plan shares across Grok Chat, Imagine, Build / CLI and Grok Bot, read with the token `grok login` stores in `~/.grok/auth.json` (never copied). Turn it on under `Settings → Accounts`. When the saved token has expired, ToastMonitor may run `grok models` once to renew it. The API still reports some X Subscription plans as "SuperGrok"; add the plan in `Settings → Accounts → Subscriptions` to show its real name.
- **OpenCode Go** — rolling, weekly and monthly usage from your OpenCode workspace, read with the OpenCode login `opencode auth login` saves on this Mac (never copied, never written). Nothing to paste. When that login has expired, ToastMonitor runs `opencode models --standalone` once to let OpenCode renew it; no background service is left running. Without an OpenCode login, paste the workspace ID and an OpenCode API key in `Settings → Accounts`, or use `--provision-go`.
- **Codex** (opt-in) — off on a fresh install; an existing database keeps it on. The ChatGPT plan's usage, read with the login Codex keeps in `~/.codex/auth.json` (never copied). Turn it on under `Settings → Accounts`.
- **Command Code** (experimental) — paste your Studio session cookie in `Settings → Accounts`; it is kept only in the Keychain. The billing endpoint is not a public API and may change.
- **Antigravity** (on by default) — model quota pools read from Antigravity or `agy` running on this Mac. Turn it off under `Settings → Accounts`, or add your Google subscription under `Settings → Accounts → Subscriptions` to show its plan name.
- **Vercel Token Pass** — the 5h (Token Pass only; Plus has none) and monthly allowance of your Vercel team, shared by all its members and keys. Paste an AI Gateway API key in `Settings → Accounts`; it is kept only in the Keychain.
- **OpenRouter** — key and credit snapshots every 60 seconds while the panel is open, every 5 minutes otherwise. The key lives only in the Keychain.
- **DeepSeek** — balance, plus account-wide spend for Platform logins, including other devices ([connect guide](docs/connect-deepseek.md)).

## Install and build

Download the latest release from [Releases](https://github.com/Toast1zz/ToastMonitor/releases) (arm64 for Apple Silicon, universal for Intel).

macOS blocks the first launch. Try opening the app once, then go to System Settings → Privacy & Security and click Open Anyway.
The app is not notarized. To verify your download, run `shasum -a 256 <downloaded-file>` and compare the result with the checksum on the release page.

Or build it:

```bash
./scripts/build-app.sh        # release build → code sign → install to /Applications
```

- After switching to Apple Development signing for the first time, run `./scripts/authorize-local-keychain.sh` once. It only touches ToastMonitor's own Keychain items.
- Versions come from `vMAJOR.MINOR.PATCH` git tags. Untagged local builds are `1.0`; `TM_VERSION` overrides it for release builds.
- `build-app.sh` refuses ad-hoc signing; pass an identity with `TM_SIGNING_IDENTITY`.

### Releasing

Each release ships an arm64 and a universal zip plus a signed, architecture-aware update manifest (`appcast.json`) that drives `Settings → Updates`. The manifest is Ed25519-signed with a key that never leaves the maintainer's machine (`~/.config/toastmonitor/update-key.pem`, 0600); the app carries the public half.

```bash
git tag vX.Y.Z
./scripts/package-release.sh
gh release create vX.Y.Z dist/release/ToastMonitor-X.Y.Z-*.zip --title "ToastMonitor vX.Y.Z" --notes-file docs/release-vX.Y.Z.md
./scripts/sign-update-manifest.sh X.Y.Z \
  dist/release/ToastMonitor-X.Y.Z-arm64.zip \
  dist/release/ToastMonitor-X.Y.Z-universal.zip
cp appcast.json docs/appcast.json
git commit -am "Publish update manifest for vX.Y.Z" && git push
```

- The feed is served from GitHub Pages (`https://toast1zz.github.io/ToastMonitor/appcast.json`, deployed from `docs/`); check it with `curl -s` after publishing.
- Download URLs are tag-pinned (`/releases/download/vX.Y.Z/…`), never `/releases/latest/`.
- The updater verifies the download before installing, keeps the old app as `ToastMonitor.app.tm-backup` until the new one starts, and reports a failed install in `Settings → Updates`.

## Command line

```bash
# Credentials always come from stdin, never argv
printf '%s\n' 'sk-or-...' | ToastMonitor.app/Contents/MacOS/ToastMonitor --provision-or-key
printf '%s\n' 'sk-...' | ToastMonitor.app/Contents/MacOS/ToastMonitor --provision-go <workspaceId>
ToastMonitor.app/Contents/MacOS/ToastMonitor --provision-hermes <feedURL>
ToastMonitor.app/Contents/MacOS/ToastMonitor --clear-or-key
```

Development and screenshots:

- `TM_DEBUG=1` logs each file-scan decision.
- `--show-panel`, `--show-dashboard` and `--show-settings [pane]` open the real windows without starting collectors or reading the Keychain; `--appearance light|dark` picks the look.
- `--demo` fills them with made-up usage, quotas and balances. It requires `TM_DATABASE_PATH` pointing at a throwaway database, so it can never touch your real data. The README screenshots are made this way.
- `--render-popover`, `--render-dashboard` and `--render-settings` write offscreen PNGs; native controls are not drawn there.
- `--verify-status-toggle` and `--verify-quota-badge` are local UI self-checks (not run by CI).

## How it works

- **One collection loop** — scans every second while the panel is open, every 5 seconds in the background, every 30 seconds when nothing changed, and every 60 seconds on low power. Sleep pauses the loop. Files are read incrementally, keyed on size, nanosecond mtime and inode, so an idle scan is only `stat` calls. Large JSONL and DeepSeek Harness logs are streamed in bounded chunks rather than loaded whole.
- **One SQLite store** — `~/Library/Application Support/ToastMonitor/toastmonitor.db` (WAL).
- **Cost estimates** — a built-in price table for common models; unknown models count tokens without a price, and OpenCode's own cost is used when present. A cost is priced once: a later price change applies to new usage, not to history. Value is the exception, and always shows today's list price. Above 272K input tokens, GPT models with a long-context rate charge it on the whole request. That is an estimate, because OpenAI doesn't specify.
- **DeepSeek Harness** — parses the zstd-compressed session logs when the `zstd` CLI is installed, otherwise falls back to the projection cache (no model or per-call timing). The mode never switches once chosen, so the two can't double-count.

## Privacy and security

- Logs, usage, project paths and session metadata stay in the local database. Local Antigravity quota polling defaults to on. Claude, Codex and Grok quota reads default to off on fresh installs. Older databases can retain enabled Codex and Grok preferences. Remote usage collection requires configuration.
- Credentials live in the macOS Keychain, never in URLs, plists or logs. No analytics or ad SDKs.
- Update checks run once at launch (`Settings → Updates` can turn that off). An update is downloaded only after you confirm, and the signature, version and SHA-256 are checked before anything is installed.
- `Settings → Data` exports, backs up, restores and rebuilds the database. A rebuild backs up first and replaces matching events in a single transaction. Missing history is preserved. Use managed backups for recovery. The portable database export excludes source settings and cursors, but contains private session titles, projects and subscriptions.

## Known limitations

- The menu bar shows today's tokens only; cost and subscriptions live in the panel.
- Claude usage outside this Mac is estimated from the shared quota. It counts toward the headline tokens, so the Overview total can be higher than the Analysis total, which is recorded usage only.
- Prices are approximate official list prices.
- Without the `zstd` CLI, DeepSeek Harness usage has no model, so its cost is 0, and compressed Codex sessions are not read.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for the build, test and pull-request workflow, and [SECURITY.md](SECURITY.md) for reporting vulnerabilities.

## Acknowledgements

Thanks to [@yeyebbc](https://github.com/yeyebbc) for [#4](https://github.com/Toast1zz/ToastMonitor/pull/4), which releases transient read buffers during collector scans and cut scan peak memory by more than 80% in the bundled benchmark.

The menu bar icon was contributed by [@yeyebbc](https://github.com/yeyebbc) in [#6](https://github.com/Toast1zz/ToastMonitor/pull/6).

## License

MIT — see [LICENSE](LICENSE). Third-party system components remain under their own licenses.
