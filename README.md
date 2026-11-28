# NotchUsage

Click the notch on a MacBook and a panel drops down showing how much usage is
left on each AI subscription you're signed in to on that Mac: Claude Code seats,
Codex, Cursor, Devin, Nous Portal, Antigravity and Krea.

<p>
  <img src="docs/screenshot-expanded.png" alt="NotchUsage panel with every provider open" width="420">
  <img src="docs/screenshot-collapsed.png" alt="NotchUsage panel with the Claude accounts collapsed into one row" width="420">
</p>

## Features

- Each limit window (5-hour, day, week, month) gets its own bar, its own
  "% left" and its reset time. A tick on the bar marks how much of the window's
  time is left, and the bar turns amber with a "fast" tag when you're using it
  faster than that.
- The row headline names the window it comes from, for example "week 30% left".
  Where the provider marks which limit is currently binding, that one is used;
  otherwise it's the window with the least left.
- Claude's per-model weekly limits show up as their own windows when the
  endpoint reports them.
- A provider with several accounts can collapse into one summary row showing the
  best account, how many are low and how many couldn't be read.
  Single-account providers can be shown on one line (right-click a row).
- Press and hold a row to drag it into a new position. Holding a provider's
  header or its collapsed row moves the whole provider.
- Plan renewal dates come from the provider where it reports one (Cursor, Devin,
  Nous Portal, and Codex when its stored date is current). For the others you
  can enter a date and choose monthly, yearly or once. A tag appears in the
  week before a renewal.
- An account that can't be read keeps its last reading, marked "stale", with
  the reason and what to do about it.

## Requirements

- macOS 15 or later
- A Mac with a notch. On other displays the panel opens from a menu bar icon
  instead.
- At least one of the supported tools signed in on the Mac

## Build and install

```sh
swift build          # build
swift test           # run the tests
scripts/install.sh   # build and install ~/Applications/NotchUsage.app
```

Open the app once from `~/Applications`. "Launch at login" is a switch in the
panel's Settings and starts off.

There's no prebuilt download yet: the app is ad-hoc signed and not notarized,
so it's built from source.

## What NotchUsage reads and calls

Each provider has a reader in `Sources/NotchUsage/Providers/`. A reader takes
the login the tool itself stored on the Mac and calls that tool's own service.

NotchUsage never refreshes another app's login. Several of these tools rotate
their refresh tokens, so a refresh from a second app can sign you out of the
first. A stored access token is used as it is. When it has expired, either the
tool's own code refreshes it (Hermes, for Nous Portal) or the row says to open
the tool again.

| Provider | What it reads on the Mac | What it calls |
|---|---|---|
| Claude (one account per `~/.claude*` config folder) | The Keychain item Claude Code wrote, read with `/usr/bin/security`; the account email from `.claude.json` | `api.anthropic.com/api/oauth/usage` |
| Codex | `~/.codex/auth.json` to detect a login; usage comes from the `codex app-server` process, which refreshes its own token | nothing beyond the local process |
| Cursor | `cursorAuth/accessToken` in Cursor's `state.vscdb`, opened read-only | `cursor.com/api/usage-summary` |
| Devin | `~/.local/share/devin/credentials.toml` | `SeatManagementService/GetUserStatus` |
| Nous Portal | `providers.nous` in `~/.hermes/auth.json`; an expired token is refreshed by running Hermes's own code | `portal.nousresearch.com/api/oauth/account` |
| Antigravity | the `agy` command | nothing beyond `agy -p /quota` |
| Krea | NotchUsage's own Keychain item `NotchUsage.krea`, created when you sign in to Krea from Settings | Krea's MCP server, `api.krea.ai/mcp` (`get_balance` tool), and Krea's OAuth endpoints |

None of these endpoints is a documented public usage API, so any of them can
change without notice. When a read fails, the row keeps its last good reading
and shows the error.

Krea is signed in through its standard OAuth flow, with NotchUsage as its own
client. The compute units shown belong to the workspace you pick on Krea's
consent screen.

## Accounts

The first launch looks for signed-in tools and adds the accounts it finds. The
gear in the panel header opens Settings, where you can rename, hide, reorder or
delete accounts, set renewal dates, and add accounts:

- A new Claude account: enter a name, and NotchUsage creates a config folder and
  opens Terminal on `claude auth login` for it. You can also pick a folder that's
  already signed in.
- Krea: opens Krea's sign-in page in your browser.
- Any other provider: sign in to the tool, then use "Scan for accounts".

Deleting an account removes it from NotchUsage only. The tool's own files and
Keychain items are left alone, and a later scan won't add it back. The one
exception is Krea, where deleting the account also deletes NotchUsage's own Krea
Keychain item.

Accounts are stored in `~/Library/Application Support/NotchUsage/accounts.json`,
and the last good readings in `readings.json` next to it.

## Privacy

NotchUsage has no telemetry or analytics and calls only the services listed
above. Tokens, cookies and keys are held in memory for the request and are never
logged, written to disk or shown, apart from the Krea tokens in NotchUsage's own
Keychain item.

## Debugging

| Flag | What it does |
|---|---|
| `--open` | open the panel at launch |
| `--dump-geometry` | print the window and panel shape positions as JSON, then quit |
| `--render=<dir>` | draw the panel offscreen to PNG files |
| `--render-settings` | also draw the Settings page |
| `--data-dir=<dir>` | load `accounts.json` and `readings.json` from a folder and read nothing live |
| `--now=<epoch>` | use a fixed clock for every relative time |

The other flags and the self-tests are listed in `AGENTS.md`.

## License

MIT. See `LICENSE`.
