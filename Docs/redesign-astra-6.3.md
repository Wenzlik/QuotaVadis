# QuotaVadis · Astra 6.3 redesign proposal

**Decision for Václav** — Keep the provider layout. Change what earns a warning.

Scope covers the Mac menu bar, popover and dashboard, the iOS companion, both widget extensions, local notifications and the shared Swift model. Baseline is the supplied 0.6.4 checkout on `docs/redesign-astra-6.3`. This is a read-only design review with illustrative data and proposed implementation steps. Layouts are wireframes. No builds, live accounts, network calls, simulator runs or visual tests informed the proposal. Treat the parallel pace tooltip as present.

[Decisions](#1-executive-summary) · [Code review](#2-what-the-current-implementation-tells-us) · [Layouts](#3-interaction-and-visual-design) · [Calculations](#4-calculation-specification) · [Architecture](#5-swift-architecture-and-compatibility) · [PR plan](#6-delivery-plan) · [Questions](#7-open-questions-for-václav)

## 1. Executive summary

1. **Give each number one meaning.** The large percentage and fill show measured usage. A neutral tick compares it with elapsed time. Only the labelled outlook and its status symbol express future risk.
2. **Answer the Grok Bot question in the card.** Show “7-day pace · 31% used / 33% elapsed”, “Estimate · ~97% at reset” and, when informative, “If the last 60 min continue · full around 17:57”. No red 31%, no warning from that scenario alone.
3. **Limit the reach of a burst.** Blend recent activity into at most the next hour, then resume the window average. Show how much recent evidence actually exists. Require repeated evidence before escalating a prediction.
4. **Preserve personal priorities.** Keep the large chosen limit above two-up secondary cards. Put “Main bar” in a visible menu on every provider. Keep a missing choice saved. Surface a threatened secondary limit without replacing the main one.
5. **Make Most at risk navigable.** Default to bottom, preserve top and hidden. Count independent constraints once, distinguish reached, predicted, watch and unavailable, and jump straight to the affected limit.
6. **Use one measurement time and one assessment.** Calculate once per observation on the publishing Mac. Send optional compact evidence alongside the existing snapshot so a phone that missed polls and a widget can explain the same estimate.
7. **Separate connection health from quota.** Replace the blanket “Updated now” with coverage and measurement ages. Preserve last known values, pause predictions on failure, and offer the right recovery on the right device.
8. **Separate control surfaces.** The popover answers “Can I keep working?”, the existing dashboard explains the estimate and costs, and Settings controls sources, display and interruptions. Keep the menu-bar reading independently configurable.
9. **Protect trust at small sizes.** Keep red text legible in every theme, provide non-colour cues and accessible explanations, and reserve notifications for measured events or explicitly enabled, confirmed predictions.

### Three decisions at a glance

| Situation | What I should learn without hovering | Action |
|---|---|---|
| Grok Bot, 31% used, burst this hour | Close to even so far. The earlier time assumes the burst continues. | Continue, or inspect the recent rate before starting another long job. |
| Session, 97% used, sustained demand | 3% left. The estimate puts full usage about 33 min before reset. | Pause, switch tools if appropriate, or check reset options. |
| Cached session, 97%, sign-in failed | 97% was the last reading. Current headroom is unknown. | Reconnect on the Mac. |

## 2. What the current implementation tells us

Paths below are relative to the repository. In tables, **Core** means `Sources/QuotaCore/`, **UI** means `Sources/QuotaUI/`, and **Mac**, **iOS** and **Widgets** mean `Apps/<platform>/Sources/`. Line numbers refer to the reviewed checkout. The root `Package.swift` defines both libraries, the CLI and `QuotaCoreTests`. `project.yml:4–12,23–39,70–81,128–168` sets up Swift 6, complete concurrency checking, macOS 15, iOS 18 and two extensions sharing source. The design needs no new framework target.

### 2.1 Why a red 31% can be “on pace”

Follow a single observation through the product.

1. **Cursor supplies two clocks.** Core `Cursor/CursorUsageFetcher.swift:10–21,65–110` fetches the plan and an optional bot reading. `grok-bot` belongs to Cursor. It can have its own start and reset. The plan, Auto and Other use the billing cycle. Failure of the separate bot read can look like disappearance.
2. **Pace compares totals.** Core `UsagePace.swift:5–62`, `UsageWindow.pace`, divides elapsed time by duration and subtracts that percentage from usage. Absolute gaps below 3 points count as on pace. The label prints a percent sign for a difference in percentage points. The tooltip helps with the tick. It cannot explain the independent red signal at a glance.
3. **The forecast can extrapolate ten minutes over days.** `UsageForecaster.forecast` in the same file, lines 245–326, uses the first and last samples inside a trailing hour when they span at least 600 seconds and rise. Otherwise it uses the start-to-measurement average after 300 seconds. A flat hour falls back too. Any crossing strictly before reset is at risk. A projection of at least 85% that fits is watch. Stale 100% is handled ahead of the age guard.
4. **The forecast paints the observation.** UI `ProviderViews.swift:232–305,335–354`, `LimitBar`, uses forecast risk for percentage and fill, and a different tint for pace. The forecast basis lives in help text. “Last hour” can mean a much shorter span. UI `Glass.swift:60–97` converts risk back into representative percentages for colour. Without a forecast, Core `UsagePace.swift:143–151` falls back to `UsageLevel` at 50/80 (Core `Models.swift:8–11`). Losing evidence can turn 81% red.
5. **The same prediction changes visibility and the summary.** Core `Models.swift:143–179`, UI `ProviderViews.swift:156–180` and Core `UsagePace.swift:175–239` promote a threatened minor window and rank by risk, usage, then earliest reset. Watch can count as “on track”. Missing projections are tracked but the risk headline can hide that count. A stale percentage can still rank by threshold.

The calculations answer different questions. One measures the past against a uniform budget. The other assumes a recent slope persists. The design failure is presenting both as verdicts of equal authority.

### 2.2 What to retain and where the seams show

| Area and evidence | Consequence for the design |
|---|---|
| Mac `MenuPanel.swift:15–87,158–193,219–260` uses a 360 pt self-sizing scroll view, theme-specific header, completion time, expandable rows, context picker and placement preference. UI `ProviderViews.swift:39–125` mixes health, credits, account, chart and navigation in expansion. | Keep sizing safeguards, footer and keyboard shortcuts. The primary control is hard to discover. An expanded chart pushes unrelated limits away. “Updated” reports completion even if one fetch failed. |
| Mac `ProviderDashboardView.swift:7–55` already opens a resizable window per instance. UI `CostCharts.swift:19–60,115–195` has metric selection and daily readout. Core `Cost/CostModels.swift:37–63` retains publishing zone. | Reuse the dashboard and chart. Keep today's calendar bucket and cost provenance separate from quota history. A provider-level log estimate cannot explain an organization-specific limit. |
| Mac `SettingsView.swift:5–45,132–166,254–357,372–459` already has a sidebar. Main choices and summary live in General, theme under Menu Bar, account setup under Accounts. Mac `WelcomeView.swift:16–22,124–211` stages provider selection, Claude and review. | Group decisions by what the user sees. Preserve setup consent, source controls, widget diagnostics and update channel. |
| Mac `AppModel.swift:15–44,469–521,633–672` offers highest usage, provider slots, concrete windows and first credit line. `MenuBarBarImage.swift:34,176–182` colours by usage. `QuotaVadisApp.swift:48–76` documents the single-image constraint. | “Highest usage”, chosen main and highest risk can legitimately differ. Name them. Check visibility on explicit window and spend paths too. Avoid silently switching a spend selection when credit order changes. |
| Core `UsageService.swift:52–55,76–88,118–140` can return cached Claude data as fresh inside a five-minute floor. Mac `AppModel.swift:690–749` records fresh results at the default record time after the batch, while streaming some widget updates before that. Core `UsagePace.swift:329–409` keeps up to 600 samples per key. iOS records by device and measurement time. | A cache hit or slow sibling can move the apparent sample time on Mac. A widget may observe a new value with older evidence. Use the same timestamp and generation for each accepted observation. |
| Core `Sync/ProviderSyncStatus.swift:34–65` uses an error override and max(15 min, twice the interval + 1 min). Core `AdaptiveRefresh.swift:16–25` varies 2–30 min. Mac `AppModel.swift:586–617,775–784` uses 30 min for adaptive forecasts but sends the stored zero for status. UI `ProviderViews.swift:60–66` constructs status without an interval. | Adaptive data at age 20 min can be marked stale at 15 min and still support a forecast until 61 min. Failed states with a recent cached snapshot can still project. Use one explicit deadline. |
| iOS `ContentView.swift:12–40,70–137,186–226`, `ProviderCard.swift:24–54`, `DeviceStore.swift:19–29,147–204` already share cards, badge, selected Mac and split navigation. A separate worst percentage competes with the chosen main. History samples depend on arrivals. The pick uses only instance ID. | Remove the orphan percentage. Scope picks to the Mac. Preserve active-scene minute ticks and coalesced refresh. A sparse phone history should explain a fallback. |
| Widgets `QuotaWidgetBundle.swift:10–20`, `Provider.swift:18–56`, `Views.swift:63–90,115–175,211–245`, `FixedAndSwitcher.swift:163–190`, `PaceWidget.swift:9–48,138–154` use first matching provider, worst window or prefixes. Pace draws a straight line from origin to a single observation. Core `Sync/WidgetContentState.swift:58–110` schedules stale/reset boundaries and gives empty states reasons. | The straight segment can look like observed history. A later account or binding limit can disappear in truncation. Preserve reasoned empty states and timeline boundaries. Extend them for credit-only and explicit unlimited data. |
| Core `QuotaAlerts.swift:18–116` tracks threshold, reset and growth of each credit line. Mac `AppModel.swift:1089–1106` filters fresh states and ties reset delivery to the threshold switch. iOS `DeviceStore.swift:72–92` uses Core `Sync/SyncPayload.swift:30–43` which admits stale snapshots. | A cached reading can notify on one platform. A Cursor included amount can enter paid-growth logic. Alert keys omit the publishing Mac. Separate eligibility, money semantics and delivery policy. |

**Historical context.** `Docs/astra-review-fixes.md` records a 380 pt MVP and a synthetic illustration. The current width and resizable dashboard supersede that description. Keep the documented timeout, account invalidation, removal queue, successful-empty versus failed-read distinction, model visibility and privacy protections. `Releases/0.6.4.md` restores Cursor via its alternate login and tracks bot activity. Preserve that recovery path. `README.md` documents provider sources and the distinction between list-price estimates and Cursor metering.

### 2.3 What a “limit” means by provider

| Input today | Keep or clarify |
|---|---|
| Core `Claude/ClaudeUsageFetcher.swift:78–109` maps five hours, seven days, scoped weekly models, extra usage and reset grants. | Session, Weekly and Fable can all constrain work. A reset grant is inventory. Extra usage has no reset in this mapping. Never borrow the session reset. |
| Core `Codex/CodexUsageFetcher.swift:30,67–107` classifies by seconds, defaults missing duration to five hours, marks model windows non-prominent, validates explicit unlimited, and represents a prepaid balance as zero used against balance. | A weekly-only account gets Weekly. Preserve model-specific warnings. Carry duration provenance and explicit balance/unlimited semantics through mapping. “0% used” is misleading for a balance. |
| Core `Cursor/CursorUsageFetcher.swift:69–108` computes a month back from cycle end, promotes sublimits above total + 0.5 points and checks included dollars against reported percentage within 1.5 points. | Preserve pooled-seat protection. Included dollars describe the plan. On-demand is paid. Model allowances and Grok Bot have separate identities. Auto at the same percentage as total can be shown by the new layout even when currently minor. |
| Core `Antigravity/AntigravityUsageFetcher.swift:25–40` inverts remaining fraction and defaults unknown bucket kinds to weekly. Core `Models.swift:13–20` keeps Gemini's stored name `antigravity`. | Preserve stored IDs. Mark an unknown duration as unknown. Validate empty or invalid readings without declaring success or unlimited. |

## 3. Interaction and visual design

### 3.1 The popover is for decisions

Keep `MenuBarExtra(.window)`. Target **392 pt** wide, 12 pt outer insets, 12 pt card padding, 8 pt gaps and two 168 pt secondary cells. The extra 32 pt over today's panel buys a readable basis and reset. Fit to available screen width, falling back to one column when either cell would get under 156 pt or text cannot fit. Use intrinsic-height stacks inside the current bounded scroll approach. Reserve header and footer first, then cap the list at the smaller of its content and remaining visible screen height with 16 pt clearance. Measure on the screen hosting the panel. Keep a stable gutter for legacy scrollbars and a visible scroll cue. No horizontal scrolling or shrinking warnings to fit.

Wireframes use `#` for measured fill, `|` inside a track for even pace, `!` for a confirmed problem and `>` for navigation. Bars are schematic. Examples show independent snapshots unless grouped together.

**Normal · this Mac, Saturday 06:23**

```text
+------------------------------------------------+
| GoodLimits.ai     2 of 2 current     [Refresh] |
| This Mac                       Measured now    |
| +--------------------------------------------+ |
| | Claude Code   Pro             [Main v] [>] | |
| | Session                           2% used  | |
| | [#----------------------|----------------] | |
| | Resets 08:35                      in 2h12m | |
| | 5h pace     54 pts below even              | |
| | Estimate    ~4% at reset / window avg  [i] | |
| | +------------------+  +------------------+ | |
| | | Weekly       20% |  | Fable         0% | | |
| | | [###---|-------] |  | [------|-------] | | |
| | | Wed 11:11 / 4d   |  | Wed 11:11 / 4d   | | |
| | | 7d / 20 pts below|  | 7d / 40 pts below| | |
| | | ~50% / 7d avg    |  | ~0% / 7d avg     | | |
| | +------------------+  +------------------+ | |
| +--------------------------------------------+ |
| +--------------------------------------------+ |
| | Codex                        [Main v]  [>] | |
| | Weekly                           11% used  | |
| | [####----|-------------------------------] | |
| | Resets Thu 20:47                 in 5d 14h | |
| | 7d pace     9 pts below even               | |
| | Estimate    ~55% at reset / window avg [i] | |
| +--------------------------------------------+ |
| Closest limit    Claude Code / Weekly      [>] |
| 4 estimates within limits                      |
|------------------------------------------------|
| [Settings]                      [About] [Quit] |
+------------------------------------------------+
```

Show a common measurement age only when rows share the displayed minute. Otherwise put age on each provider. Count provider instances for health and distinct limits for risk. “2 of 2 current” means both observations are usable, independent of forecast readiness. Keep the GoodLimits.ai wordmark in that theme, QuotaVadis elsewhere, and the app name in accessibility labels.

**Grok Bot · the case that should change**

```text
+------------------------------------------------+
| Cursor   Team           [Main: Grok Bot v] [>] |
| Grok Bot                              31% used |
| [#############|------------------------------] |
| Resets Wed 22:57                     in 4d 16h |
| 7-day pace    31% used / 33% elapsed           |
|               Near even                        |
| Estimate      ~97% at reset / blended     [i]  |
|               Low confidence                   |
| Recent burst  If the last 60 min continue,     |
|               full around 17:57 today          |
| +--------------------+ +---------------------+ |
| | Included total  3% | | Auto (Cursor models)| |
| | [#---|-----------] | | 3% [#---|---------] | |
| | Dec 30 06:23 / 18d | | Dec 30 06:23 / 18d  | |
| | Cycle / -37 pts    | | Cycle / -37 pts     | |
| | ~8% / cycle avg    | | ~8% / cycle avg     | |
| +--------------------+ +---------------------+ |
| [All limits & spend]                           |
+------------------------------------------------+
```

The signed compact gap means “37 points below even”. Prefer the words when space permits. Use **neutral** ink for 31%, fill, pace and the burst scenario. A small waveform identifies recent activity. No warning triangle, badge, push or at-risk count. The conditional stays on the card when it changes the decision. Remove it when the recent sample expires or converges with the estimate. Never put two unlabeled times side by side.

**Open the estimate** with the info button, Return on a focused limit, or tap on iOS. Use a lightweight anchored panel on Mac and a sheet on phone. Keep the parallel pace tooltip and its keyboard equivalent. Both lead to the same explanation.

```text
Grok Bot                              Sat 06:23
31% used. 69% left.                  7-day limit
Even use by this reading                    33%
Window average                     0.56 pts/hour
Last 60 min                        5.97 pts/hour
Estimate by reset                           ~97%
We give recent activity extra weight for one
hour. After that we use the 7-day average.
If that last hour repeated until full, you
would hit the limit at 17:57, 4d 5h early.
Low confidence. Recent use changed sharply.
[Show measurements]             [Make main bar]
```

Tick help reads “At this reading, 33% of the 7-day window had passed. Using 33% would put you on an even path to 100% at reset.” The original comparison survives. Freezing the tick at measurement keeps it paired with the number beside it. Reset countdowns continue to move.

**Warning · same structure, stronger evidence**

```text
+------------------------------------------------+
| Claude Code                      [Main v] [>]  |
| Session                     97% used / 3% left |
| [####################################|####--]  |
| Resets 01:39                           in 36m  |
| 5h pace     9 pts above even / 88% elapsed     |
| ! Likely full around 01:06                     |
|   33 min before reset / blended estimate  [i]  |
|   Sustained rise over 60 min                   |
| [Weekly 20% ...]          [Fable 0% ...]       |
+------------------------------------------------+
| Most at risk     Claude Code / Session     [>] |
| 1 limit at risk             Full around 01:06  |
+------------------------------------------------+
```

The two lines headed by the triangle carry the high-contrast red. Numerals remain primary ink. At measured 100%, replace the estimate with “Limit reached · resets 01:39”. For a model, say “Fable limit reached · applies to Fable” and leave the other limits visible. For a spend cap, say “Budget reached” without claiming service is disabled. Offer “View reset options” in detail only when there are grants. Never imply QV redeemed one.

**Degraded, partial and empty states**

```text
GoodLimits.ai         1 partial / 2 unavailable [Refresh]
Claude Code   Last measured 42 min ago      [>]
  Session 97% then       [#################-]
  Sign-in needed. Estimate paused. [Reconnect]
Cursor        Plan measured 2 min ago        [>]
  Included total 3%             Resets Dec 30
  Grok Bot unavailable. Main choice saved.
  [Retry]                       [Connection]
Gemini        No reading yet
  Open Antigravity on this Mac, then [Refresh]
-------------------------------------------------
No confirmed risks / 2 limits unavailable
1 provider without a reading                  [>]
```

- **First use** retains the welcome flow. Choose tools, optionally connect Claude, review what sync shares and finish. Before completion show “Continue setup”. Afterward distinguish no tools selected (“Choose tools”), first read (“Reading Cursor…”), disabled, and installed but disconnected. Keep last values during in-flight refresh. Never animate through zero.
- **Failed or stale** keeps a muted, clearly dated last reading. Suppress pace tick, projections and live risk. Show “Last reported reset …” if helpful. If reset has passed, say “Waiting for a new window”. A failure without history gets no bar. Use safe recovery messages, no raw error dumps. Offer Accounts for sign-in, a user-initiated retry for permissions, and “Waiting to retry” for backoff. Respect the polling floor.
- **Optional source failed** keeps the plan live and marks just the previously known or selected bot unavailable. If the provider explicitly reports no bot allocation, explain that separately. The header counts an instance with a missing tracked sublimit as partial. Healthy sibling readings remain usable.
- **Uncertain** shows “Learning since reset”, “Reset time unknown”, “Recent data too sparse” or “Clock mismatch” as appropriate. Never fill these gaps with “fits”.

**Many providers or organizations**

```text
QuotaVadis      5 current / 1 stale     [Refresh]
[All 6] [Needs attention 2]           [Find ...]
Claude Code / Work   Session   42%   12:50  [v]
Claude Code / Lab    Weekly    11%   Thu    [v]
Codex / Work         Weekly    23%   Fri    [v]
  ! Spark weekly 92% / likely full Thu 14:10
Cursor               Grok Bot  31%   Wed    [v]
Gemini               Models    61%   Sat    [v]
Claude Code / Home   Stale     42m          [v]
-------------------------------------------------
Most at risk       1 at risk / 1 stale       [>]
[Settings]                       [About] [Quit]
```

This shows **optional compact mode** with illustrative account labels. Default remains full provider cards even on a long list. At five instances, reveal local Find, attention filter and “Collapse all”. Persist explicit density and disclosure choices. In compact mode each expanded row restores the full layout. Pin chosen accounts then preserve stable provider/instance order. Never reorder the list under the pointer. The filter includes watch, reached, likely, failed and stale. The unfiltered summary remains labelled “All accounts” during filtering. A summary jump clears conflicting filters, expands the target, scrolls and moves accessibility focus. No live search of private project data.

### 3.2 Card and summary contract

- **Header** shows mark, provider, disambiguating organization or local alias, health if needed, a visible “Main” menu and detail chevron. Preserve the context menu. Main offers Automatic plus every real window, including inactive sublimits with a valid reading. Automatic prefers session, then first overview limit, then first available cap if there are no windows. Support choosing an independent capped budget too. If a choice vanishes, show “Showing Weekly · Session unavailable” and restore it automatically on return.
- **Main** uses an 18 pt semibold monospaced percentage, 13 pt title, 10 pt track, 12 pt metadata and 13 pt warning on Mac. Secondary cards use 13 pt values, 6 pt tracks and at least 11 pt supporting text. Use semantic scalable iOS styles. Give every finite limit its own measurement, reset, pace and estimate or a specific absence reason. Use a two-tone outlined tick like UI `GoodLimitsTheme.swift:45–56` so it survives both filled and empty regions.
- **Secondary selection** starts with reached and likely, then watch, then provider order including useful sublimits. Show the first pair and “+N more” by default. Keep all reached/likely visible, adding rows as required. Odd final cell uses the full row. Preserve nonzero paid consumption as a separate concise line. Never repeat an included plan as a second spend card. Use stable IDs for focus when severity changes.
- **Summary** stays last in the scroll list by default. Top moves it before providers. Hidden removes it and the iOS badge, leaving inline warnings and independent notification preferences intact. Use “Most at risk” for reached/likely, “Watch” for tight, “Closest limit” for ordinary estimates and “Check readings” if only gaps remain. Counts should read e.g. “1 reached · 1 at risk · 2 watching · 1 unknown”. Do not count estimates twice or imply every limit fits when coverage is incomplete. Detail lists every reason in rank order.
- **Dashboard** opens directly from the chevron or a specific limit. Preserve the per-instance window. A segmented control shows Limits, Costs and Account. Limits has observed points, a dashed even-use guide, a distinctly dotted forecast ending at reset or full, gap breaks and an accessible data table. Offer the last hour and available window history, label the first retained point and avoid drawing invented history. Costs reuses daily selection, today/30 days, model and project views with source, date and Mac time zone. Show “Provider total on this Mac” once on the primary instance. Keep extra charges, included allowance and estimated list-price activity distinct. Account holds plan, seat, reset grants, source diagnostics and provider links.

### 3.3 Menu bar and Settings

```text
Icon + number        [QV 31%]       Cursor / Grok Bot
Selected bars        [(C)97! (X)11 (G)31]   ! likely
Missing / stale      [(G)--]  [(C)97~]      ~ last read
```

Keep Icon or Filled bars, circular/classic, vendor mark, colour icon, number inside/beside/off and up to four bars. Keep **Highest usage** as the default. It selects the highest measured eligible current window after exclusions. Add **Most at risk** from the same ranking as the panel and **Follow main** for an instance. A fixed window or cap stays fixed. Make exclusions explicit for Highest usage only. Most at risk falls back to the closest assessed limit, then a clearly named highest current reading if none have predictions. No current reading yields a dash. For a specifically selected stale limit show its last reading with a clock. Disabled sources cannot supply cached values.

Use neutral fill by length, a shape for watch, triangle for likely and a stop mark for reached. Preserve a single composed image with per-slot states. With numbers off retain marks. Give VoiceOver the actual source, limit, percentage, status, age and reset. Opening the panel highlights the source without moving the card or changing the summary placement. Preview unavailable, fresh and warning examples in Settings.

```text
Settings
+-----------------------+-----------------------------------+
| General               | Limits & appearance               |
| Accounts              | Theme                [Auto     v] |
| Limits & appearance * | Preview        [Usual][Burst][!]  |
| Menu Bar              | Most at risk  [Bottom|Top|Hidden] |
| Notifications         | Density       [Full cards      v] |
| Sync & Widgets        | Main bars                         |
| Cost Estimates        | Claude Code   [Automatic       v] |
| Updates               | Cursor        [Grok Bot        v] |
|                       | [Arrange accounts] [Explain pace] |
+-----------------------+-----------------------------------+
```

Apply changes immediately. One binding serves picker and card. Preserve the saved value on preview. No forecasting sliders.

| Pane | Decisions and recovery |
|---|---|
| General | Launch at login, Adaptive or fixed cadence, next attempt and reason, CLI installation/status. |
| Accounts | Track toggles, selected login source and last successful measurement per instance, reconnect, advanced Claude sources, Cursor app/Agent fallback guidance. Provide a clear appearance when the tool is enabled but undetected. |
| Limits & appearance | Theme including Auto explanation, layout and order, main picks, placement and accessible sample cards. |
| Menu Bar | Source before style, live single-image preview, reorder up to four bars and configure exclusions. |
| Notifications | Per-category toggles, threshold, scope, system permission status, sample alert and “Send test”. Explain duplicate delivery across devices. |
| Sync & Widgets | Sync disclosure before enabling, device and transfer health, remove publication and retry even when off, handoff age, refresh and existing repair tools. |
| Cost Estimates / Updates | Keep pricing assumptions including Fast mode apart from plan limits. Preserve update checks and channel selection. |

### 3.4 iOS companion

Keep **Limits** and **Settings**. The first screen always identifies the publishing Mac. Pull to refresh means “Check iCloud”, with no implication that a remote Mac just polled the provider. Keep the existing background and foreground fetch paths. When switching Macs, reset navigation to a valid selection and update the App Group payload together. If a deliberately selected Mac is missing, offer another device explicitly before sending notifications for it.

```text
+----------------------------------+
| Limits             [Work Mac v]  |
| Transferred 1m ago   [Check now] |
| Cursor                  2m ago > |
| Grok Bot               31% used  |
| [##########|------------------]  |
| Wed 22:57 / in 4d 16h            |
| 7d pace / 31% used, 33% elapsed  |
| ~97% at reset / blended      [i] |
| Low confidence                   |
| If the last 60m continue,        |
| full around 17:57 today          |
| [Included 3%]       [Auto 3%]    |
| [Choose main]      [All limits]  |
| ...                              |
| Most at risk / 1 limit         > |
| Claude Code / Session            |
|----------------------------------|
|      Limits (1)      Settings    |
+----------------------------------+
```

Here the omitted provider supplies the warning. Keep the full reset/pace/estimate rows in each secondary cell as on Mac. Remove the separate unlabeled worst number. Use a header link and distinct buttons, avoiding nested buttons inside a card-wide navigation link. The limit sheet opens the same assumptions and offers “Make main”. Long press remains a shortcut. Details show limits, credits, cost provenance and read-only account information. “Reconnect on Work Mac” explains where to act.

On wide windows retain `LargeWindow.swift` split panes and reserved-region handling. Put the selected account's detail beside the stable list. At large Dynamic Type stack secondary cards, allow all warnings to wrap and prefer vertical labels to scaled-down text. Use 44 pt minimum touch targets. On an empty device list show setup steps on Mac, iCloud state and Retry. A read failure keeps the last good list with its original ages. A confirmed empty response clears it and the widget file.

### 3.5 Widgets

Keep existing widget kinds and family support. The illustrated sizes refer to families, with layout chosen from available space. Use the same assessment and measurement timestamp as the app. A tiny surface that cannot carry a forecast qualifier should show measured information only.

```text
Small / Tool             Medium / Tool or Switcher
+-------------------+    +----------------------------------+
| Cursor       2m   |    | Claude Code   Session   97%   1m |
| Grok Bot          |    | [#########################|#--]  |
| 31% used          |    | ! Likely full 01:06 / blend      |
| [####|---------]  |    | Resets 01:39    5h / +9 pts      |
| 7d / near even    |    | Weekly 20%          Fable 0%     |
| Wed 22:57         |    +----------------------------------+
+-------------------+

Medium / Overview        Large / Overview
+-------------------+    +----------------------------------+
| ! Session 97%     |    | 1 likely / 1 stale     Work Mac  |
| Codex Weekly 11%  |    | Claude Code  Session 97%  01:39  |
| Cursor Grok 31%   |    | ! Likely full 01:06 / blend      |
| Gemini stale      |    | Weekly 20%             Fable 0%  |
+-------------------+    | Codex       Weekly 11%  Thu      |
                         | Cursor      Grok   31%  Wed      |
                         | Gemini      Measured 42m ago     |
                         | +2 more                       > |
                         +----------------------------------+

Pace / large or extra large          iOS accessories
+--------------------------------+   circular   (31) + mark
| 7-day comparison     Measured  |   inline     Grok 31% / Wed
| Grok Bot   31% [#####|------]  |   rectangle  Cursor / Grok
| Even       33%   2 pts below   |              31% / Wed 22:57
| Weekly     20% [###---|-----]  |
| Even       40%  20 pts below   |
+--------------------------------+
```

| Family | Rule under pressure |
|---|---|
| Fixed and configurable Tool, Switcher small/medium | Default to local main choice. For an explicit account/limit pin never silently substitute. Reserve a line for a more urgent sibling, e.g. “! Spark 100%”. In medium show up to two siblings. Switcher tabs select providers, with clear selected state. Drop decorative marks before data. |
| Overview medium/large | One row per instance before truncation, ordered by severity then stable user order. Show up to four instances, compact secondary detail in large, and an accurate overflow count. Put provider or unambiguous mark back beside each short title. |
| Pace small/medium/large, extra large where supported on iOS | Replace the implied time series with the measured bar and even tick. One comparison in small, one with the two numbers and explanation in medium, two in large, up to four in extra large. Say “Window length unknown” if needed. |
| Tool accessories on iOS | Respect tinted and monochrome rendering. Prioritize identity, measured amount and stale/reached shape. Suppress stale numbers when a clock or age will not fit. Never substitute zero for missing data. Offer privacy redaction. |

Initially follow the current local Mac or iOS-selected Mac. Add optional account and limit parameters to the configurable Tool intent using only records in that local handoff. For fixed kinds use per-provider choice in host Settings, falling back to the most urgent eligible instance with an identifying alias. Do not copy every Mac to the extension just to populate a picker.

A tap targets the matching account and limit in the dashboard or iOS detail. Use an opaque local route ID resolved against the current handoff. An expired ID opens the overview with “Selection unavailable”. No account names or paths in URLs. Retain the current timeline reload request and add entries for evidence expiry, crossing-time expiry, stale and reset boundaries, including capped spend. A timeline may show “Estimate elapsed · check app”. It cannot infer consumption or a successful reset. Prefer absolute reset times on tiles where countdowns can freeze.

### 3.6 Notifications

Measured threshold and reset events remain familiar. Forecast warnings are a **separate opt-in**, off by default. Keep the phone's master switch and make the Mac's threshold “Never” unambiguous. Existing users who disabled the threshold must not suddenly receive reset alerts. Let them choose reset independently going forward.

```text
Claude Code / Session                 Likely full
97% used. Blended estimate puts full usage at 01:06.
Resets 01:39. Measured 01:03.
[View limit] [Snooze 1 h]

Cursor / On-demand spend              Paid usage
Up $0.40 to $2.10. Included total is at 3%.
[View spend] [Snooze 1 h]
```

- Evaluate on distinct, current measurements only. Retain 70/80/90% options. Use measured “80% used” language even when the estimate fits. Thresholds apply to independent windows, including model limits. Offer a separate cap event for budgets. Confirm resets by a new cycle with fresh usage after a warned or reached cycle. A countdown reaching zero or a small correction never triggers it.
- Notify once on entry to confirmed likely if the projected time is still ahead and within the next two hours. Recheck on each new measurement if confirmation occurred earlier than that. Never send for a recent scenario, watch, stale data or a low-confidence estimate. If the measured cap has already been reached, say so instead of sending a prediction. Respect category preferences. For simultaneous events in a limit, prioritize reached, likely, then threshold and mark the combined events handled. Summarize multiple affected models from one refresh in one provider thread.
- Gate growth alerts on **paid** classification. Establish a baseline on first observation or cap/unit/account change. Compare provider minor units where known, otherwise preserve the existing increase tolerance of 0.005 native units. Reset baseline on decreases. Retain a one-hour cooldown per paid line. Report the delta and current amount without inferring which model incurred a charge.
- Persist snooze and event state per device, instance, limit, cycle and category, surviving restarts. A one-hour snooze mutes this limit across categories. On expiry reassess on the next new reading. Do not replay old events. Avoid initial alert floods after migration or a device switch by seeding state. Keep local delivery and explain that enabling on both devices can produce two notifications. No cross-device delivery guarantee. Omit private account details from previews. Permission denied leads to System Settings.

### 3.7 Accessibility and visual acceptance

Keep Auto, Default, Observatory and GoodLimits.ai. Use brand colour for provider identity. Keep backgrounds quiet under text and use the same semantic roles across themes. Target at least **4.5:1 for all text**, **3:1 for graphical indicators** and 7:1 text in increased-contrast mode. The proposed sRGB pairs below are calculated on flat surfaces with the relative-luminance ratio `(lighter + 0.05) / (darker + 0.05)`. Verify them again on rendered UI.

| Role | Light on `#F2F2F2` | Dark on `#222224` |
|---|---|---|
| Likely or reached text | `#B42318` · 5.87:1 | `#FF9B96` · 7.85:1 |
| Watch text | `#804000` · 7.08:1 | `#FFCA80` · 10.60:1 |

Use full-opacity text. Keep a fixed opaque **card surface** under semantic text if materials, gradients or nested tints reduce contrast. No individual red pill behind a red caption. Increased contrast may use primary black/white text plus an outlined warning shape. Verify actual composites, light and dark wallpapers, tinted widgets, disabled controls and outlined tick over every fill. Check Reduce Transparency, Reduce Motion and Differentiate Without Color.

Group a limit's reading for VoiceOver, followed by separate actions. Example speech is “Cursor, Grok Bot. 31 percent used. 33 percent of seven days elapsed. Near even. Estimated 97 percent at reset, low confidence. If the last hour continues, full today at 17:57. Resets Wednesday at 22:57.” Speak “percentage points” in full. Announce state changes once, never every countdown tick. Tab follows reading order. Return opens the focused control, Escape dismisses the explanation before the panel, and Command-R, Command-comma and Command-Q survive. Localize plurals, relative spans and clock formats. Test long model names, 12-hour time, right-to-left labels and 200% text.

## 4. Calculation specification

All parameters below are proposed starting values in a versioned policy. They are intentionally deterministic and need replay evaluation. Confidence describes evidence quality, never a calibrated probability.

### 4.1 Time, units and eligibility

Let `t` be the measurement time (`fetchedAt` unless a limit has an explicit sample time), `n` the evaluation clock, `s` the cycle start and `e` the reset instant. All durations in the equations are hours. Use absolute instants and unrounded values. Only format in the viewer's time zone. `u` is measured percent used, `L = e - s`, `a = t - s`, `R = e - t`.

1. Resolve an explicit start/end first, then a reliable provider duration ending at reset. A documented 5h or 7d contract is acceptable. For a known calendar billing cycle derive the previous boundary using the provider zone and anchor where available. Mark inferred calendar intervals approximate. Never silently turn unknown model windows into weeks. Record provenance before a mapper inserts a fallback. Label genuinely rolling or replenishing limits “Rolling” and withhold a linear deadline unless the provider supplies a meaningful fixed boundary.
2. Reject invalid numbers, negative usage, inconsistent units, nonpositive length and contradictory boundaries. Preserve valid raw values above 100. Clip only track geometry. Missing measurement time is unknown. A timestamp up to 2 min in the future gets age zero and an “approximate time” qualifier, with predictions and new alerts held until the clock catches up. Beyond 2 min, quarantine, mark “Clock mismatch” and retry. Never move a sample forward to sync time.
3. Attach a deadline at measurement. For actual scheduled delay `I` in seconds (the maximum of the next scheduled interval and provider floor), use `staleAt = t + max(900, 2 * I + 60)`. Freeze that delay for this observation. For old payloads use the supplied positive interval or the existing 15 min minimum. A failed read with a cached result is stale immediately for that scope. Treat `n >= staleAt` as stale. If `n >= e`, say “Waiting for new reading”. Never set usage to zero locally.
4. **Prediction lifetime** is shorter when needed. Expire at the earliest of stale deadline, reset, estimated crossing or `t + 15 min` for a recent/blended estimate. A window-only estimate may last until the earlier of stale, reset and crossing. On expiry hide any past ETA, stop counting predicted risk and request a normal refresh when allowed. Show “Estimate needs refresh” with the measurement. Current measured headroom and reached status remain valid until stale/reset. After failure even a prior 100% says “Last measured at 100%”. A clock tick can expire evidence, never confirm it.

### 4.2 Pace measures the whole window so far

```text
expected = 100 * a / L                  when s <= t < e
gap      = u - expected                 percentage points
left     = max(0, 100 - u)
```

Show the neutral tick at `expected`. Use “Near even” for `abs(gap) < 3`, otherwise “N pts above even” or “N pts below even”. Include the duration in the row. At 97 used versus 88 elapsed the gap is **9 points**. At 2 versus 56 it is **54 points below**. Use measured values in the explanation even inside the deadband. For the first five minutes use “Just reset” with the measured amount and reset time. Omit pace until then. No colour, sorting or alert depends on the gap alone.

### 4.3 Rates and confidence

**Prepare history.** Partition by device, login generation, instance, limit and cycle. Accept only strictly newer measured values. Never manufacture a point for a cache hit, refresh completion, widget reload or duplicate transfer. Retain the current measurement as the endpoint. Coalesce identical readings less than 120 seconds apart in storage without losing the live endpoint. Keep a maximum of 600 observations per series and age out inactive keys following the current pruning policy.

Change cycle on a verified rollover or explicit reset. Normalize transport precision when comparing boundaries. For drifting reset dates without a reliable cycle ID, split evidence on a change greater than two minutes and mark the start uncertain until verified. A drop over 5 points or a drop over 1 point to below 1% breaks the series as in today's reset heuristic. A break alone is insufficient evidence to announce a reset. After an unexplained break with unchanged dates, withhold the start-based average until the origin is known again. Keep one-point dips as raw observations, use a running maximum only for recent increments within the sample slice, and suppress recent blending on unresolved declines greater than one point. Never replace the displayed measurement with the running maximum.

**Baseline.** For a known, valid origin and `a >= max(1/12, min(0.25, L / 4))` hours, use `b = u / a` points/hour. This is the cumulative average including idle time. A measured zero can yield zero. In the first 15 minutes of ordinary windows prefer “Learning” over an unstable slope. If high usage is already measured the headroom warning still applies.

**Recent.** Take the newest contiguous sequence of same-cycle observations inside `[t - 1h, t]` including the endpoint. Let `d` be their actual span in hours and `k` their distinct count. With at least two samples, `d >= 1/6` and no gap over 30 min, compute `r = max(0, u - first.used) / d`. Report the actual span, e.g. “Last 23 min”. Otherwise there is no recent estimate. Avoid a 60-minute label on 10 minutes of data.

**Evidence for blending.** Define the smallest credible change `q` as the reported resolution in percentage points, default 1 for integer feeds and 0.1 for fractional feeds. For capped amounts use one native increment divided by cap times 100. Count rising intervals using the running maximum and require a total gain of at least `q`. Qualify for blending with at least four points over 30 min, no gap over 20 min, and increases in at least two intervals whose end times are at least 10 min apart. A flat trace, a single jump or two sparse points cannot change the central rate. Suppress the numeric scenario for a flat or sub-resolution change. A one-jump rise may be labelled “One recent increase” in detail. Repeated readings of the same observation never count toward confirmation.

```text
w = 0.60 * min(1, d / 1h)     if qualified and b exists, otherwise 0
h = min(R, 1h)
v = (1 - w) * b + w * r       when w > 0, otherwise b
```

Use `v` for the next `h`, then `b`. This simple two-stage model deliberately limits the influence of a sustained hour on a long billing cycle. Recompute from scratch at the next genuine observation. It can lag a permanent workload change. Keep the recent-only scenario visible when that lag matters.

| Evidence level | Concrete rule and UI |
|---|---|
| Unavailable | No valid basis or expired reading. Show the specific reason. |
| Low | Inferred boundaries, estimated start fallback, age of window below 30 min, or an unusually divergent recent rate with more than 6h remaining. Show “Low confidence”. Suppress predictive red and alerts. |
| Moderate | Known start, at least 30 min elapsed, usable baseline and no low condition. Includes a window-only average. Label “Window avg” or “Blended”. |
| Strong | Moderate plus qualified recent data spanning at least 45 min with at least five samples and either rates within a factor of two or reset within one hour. Show “Sustained rise over N min” when applicable. |

Compare rates with `max(b,r) / max(min(b,r), 0.01)`. “Unusually divergent” means ratio > 3 with a positive credible recent rise. Count a divergent recent rise on a long horizon as low even when there are many samples within that hour. A recent spike remains informative without a strong claim about next week. With unknown start but known reset, show only a qualified **conditional** recent projection, low confidence, no tick or central prediction. With no reset, allow a measured rate and conditional time-to-cap in detail if a stable accumulation model is known. Omit end-of-window claims.

### 4.4 Projecting demand and time to full

```text
Pbase   = u + b * R
Precent = u + r * R                     scenario only
P       = u + v * h + b * (R - h)      central demand by reset
need    = 100 - u
tau     = 0                             if need <= 0 (measured reached)
          need / v                      if v > 0 and need <= v * h
          h + (need - v * h) / b        otherwise if b > 0
          infinity                      otherwise
ETA     = t + tau                       only when 0 < tau < R
early   = e - ETA
```

Compute only with the inputs available. Branch around zero rates. For a recent scenario use `tauRecent = need / r` for positive rates. Do not mix the blended projection with a recent-only ETA. At exactly 100% at reset there is no early crossing. Use a one-second numeric tolerance at the boundary. Keep unconstrained demand internally, display “Likely full …” or “May fill …” in place of an implausible over-100% bar. Detail may show “Demand equivalent to 115% of allowance”. Use “About full at reset” for a near tie, “<1 min” for positive sub-minute gaps and “<1% left” when rounding could imply exhaustion. Do not round 99.6% used to a measured 100%. Never present rounded timestamps that reverse the order of events.

Show the recent conditional on the face when it predicts a crossing that the central estimate avoids, or it is earlier than the central crossing by at least `max(15 min, 0.1 * R)`. Require a credible rise and at least three readings. For a lone jump keep the exact scenario in detail and say “Recent jump · waiting for more readings”. On a confirmed warning prioritize the central ETA, moving the comparison into detail. Always label the basis, even in compact cards. With no recent data use “Window avg”, without claiming that activity has stopped.

### 4.5 Severity, persistence and rank

Use an ordinal score. These values order interventions and do not represent likelihood percentages. Evaluate from the top of the table down.

| Score | State | Entry rule | Presentation |
|---|---|---|---|
| — | Unavailable | Invalid, failed, stale, skewed or past reset | Muted clock or connection symbol and dated value. Outside live ranking. |
| 4 | Reached | Current measured `u >= 100` on a real cap | Stop shape and red “Reached”. Include in urgent count. |
| 3 | Likely early | Confirmed predictive candidate below | Red triangle and qualified time. Include in urgent count. |
| 2 | Watch | Current `u >= 90`, any central early crossing below the Likely threshold, or central `P >= 98` that still fits | Amber diamond. Give the cause, e.g. “3% left”, “May fill early · checking” or “Close at reset”. |
| 1 | Within estimate | Central estimate fits, moderate or strong, no higher rule | Neutral “~N% at reset”. |
| 0 | Uncertain | Current but low-confidence or missing forecast without higher rule | Neutral qualifier. Count separately from within-estimate. |

**Candidate.** Require a central ETA, moderate or strong evidence, and a material gap of at least `min(2h, max(5 min, 0.03 * L))`. For windows over 24h also require that the baseline alone predicts a material early crossing, or that the central ETA is within two hours with at least 90% measured. If the only rise in the recent slice is one jump, calculate the baseline just before that jump too. If that baseline would have fit or is unavailable, cap predictive severity at Watch until a second credible rise or the jump leaves the slice. This keeps small long-range errors and isolated spikes from becoming alarms. A heavily used window about to reset can remain at Watch with “Close at reset”. A hard measured cap always wins.

**Confirmation.** Require consecutive qualifying observations from the same cycle spanning at least 5 min, with no adjacent gap above 30 min. Keep the first candidate timestamp through intermediate candidates. For imminent cases with `u >= 95`, strong evidence and `tau <= 10 min`, shorten the span to 2 min if both observations qualify for that exception. Any candidate interrupted by an expired prediction, a failure or a non-candidate starts over. A first observation can show “May fill around 01:06 · checking” immediately. No forecast-only alarm from one burst. For a 5 min polling floor a 3 min warning may remain provisional. Do not defeat throttling to force confirmation.

**Recovery.** Clear red immediately on hard invalidation, changed cycle, lost confidence or a central estimate that fits. After a confirmed warning, keep Watch until two consecutive current non-candidates at least 5 min apart, then follow the table. If the second non-candidate never arrives, ordinary expiry still applies. Never keep displaying an obsolete crossing to avoid flicker. Reconfirm after an interruption. Persist confirmation state by cycle on Mac. Consumers may expire it, never advance it by viewing a screen.

**Ranking.** Rank distinct independent limits by score descending. Within likely, earliest ETA wins, then greater measured usage. Within reached, longer known wait for reset wins. Within Watch, earlier crossings precede no crossing. Otherwise use higher measured usage, then sooner known reset, then stable device/instance/limit ID. Unknown dates sort last for each date comparison. Rank before truncating. Count reached + likely for the iOS badge. Show Watch, missing, stale and provider-only failures separately. A measured Watch without a forecast stays Watch with a reason, counted once. An all-clear requires every applicable limit to be current and within estimate. Exclude balance, unlimited, mirrors and purely explanatory breakdowns.

### 4.6 Worked replays

These synthetic readings reproduce the two described times. The real observations behind those times are unavailable.

| Quantity | Cursor / Grok Bot | Claude Code / Session |
|---|---|---|
| Measurement and reset | Sat 06:23 to Wed 22:57, 112h34 remaining | 01:03 to 01:39, 36 min remaining |
| Window and used | 168h, 31% after 55h26 | 5h, 97% after 4h24 |
| Even marker and delta | 33.0%, −2.0 pts, near even | 88%, +9 pts |
| Baseline | 0.5592 pts/h, 93.95% at reset | 22.045 pts/h, 110.23% demand |
| Last full hour | 25.0346% to 31%, +5.9654 pts/h | 11.7% to 97%, +85.3 pts/h |
| Blend with qualified samples, weight 0.60 | First hour 3.803 pts/h, then 0.5592. **97.19%** at reset. | Next 36 min at 60.0 pts/h, **3 min** to full. |
| Decision | Recent alone would use the remaining 69 points in 11h34, at **17:57**, 101 hours early. Low confidence, score 0. | **01:06**, 33 min early. Strong, score 3 given a qualifying reading at 00:58 too. |

For a reproducible fixture, sample every five minutes with linear rises across the stated last hour. For the session also include the 00:03 reading and ensure the 00:58 observation independently qualifies using its available 55 min history. At 00:58 usage is about 89.89%. The baseline already projects an early fill and the recent rise supports it. A fresh-only replay starting at 01:03 must yield Watch first. The same 31% Grok reading following one jump instead of sustained rises uses the 93.95% baseline, with the jump explained separately.

### 4.7 Units and difficult cases

| Input | Treatment |
|---|---|
| Capped dollars or credits | For positive cap `C` and amount `A`, use `u = 100 * A / C`. Preserve native amounts and currency using `Decimal` or integer minor units at the mapping boundary. Project native demand as `C * P / 100`. A $12 of $20 cap halfway through a known cycle has a 60% reading and baseline demand of $24. Prefer “Budget may be reached” over a service outage claim. |
| Cap change, refund, top-up, unit change | Split series, invalidate confirmation, reseed growth baseline and withhold a false start-based rate until a new origin is established. Do not convert approximate credit/USD hints into spend evidence. |
| No cap, prepaid balance, explicit unlimited, disabled or zero cap | Display native spend to date, credits left, “Unlimited” or “Disabled” only with evidence for that state. Unknown or invalid cap gets “Cap unavailable”. No synthetic ratio, tick, time-to-full or rank. Paid uncapped growth can still notify. |
| Multiple overlapping limits | Calculate each reset independently. Never add session, weekly and model percentages. List scope beside the binding constraint. Coalesce a known mirror once by semantic relationship. Never deduplicate merely because reset or percentage happens to match. |
| Sparse updates or sleep | A gap over 30 min breaks the recent series. Retain the valid baseline. Use the newest contiguous suffix. Reevaluate freshness on wake. Do not interpolate across sleep. |
| Unknown times or timezone changes | Use exact provider seconds before kind-based estimates. Retain source calendar and zone for billing boundaries, including short months and DST. Convert instants only for display. No start means no pace, no end means no “by reset”. |
| Provider rounding, tiny elapsed, just reset | Base decisions on raw values. Handle integer plateaus and one-point corrections without inventing demand. A measured 100% is immediate even during warm-up. Never combine observations from either side of reset. |

## 5. Swift architecture and compatibility

### 5.1 Replace view-time decisions with an assessment per observation

**Before** — abridged flow from Core `Models.swift`, `UsagePace.swift`, UI `ProviderViews.swift` and Mac `AppModel.swift`. The same limit can be evaluated during layout, drawing and summary construction with different clocks.

```swift
// Existing public shapes, abbreviated
struct UsageSample {
    var at: Date
    var percent: Double
}
struct UsageWindow {
    var id: String
    var usedPercent: Double
    var resetsAt: Date?
    var prominent: Bool
    var windowSeconds: TimeInterval?
}

// Inside the view's timeline
let pace = window.pace(now: now)
let projection = forecast(now)
let risk = UsageForecast.Risk(usedPercent: window.usedPercent, forecast: projection)
let tint = riskTintPercent(risk)
```

**After** — illustrative Swift interfaces. Keep the existing transport DTOs and CLI while adding a normalized layer in QuotaCore. The sketches omit access modifiers, initializers and implementation details for brevity.

```swift
struct LimitID: Hashable, Codable, Sendable {
    let deviceID: String
    let instanceID: String
    let sourceID: String       // namespaced window or credit ID
}

struct SeriesID: Hashable, Codable, Sendable {
    let limit: LimitID
    let accountGeneration: UUID
    let cycle: UUID            // changes on rollover or incompatible basis
}

enum Quantity: Sendable {
    case percent(Double)
    case capped(used: Decimal, cap: Decimal, unit: String)
    case uncapped(used: Decimal, unit: String)
    case balance(remaining: Decimal, unit: String)
    case unlimited
    case unavailable
}

enum Role: Sendable {
    case allowance, budget, paidMeter, inventory, breakdown
    case mirror(of: LimitID)
}

enum Origin: Sendable {
    case reported, providerContract, calendarEstimate, unknown, rolling
}

struct Reading: Sendable {
    let series: SeriesID
    let measuredAt: Date
    let staleAt: Date
    let start: Date?
    let reset: Date?
    let origin: Origin
    let quantity: Quantity
    let role: Role
    let isPaid: Bool
    let resolution: Double?
}

enum Confidence: Sendable { case low, moderate, strong }
enum Severity: Int, Sendable { case uncertain, within, watch, likely, reached }
enum PauseReason: Sendable {
    case learning, missingStart, missingReset, sparse, failed, stale
    case clockMismatch, expired, awaitingReset, incompatible, unsupported
}

struct Projection: Sendable {
    let projectedPercent: Double
    let crossing: Date?
    let validUntil: Date
}

struct Evidence: Sendable {
    let baselinePerHour: Double?
    let recentPerHour: Double?
    let span: TimeInterval
    let sampleCount: Int
    let recentWeight: Double
    let confidence: Confidence
    let estimate: Projection?
    let scenario: Projection?
}

struct Assessment: Sendable {
    let reading: Reading
    let pace: UsagePace?
    let evidence: Evidence?
    let severity: Severity?       // nil when outside active ranking
    let reason: PauseReason?
}
```

Keep **selection identity** stable across cycles. Keep **history identity** separate so a new login cannot inherit another account's rates or alert state. When a provider has collisions, assign a stable discriminator from provider scope and duration before indexing. Avoid display names as the sole key. A fallback based on order is low trust. If ambiguous after a reorder, ask for a new selection instead of attaching unrelated history. Retain the current snapshot ID for existing consumers but use device ID for cross-device joins.

```swift
protocol LimitMapping: Sendable {
    func readings(from snapshot: UsageSnapshot,
                  context: MeasurementContext) -> [Reading]
}

protocol RateEstimating: Sendable {
    func evidence(for reading: Reading,
                  history: [UsageSample], policy: ForecastPolicy) -> Evidence?
}

protocol HistoryRepository: Sendable {
    func load() async throws -> HistoryState
    func save(_ state: HistoryState, revision: Int) async throws
}

struct AssessmentEngine: Sendable {
    let rates: any RateEstimating
    let policy: ForecastPolicy

    // Only ingest may advance confirmation. The caller commits nextState once.
    func ingest(_ input: MeasurementBatch, previous: HistoryState) -> IngestResult {
        // Normalize, deduplicate, update rates, apply risk policy, return a frame.
        // Pure evaluation with input.measuredAt and input.evaluatedAt.
        // Implementation omitted.
    }

    // Reading time advances only when a new observation is accepted.
    func display(_ frame: AssessmentFrame, at now: Date) -> DisplayFrame {
        // Expire evidence, then derive ranks and counts. No history writes.
    }
}
```

The two methods above are pseudocode signatures with outline bodies. `MeasurementContext` supplies device, login generation, effective cadence, source health, calendar and policy version. `MeasurementBatch` carries individual measurement times. `HistoryState` includes bounded samples, last accepted timestamps and confirmation state. `IngestResult` contains that next state and an immutable `AssessmentFrame` keyed by limit. `DisplayFrame` adds effective state, summary, disclosure choices and a preferred main ID via a separate layout pass. Neither engine knows SwiftUI colours or localized text.

### 5.2 Responsibility map

| Location, proposed unless already present | Responsibility |
|---|---|
| Core `Models.swift`, provider fetchers, new `Limits/LimitMapping.swift` | Preserve raw provider fields, add optional facts for true duration origin, disposition, grouped cap identity, paid classification and partial-source health. Normalize windows and credits including Claude web mapping. Keep `prominent` as a layout hint. Explicit alert eligibility and relationships replace visibility as business logic. |
| Core `Limits/MeasurementPolicy.swift`, `UsagePace.swift`, new `Limits/RateEstimator.swift`, `Projection.swift`, `RiskPolicy.swift` | Pure freshness, arithmetic and state transitions. Inject Date, calendar, policy parameters and previous state. Keep old entry points as compatibility adapters during rollout. Avoid changing CLI `UsageLevel` behaviour as a side effect. |
| Core `Limits/HistoryStore.swift`, existing `UsageHistoryWriter` | One serialized writer per host. Use atomic revisioned saves off the main actor. Persist only bounded local samples and minimal state. Surface a safe “History unavailable” diagnostic on failure. Continue with memory-only estimates. |
| Core `Limits/AssessmentFrame.swift`, `LimitSelection.swift`, `QuotaAlerts.swift` | Return deterministic ranking, summary, stable main choice and compact overflow from a single frame. Separate event generation from OS notification submission. No “now” read inside a comparator. |
| Core `Sync/SyncPayload.swift`, `ProviderSyncStatus.swift`, `SharedStore.swift`, `WidgetContentState.swift` | Add optional, matched evidence and expiry. Preserve version gates, privacy summary, read-failure reasons and clear-on-confirmed-empty. Build widget entries from the host's effective frame. |
| UI `LimitPresentation.swift`, `LimitCard.swift`, `EstimateDetail.swift`, `RiskSummaryCard.swift`, `MeasurementStatusView.swift`, `Glass.swift` and theme files | Share localized short/full/spoken variants, formatting and semantic palettes. One card takes presentation values and actions. Views cannot call a forecaster. Keep `ProviderRow` as a transitional wrapper. Render widget-specific density with the same semantic inputs. |
| Mac `AppModel.swift`, new `MeasurementCoordinator.swift`, `MenuBarSelection.swift` and `PanelPreferences.swift` | Keep main-actor orchestration and user actions. Extract measurement acceptance, selection and settings bindings. Retain existing refresh, onboarding, lock, updater and notification boundaries. |
| iOS `DeviceStore.swift`, `ContentView.swift`, Widgets `Provider.swift` | Consume a frame at active scene or timeline time. Keep the iOS minute task instead of wrapping navigation in a ticking view. Use a single Mac display clock for panel and status refresh, recalculating expiry on wake and open. |

**Ingestion order matters.** Keep `UsageService` timeouts, in-flight reuse, login epochs and Claude organization deduplication. Stamp at acquisition. On streaming completion accept a new observation once, reject late generations and handle errors even when the last good timestamp is unchanged. For optional failures invalidate only the relevant sublimit. Preserve the existing hold on duplicate web rows. Build snapshot + evidence + status as one immutable revision before publishing to UI, App Group and the existing queued CloudKit path. Batch completion reconciles removals and delivery once. A repeated cached success cannot clear a later failure or increment confidence. Revalidate generation after every suspension. No database or Keychain work in SwiftUI body evaluation.

A display refresh maps `frame + now + local preferences` to presentation. A single frame serves bar, dashboard, summary, badge and alert decision. On iOS keep a separate display cache per publishing Mac. On widgets do only expiry and selection in the extension. Write host-local display preferences and route mappings alongside the App Group frame, excluded from the cloud payload. Refresh this handoff on a pick change as well as a measurement change. Progress indicators can change while the most recent coherent frame stays visible.

### 5.3 Sync, storage and rollout compatibility

Core `Sync/SyncPayload.swift:3–48` replaces a whole device payload and distinguishes transfer time. `Sync/CloudSync.swift:82–97` skips newer schema versions. Prefer an **additive optional field on version 1** for this backward-compatible data. Leave existing DTO fields and enum raw values intact. Version the new section independently.

```swift
// Optional addition to DevicePayload
var limitEvidence: EvidenceEnvelope?

struct EvidenceEnvelope: Codable, Sendable {
    var format: Int
    var policyVersion: Int
    var entries: [EvidenceEntry]
}

// Illustrative fields. Use an explicit tolerant decoder for optional sections.
struct EvidenceEntry: Codable, Sendable {
    var instanceID: String
    var sourceID: String
    var measuredAt: Date
    var reset: Date?
    var usedPercent: Double?
    var staleAt: Date
    var validUntil: Date?
    var start: Date?
    var roleCode: String
    var basisCode: String
    var confidenceCode: String?
    var sampleCount: Int
    var recentSeconds: Int
    var baselineRate: Double?
    var recentRate: Double?
    var weight: Double
    var confirmedAt: Date?
    var stateCode: String
}
```

- Derive the two projections deterministically from the matched policy and numeric fields. Add the cycle discriminator, scope health, unit/cap fingerprint, provenance and any held Watch reason required for exact replay. Match device envelope, instance, limit, normalized timestamp, reset, amount, unit and cap before using evidence. Use the same timestamp precision as the current ISO-8601 encoder on both sides. Reject expired, nonfinite, inconsistent, unknown-version or mismatched evidence without discarding the base snapshot. Make decoding failure local to the optional section or entry.
- **New reader, old Mac** uses measured values and reliable window-only estimates marked “Local estimate”. No predictive red or forecast notifications from legacy evidence. Preserve the phone's existing local history for inspection. **Old reader, new Mac** ignores the extension and retains legacy behaviour, so exact parity needs updated clients. Never require old clients to decode new cases of existing enums. Keep the old widget kinds, shared file location and Gemini raw value.
- Keep optional sync off when the user has disabled it. Send no sample arrays or new personal identifiers. Explain that derived recent activity rates and estimates would join the existing metadata described by `SyncPrivacy.summary`, including project paths. Update the disclosure before enabling this addition. Respect a decision to keep rate evidence local by offering the legacy fallback. Cap optional evidence at a proposed 32 KiB encoded per payload, prioritize active risks, and omit overflow evidence with an explicit local fallback. Do not truncate base readings.
- Keep main choices, density, summary position and snoozes local. Migrate iOS `primaryWindowIDs` to device-scoped preferences on first use of a matching device. Preserve the old value as a fallback until the user overrides it. On Mac retain existing keys and add typed keys for cap pins and Follow main. Migrate ambiguous first-credit pins to a concrete match only when unambiguous. Preserve `menuBarExcluded`, the four-slot cap, theme migration and hidden badge behaviour.
- Use a separate revisioned history file for richer series. Import old local points only for unambiguous time-bounded windows with a known matching account. Otherwise warm up anew. Do not import confirmation from unversioned points. Retain the old store through the rollback window. Preserve existing warned keys and paid baselines where identity is clear. Seed ambiguous migrations silently. Keep the sync removal queue and disabled-provider filtering intact.

## 6. Delivery plan

Each row is a proposed independently reviewable PR. File roots follow §2. New test files belong in `Tests/QuotaCoreTests/` unless identified as host or visual checks. These are **future tests**. No implementation or validation run is part of this proposal.

| Phase / PR | Scope and principal files | Main risk | Tests to add or extend |
|---|---|---|---|
| A1 · Characterize | Capture current and intended outcomes side by side in `PaceForecastTests.swift`, `RiskSummaryTests.swift`, new `AssessmentFixtures.swift`. Use fixed clocks and synthetic readings. | Turning an old colour rule into a permanent requirement. | Document current short-rise, flat, stale-100, equality, tooltip span and both §4.6 timelines. Label new expectations separately. |
| A2 · Classify data | Core `Models.swift`, `Limits/LimitMapping.swift`, Claude, Codex, Cursor and Antigravity fetchers. Add optional semantics and partial availability only. | Misclassifying included money or unsupported responses. | Extend `MappingTests.swift` and `QuotaRegressionTests.swift` for pooled Cursor, failed bot, Claude models, paid and balance lines, unlimited, ambiguous durations and invalid buckets. |
| A3 · Align clocks | Core `UsageService.swift`, `Sync/ProviderSyncStatus.swift`, `Limits/MeasurementPolicy.swift`, Mac `AppModel.swift`. Freeze effective interval and distinguish replay from acquisition. | Old results overwriting a new login or changing adaptive refresh behaviour. | Extend `LifecycleTests.swift` and `SyncRegressionTests.swift` for cached Claude, failed recent snapshot, provider floor, 2/30 min adaptive schedules, skew, wake and refresh races. |
| B1 · History | Core `UsagePace.swift`, `Limits/HistoryStore.swift`, Mac `MeasurementCoordinator.swift`, iOS `DeviceStore.swift`. Add revisioned sample acceptance behind a local flag. | Mixing cycles, double recording, save races. | Extend `IOSParityTests.swift` with duplicate timestamps, two Macs, rollover, file migration, stale writer, missing file, correction, cap change and pruning. |
| B2 · Estimate | Core `Limits/RateEstimator.swift`, `Projection.swift`, `UsagePace.swift`. Run candidate policy in memory alongside the existing one. | Overreacting to short spikes or reacting too slowly. | New `RateEstimatorTests.swift` for §4.6, sparse and flat series, exact reset, zero rate, unknown dates, cap dollars, DST and finite-output invariants. |
| B3 · Decide | Core `Limits/RiskPolicy.swift`, `AssessmentFrame.swift`, `LimitSelection.swift`. Produce ranked state independently of view density. | Flicker, hiding model caps, counting mirrors twice. | Extend `RiskSummaryTests.swift` for persistence, expiry, imminent exception, deterministic ties, missing main recovery, watch counts, mirrors, top/bottom/hidden and truncation. |
| B4 · Transport | Core `Sync/SyncPayload.swift`, `SharedStore.swift`, Mac publisher and iOS reader. Introduce optional evidence and updated disclosure behind a switch. | Older installs losing whole records, excess payload or unexpected sharing. | Golden old/new encode/decode, malformed optional entry, size cap, unsupported version, replay parity, stale transfer, disabled sync, removal retries and empty success. |
| C1 · Shared presentation | UI `LimitPresentation.swift`, `LimitCard.swift`, `EstimateDetail.swift`, `Glass.swift`, theme and status views. Stage alongside old wrappers. | Warning contrast or localized text clipping. | Add formatting and palette fixtures, manual light/dark, glass, high contrast, long names, reduced motion, accessibility labels and Dynamic Type matrix. |
| C2 · Popover and dashboard | Mac `MenuPanel.swift`, `ProviderDashboardView.swift` and UI `ProviderViews.swift`, `CostCharts.swift`. Wire all four panel states, jump and limit detail. | Intrinsic sizing collapse, scroll jumps, account cost attribution. | Host checks at 360/392 pt, small screen, mouse scrollbar, six instances, keyboard-only operation, focus restoration, removed account and report-zone midnight. |
| C3 · Controls | Mac `SettingsView.swift`, `AppModel.swift`, `QuotaVadisApp.swift`, `MenuBarBarImage.swift`, new preference and selection files. | Silent change to existing pinned sources. | Settings migration, four slots, vendor marks, stale/disabled fixed selections, exclusions, cap order, Follow main and live preview versus rendered label. |
| D1 · Companion | iOS `DeviceStore.swift`, `ContentView.swift`, `ProviderCard.swift`, `ProviderDetailView.swift`, `LargeWindow.swift`. Adopt the same assessment and navigation. | Navigation resets, launch render loop, wrong device alerts. | Extend `IOSParityTests.swift`, `ReservedEdgeInsetsTests.swift`. Check scene resume, minute boundary, split view, device switch, background completion, failed versus confirmed-empty reads and VoiceOver. |
| D2 · Widgets | Core `Sync/WidgetContentState.swift`, Widgets `Provider.swift`, `Views.swift`, `PaceWidget.swift`, `FixedAndSwitcher.swift` plus host route handlers. | Stale ETA, blank tile, wrong account or removed widget kind. | Extend `WidgetHandoffTests.swift` for entry dates, missing/malformed file, credits-only, route expiry, multiple accounts, binding model priority, all supported sizes and tinted rendering. |
| D3 · Events | Core `QuotaAlerts.swift`, Mac `NotificationCoordinator.swift` and `AppModel.swift`, iOS `DeviceStore.swift` and settings. Enable forecast category only by explicit opt-in. | Repeated, stale or false paid alerts. | New `QuotaAlertPolicyTests.swift` for one event per threshold/cycle, coalescing, snooze across restart, reset confirmation, paid-only delta, off/denied, device switch and repeat payloads. |
| E1 · Release gate | Host feature switches, Core compatibility adapters, `README.md` and release notes. Switch the assessment and presentation together after review. | Mixed versions or a rollback losing preferences. | Replay the acceptance set below, old-reader rollback, update with installed widgets, privacy review and host accessibility walkthrough. Keep the CLI output contract unchanged. |

### How to decide whether to ship

1. **Comprehension.** Show the Grok and Session cards without help text to five people. Ask “What was measured?”, “What has to continue for 17:57 to be true?” and “Which needs action now?” Target at least four correct unprompted explanations out of five for each task. If the scenario is repeatedly read as a deadline, move the time to the explanation and retain a visible “Recent burst” cue.
2. **Forecast replay.** Use synthetic traces first, then only locally volunteered histories. Compare current recent-only, baseline-only and proposed policies at identical measurement times. Separate sessions, multi-day plans, capped amounts and sampling cadence. Track false predicted crossings per completed cycle, missed observed crossings, time from first confirmed warning to first measured full, watch/likely transitions, estimate coverage and end-percentage error on cycles that finish below the cap. Treat gaps spanning reset as unknown outcomes. Do not score a lack of measurements as success.
3. **Proposed gates.** Zero red predictions or alerts on isolated-burst, stale, mirrored-plan and duplicate-transfer fixtures. Both §4.6 results must match to a minute and 0.1 point. With matched evidence all surfaces must agree on eligibility, risk and reset. For observed replays require fewer false alarms than today's policy without more missed short-session crossings. If data are too sparse to judge, keep predictive notifications disabled in release and retain measured alerts.
4. **Regression and rollback.** Verify every theme and family, keyboard navigation, partial failure, account invalidation, confirmed-empty cache clear and sync removal. Keep independent switches for evidence publication and prediction delivery. Roll back to a matched renderer and estimator pair, preserve typed picks and original DTOs, and fall back to dated measurements when evidence is incompatible. Do not revert the paid-versus-included correction.

## 7. Open questions for Václav

Each has a proposed default so work can proceed.

1. **How visible should a speculative time be?** Start with the conditional time inline only on material disagreement. Move it into detail if comprehension testing still shows confusion.
2. **How much density should the Mac favour?** Start at 392 pt with full cards and an optional compact list. Validate against the present 360 pt width on the smallest supported desktop.
3. **Should a paid budget compete with a service limit?** Include true capped budgets once in Most at risk, clearly labelled “Budget”. Keep balances, included mirrors and uncapped paid meters out.
4. **How should devices share evidence?** Recommend compact derived rates under the explained sync choice, no raw history, and local main-bar picks per Mac. A more restrictive option is local-only evidence with reduced companion forecasts.
5. **How should the status item choose its number?** Keep Highest usage for continuity and offer Most at risk and Follow main. Never change an existing user's source automatically.
6. **Which interruptions are worth enabling?** Keep existing measured choices, make prediction alerts opt-in, and use the proposed two-hour horizon until replay shows whether earlier warnings are useful.
7. **What is the acceptable cost of missing a sudden burst?** Start with immediate measured headroom warnings and confirmation for predictive red. Tune against missed five-hour session crossings separately from weekly false alarms.

The strongest acceptance test is a single glance at Cursor. A person should be able to say **“I've used 31% of this limit. I'm close to even for the week. If I keep working as fast as I did this hour, I could run out today.”** The warning treatment should tell them whether QV has enough evidence to interrupt them.

## Decisions (defaults taken 2026-12-12)

Václav approved the full plan on 2026-12-12 and asked to go with the proposal. For each open question in §7 the proposed default is taken:

1. **Speculative time:** shown inline only when the recent-rate projection materially disagrees with the estimate; otherwise it lives in the limit detail. Revisit after the comprehension test.
2. **Mac density:** popover widens to 392 pt with full cards, plus an optional compact list. Validate against 360 pt on the smallest supported desktop.
3. **Paid budgets:** true capped budgets appear once in Most at risk, labelled "Budget". Balances, included mirrors and uncapped paid meters stay out.
4. **Device evidence sharing:** compact derived rates travel under the existing, explained sync choice. No raw history. Main-bar picks stay local per Mac. Local-only evidence remains the fallback when the user keeps rate evidence local.
5. **Status item number:** keep Highest usage as default, offer Most at risk and Follow main. Never change an existing user's source automatically.
6. **Interruptions:** existing measured notifications stay as they are; prediction alerts are opt-in with a two-hour horizon until replay data says otherwise.
7. **Missing a sudden burst:** immediate measured headroom warnings, predictive red only after confirmation. Tune five-hour session misses separately from weekly false alarms.
