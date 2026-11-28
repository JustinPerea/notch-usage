# Implementation notes

## Decisions

- **One fixed-size transparent panel, content animates.** The NSPanel is always
  ~560x720 anchored to the top-center of the notched screen, transparent and
  borderless, level `.statusBar`, collectionBehavior `canJoinAllSpaces +
  stationary + fullScreenAuxiliary + ignoresCycle` (keeps it out of Cmd-Tab).
  Collapsed it sets `ignoresMouseEvents = true` so menu-bar items under it still
  work; clicks on the notch are then caught by a *global* mouse-down monitor,
  which also handles click-outside-to-collapse when expanded. Local monitors
  cover our own events (global monitors never deliver them) and Esc.
- **Collapsed look:** the SwiftUI root shrinks a black `UnevenRoundedRectangle`
  to exactly the notch rect (from `auxiliaryTopLeftArea`/`auxiliaryTopRightArea`
  + `safeAreaInsets.top`), bottom radius ~28% of its height. Hover scales 1.04
  from a global mouseMoved monitor. Expand grows the same shape to 420 pt wide
  with 20 pt bottom radius, top corners flush.
- **Springs only:** expand `.spring(response: 0.42, dampingFraction: 0.78)`,
  collapse `.spring(response: 0.32, dampingFraction: 0.9)`, rows stagger 0.025 s
  (y -6 + opacity). Reduce Motion swaps to a 0.15 s linear fade, no travel/scale.
- **Fallback:** no `safeAreaInsets.top > 0` screen → an `NSStatusItem` with a
  gauge glyph opens the same `PanelContent` in a small panel under it.
- **Refresh** reads every account concurrently (`withTaskGroup`), each wrapped
  in its own timeout task; one pass at a time. Claude accounts have a per-
  account 5-minute re-read cap in `lastClaudeRead`.
- **Binding window** = the window with the least `left`, so the headline number
  is the one that will bite first.
- **`@preconcurrency import AppKit`** in AppDelegate: Swift 6 strict concurrency
  marks AppKit types MainActor-isolated; event-monitor closures can't hop
  (local monitors must return the event synchronously, NSEvent is non-Sendable).
- Launch-at-login uses `SMAppService.mainApp` and only reflects/registers on
  user toggle; nothing is registered at install.

## Undocumented endpoints the readers call

- **Claude** `GET api.anthropic.com/api/oauth/usage` (Bearer + `anthropic-beta:
  oauth-2025-04-20`). The token sits in the Keychain item Claude Code wrote —
  `Claude Code-credentials` for `~/.claude`, else suffixed with the first 8
  sha256 hex of the absolute dir path — read through `/usr/bin/security`, whose
  ACL on that item allows the read. Breaks if: the service name changes, the
  item's account payload loses `.claudeAiOauth.accessToken`, or 401s start being
  fixable by `claude auth status` — measured today: an account whose usage
  endpoint 401s still reports a healthy `auth status` (expires months out), so
  the reader reports "Sign-in expired: run Claude Code on this account" instead
  of trying `auth status`.
- **Codex** — no HTTP at all: `codex app-server` JSON-RPC
  (initialize/initialized/account/rateLimits/read). Codex refreshes its own
  token. Breaks if the method is renamed or `rateLimits` fields change
  (`primary`/`secondary`, `usedPercent`, `resetsAt`).
- **Cursor** `GET cursor.com/api/usage-summary` — `Cookie:
  WorkosCursorSessionToken=<userId>%3A%3A<jwt>` where the JWT is the
  `cursorAuth/accessToken` key in Cursor's `state.vscdb` and userId is the last
  `|`-segment of its `sub` claim. Breaks if: the cookie name or session format
  changes (401 → "open Cursor to refresh"), the token moves key (read returns
  none), or `individualUsage.plan.*` is renamed.
- **Devin** `POST <api_server_url>/exa.seat_management_pb.SeatManagementService/
  GetUserStatus` — Connect-RPC JSON with the same metadata envelope the Devin
  CLI sends. `weeklyQuotaResetAtUnix` arrives as a decimal *string* — the reader
  accepts string or number. Breaks if: the service/method is renamed (404), the
  API key rotates out of `credentials.toml`, or `planStatus` fields are renamed.
- **Nous Portal** `GET <portal>/api/oauth/account` — the access token in
  `~/.hermes/auth.json` is used as-is while valid. When expired, the refresh is
  delegated to Hermes itself: the `hermes` launcher's shebang/exec chain is
  followed to a python binary, which runs
  `hermes_cli.nous_account.get_nous_portal_account_info(force_fresh=True)` with
  cwd `~/.hermes/hermes-agent`. Breaks if: Hermes's launcher layout changes
  (fall back to `.venv/bin/python`), the function is renamed, or gauge ids
  change (`used_bp` is basis points, `resets_at_ms` millis).
- **Antigravity** — local only: `agy -p /quota`, tab-separated rows. Non-numeric
  left values ("disabled") become a `status` window instead of a parse error.
  Breaks if the output stops being TSV or pool names change.

## Judgment calls in this pass

- Antigravity renders as **one row per pool group** ("Antigravity: <pool>")
  rather than sub-groups inside a single row — same RowView, simpler code.
- Panel rows reorder with **up/down buttons**, not drag — drag in a borderless
  non-activating panel is flaky.
- The Settings page height is measured offscreen like the main page and the
  shape springs to whichever page is showing.
- `--render-settings=<dir>` writes `settings.png`; passing `--render-settings`
  as a bare flag after `--render=<dir>` adds it to the same dir.
- The bundle id became `com.notchusage.app` for open-sourcing (was
  developer-named before).
- Claude account addition uses a temp `.command` script opened in Terminal
  (chmod 700, deleted ~5 s after launch) rather than `open -a Terminal -e`,
  because the command text stays inspectable and CLAUDE_CONFIG_DIR quoting is
  exact.

