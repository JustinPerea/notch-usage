# NotchUsage

A macOS notch app: click the notch, a panel drops down showing how much usage is
left on every AI subscription (Claude seats, Codex, Cursor, Devin, Nous Portal,
Antigravity pools).

## Commands

- Build the SwiftPM executable: `swift build`
- Run tests: `swift test`
- Build the app bundle: `scripts/build-app.sh` → `build/NotchUsage.app`
  (runs `scripts/check-no-personal-data.sh` first — this repo is public)
- Install: `scripts/install.sh` → `~/Applications/NotchUsage.app`
- Launch with the panel open: `open ~/Applications/NotchUsage.app --args --open`
- Clicks-vs-reorder regression: `NotchUsage.app/Contents/MacOS/NotchUsage
  --selftest-clicks --data-dir=<fixture> --ui-state=<json>` expands the panel on
  frozen data and runs click cases (summary expand, header collapse, details
  toggle, one-line restore) plus a hold-to-reorder drag, printing JSON pass/fail
  per case and exiting non-zero on failure. Clicks go through the same guarded
  actions the Buttons run: synthesized NSEvents reach AppKit (an outside-shape
  click does collapse the panel) but SwiftUI's press tracking never fires a
  Button from them, which is also why --selftest-back's "main" reads only the
  collapse side effect.
- Settings back-button e2e: `NotchUsage.app/Contents/MacOS/NotchUsage
  `--selftest-back` expands, opens
  Settings, posts two clicks at the back
  button's measured position through the event queue, and prints
  `{"afterClick":"main",...}` per click plus a final `{"page":"main",...}`.
  Clicks posted while the page is still sliding miss the moving button — the
  in-flight frame sits outside the visible shape, where a click is a
  click-outside collapse — so the test waits for the spring to settle.

## Architecture

```
accounts.json + readings.json        (~/Library/Application Support/NotchUsage/)
        ^ save/load        ^ last good reading per account
        |                  |
  AccountsStore      Provider.read(account)   Sources/NotchUsage/Providers/*.swift
        |                  | one file per provider; detect() finds installs,
        v                  v read() calls the provider's own endpoint
   Store (Swift concurrency, per-read timeout) -> UsageRow -> PanelView
```

Accounts are managed in the panel's Settings page (gear in the header): rename,
hide, reorder, delete (deleting puts the detection key on a `dismissed` list so
a scan never re-adds it; provider files/Keychain are never touched), "Scan for
accounts", "Add account" — including a Claude flow that opens Terminal on
`claude auth login` for a new `~/.claude-<slug>` dir and polls the Keychain item.

Refresh triggers: launch if the newest reading is >5 min old, every 10 min, on
panel open if >3 min, and the refresh button. Claude accounts are capped at one
read per 5 min each — that endpoint allows ~1 req/min per login and other tools
poll it too. A failed read keeps the last good value with its error.

## Hard rules

- Never refresh, rewrite or delete another app's credentials. Some providers
  rotate refresh tokens; a foreign refresh signs the user out.
- Never log or persist tokens/cookies. Emails only as UI labels.
- Network calls go only to each provider's own endpoint. No telemetry.
- Claude Keychain items are read via `/usr/bin/security find-generic-password`
  (Claude Code's own tool — its ACL allows it). Never SecItemCopyMatching on
  another app's item; it prompts.
- A 429 keeps the last reading, marked stale; never retry in a loop.

## Structure

- `Sources/NotchUsage/main.swift` — NSApplication entry, accessory policy
- `Sources/NotchUsage/AppDelegate.swift` — notch detection, the always-on-top
  NSPanel, expand/collapse, event monitors, status-item fallback
- `Sources/NotchUsage/PanelView.swift` — main page: header, springs, rows/bars
- `Sources/NotchUsage/SettingsView.swift` — settings page: accounts, add-account,
  Claude sign-in form, launch-at-login, quit
- `Sources/NotchUsage/Store.swift` — accounts/records state + refresh machinery
- `Sources/NotchUsage/Accounts.swift` — on-disk models + AccountsStore
- `Sources/NotchUsage/Providers/` — Provider protocol, shared subprocess/HTTP/
  Keychain helpers, one reader per provider
- `Tests/` — parse fixtures, detection, account-store and geometry tests

## Pitfalls (measured, don't re-learn the hard way)

- **NSHostingView resizes its window.** Default `sizingOptions` shrank the panel
  to the content's 185 pt fitting width, which is why the collapsed pill sat left
  of the notch. Always `host.sizingOptions = []` and set the frame explicitly
  after `orderFrontRegardless()`.
- **`constrainFrameRect(_:to:)` pushes the window below the menu bar** (Y went to
  33). Override it to return `frameRect` unchanged or the panel can't sit flush
  under the notch.
- **In-tree height measurement is polluted.** A GeometryReader inside the
  animated frame reports the *resolved* size: the collapsed 185×32 proposal
  squeezes the rows section to 0 and the content reports ~200 instead of ~770.
  `measuredContentHeight` and `rowsNatural` come from an offscreen
  `NSHostingView.fittingSize` pass (`remeasureContent`), re-run on `store.$rows`.
- **`Spacer()` has a nonzero minimum** (~8 pt); under a 720 pt cap it pushed the
  column past the window and the shape drifted 4 pt above the notch. Use
  `Spacer(minLength: 0)`.
- **The Settings page slides in from +420 pt**, outside the visible 420 pt
  shape, and it is clipped until it arrives. The original back control was an
  ~8×11 pt glyph-only `Button(.plain)`: real clicks during the slide hit the
  moving glyph (or the transparent strip outside the shape, which the local
  monitor reads as click-outside → collapse). The back control is now the whole
  leading header area (≥28 pt, `.contentShape(Rectangle())`), and Esc backs out
  of Settings.
- **Verify placement with `--dump-geometry`**, not screenshots: it prints the
  window frame plus the black shape's collapsed/expanded rects from a live
  GeometryReader. (This host also lacks Screen Recording permission, so
  `screencapture` can't see the notch anyway — `--render=<dir>` draws the views
  offscreen instead.) Other debug/render flags: `--data-dir=<dir>` freezes on a
  snapshot, `--now=<epoch>` freezes the clock, `--render-settings` adds a
  settings.png, `--render-states=<dir>` draws interaction-state frames,
  `--render-drag=<dir>` draws a mid-reorder frame, `--krea-probe` runs Krea
  discovery + dynamic registration live and prints the authorize URL, and
  `--ui-state=<json>` sets collapse state for renders
  ({"collapsedProviders": [...], "oneLineProviders": [...],
  "oneLineAccounts": [uuid]}).
