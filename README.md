# QuotaVadis

Your AI coding limits, at a glance. A small macOS menu bar app that shows how much of your
Claude Code, Codex and Cursor quota is left, what it costs, and when it resets.
Widgets and an iOS companion (synced over iCloud) show the same numbers.

## Download

Recommended for first-time install: the notarized **DMG** from
[zmrhal.cz/quotavadis](https://zmrhal.cz/quotavadis/) — open it and drag
`QuotaVadis.app` onto the Applications shortcut.

In-app updates keep using the **zip** via Sparkle (same appcast as before).
You do not need the DMG again after the first install.

![icon](Apps/Mac/Resources/Assets.xcassets/AppIcon.appiconset/icon_128.png)

## What it shows

- One card per account: a large **main bar** for the limit you care about most, with smaller cards side by side
  below it for the weekly and other limits. At a glance: how much is used, when it resets, how many limit resets you
  have left, and a short warning when a limit will fill early.
- **Details** (the chevron or the card's footer) opens the rest in place: every limit with its **pace** and
  **estimate**, reset expiries, account, costs and links.
- **Simple** (Settings ▸ Limits & appearance ▸ Density) is one line per account: the main limit and when it runs out or
  resets. Click a line for the card.
- **Main bar** is yours to pick from the card's Main menu (or Settings ▸ Limits & appearance ▸ Main bars), e.g.
  Grok Bot instead of Included total on Cursor. Automatic shows the session, else the first limit.
- **Most at risk** sums up the limit closest to running out ("1 reached · 1 at risk · 2 watching"). It sits at the
  bottom by default; move it to the top or hide it in Settings ▸ Limits & appearance. Hiding it keeps the warnings
  on the cards and the notifications.
- **Open in window**, in a card's details or right-click menu, opens a resizable dashboard per account: limit history with an even-use guide and the estimate,
  costs and tokens for today and the last 30 days by model and project, and account details.
- Menu bar number: Highest usage (default), Most at risk, Follow main bar, or one specific limit. The fill shows
  usage; a diamond, triangle or stop mark shows watch, likely full or reached.

## How pace and estimates work

- **Pace** compares what you used with how much of the window has passed: "31% used / 33% elapsed · Near even",
  or "N pts above/below even". The tick on the bar marks even use. Pace alone never turns anything red.
- **Estimate** projects usage at reset ("~55% at reset"). It uses the window average and blends in the last hour
  only when there are enough rising readings, and only for the next hour. Each estimate names its basis
  (Window avg, Blended) and its confidence; a low-confidence estimate can ask you to watch a limit, never mark it
  likely full.
- **Recent burst**: when the last hour alone would fill the limit much earlier, the card says so as a labelled
  "If the last 60 min continue…" scenario, not as a warning.
- Red means reached, or likely full early after the estimate was confirmed on repeated current readings. A stale
  or failed reading shows its last value with its age, and no prediction.

## Notifications

Threshold (70/80/90% used) and reset alerts work as before, with a one-hour Snooze. Paid extra usage alerts count
only paid spend. **Prediction alerts** ("likely full within 2 hours") are off until you turn them on in
Settings ▸ Notifications on the Mac or in the iOS app's Settings. With both devices on you may get both.

## Sync and privacy

Sync to iCloud is optional (Settings ▸ Sync & Widgets). It sends usage limits, reset times, cost estimates,
account email, organization and plan, Mac name, and project names and paths to your private iCloud database,
plus derived recent activity rates and limit estimates so the iPhone and widgets show the same estimate as the
Mac. Turn off "Share estimates with other devices" to keep that rate evidence on the Mac; the iPhone then shows
measured values with its own local estimate, which can show Watch but never Likely full or a prediction alert.
Login credentials, raw logs and raw usage history are never synced. Main bar choices are not synced.

## Where the data comes from

On first launch a short welcome picks the tools to track and connects Claude; nothing is read before you
finish it. Claude uses a login of QuotaVadis's own: "Continue in browser", approve, then paste the code
Claude shows back into the app (there is no automatic return — Anthropic has no redirect for this app). The
login lives in a Keychain item only QuotaVadis owns, so macOS stops asking for Keychain permission.
Reconnect or sign out any time in Settings ▸ Accounts. The other tools reuse the sessions they already keep:

| Tool | Credentials | Usage | Cost |
|---|---|---|---|
| Claude | QuotaVadis's own login (or, under advanced sources, Claude Code's Keychain item `Claude Code-credentials`) | `api.anthropic.com/api/oauth/usage` + `/profile` | local `~/.claude/projects/**/*.jsonl` |
| Codex | `~/.codex/auth.json` | `chatgpt.com/backend-api/wham/usage` | local `~/.codex/sessions/**/*.jsonl` |
| Cursor | Cursor.app `state.vscdb`, else Cursor Agent CLI (`agent login`) Keychain item `cursor-access-token` | `cursor.com/api/usage-summary` (+ Grok Bot) | `cursor.com/api/dashboard/get-filtered-usage-events` |

Cost figures for Claude and Codex are estimates at API list prices (models.dev catalog, cached daily);
subscriptions are not billed per token. Cursor cost is what Cursor itself metered.

## Command line

The app bundles `quotavadis`; install the symlink from Settings ▸ General, or run it directly from
`/Applications/QuotaVadis.app/Contents/MacOS/quotavadis-cli`. Homebrew users can also `swift build -c release --product quotavadis` from a checkout.

```
quotavadis                  table of every tool
quotavadis --json           snapshots as JSON
quotavadis --watch 60       refresh in place
quotavadis --provider codex
quotavadis cost             30-day cost & token estimates
```

## No Claude Code? No problem

Claude limits can also come from a claude.ai web session: the Claude desktop app or Chrome are read automatically
(decrypting their cookie store with the app's Safe Storage key from your Keychain), or paste the `sessionKey` cookie in
Settings ▸ Accounts ▸ advanced Claude sources. Every organization with limits shows up as its own row.

## Build

Requires Xcode 26 and [xcodegen](https://github.com/yonaskolb/XcodeGen).

```sh
swift test                      # QuotaCore unit tests
swift run quotactl              # live table from your accounts
swift run quotactl --cost       # 30-day cost/token report
swift run quotactl --raw        # raw API responses
Scripts/install-local.sh        # build Release, install to ~/Applications, launch
Scripts/release.sh 0.x.y        # Developer ID archive → zip (Sparkle) + DMG (install)
Scripts/make-dmg.sh path/to/QuotaVadis.app   # DMG only, from an already signed+stapled app
```

`QuotaCore` (SwiftPM) holds models, fetchers, scanners and pricing; `Apps/Mac` is the SwiftUI menu bar app.

## Credits

Made by [Václav Zmrhal](https://zmrhal.cz). Data-source research owes a lot to
[CodexBar](https://github.com/steipete/CodexBar) (MIT). Not affiliated with Anthropic, OpenAI or Cursor.
