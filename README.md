# ClaudeMeter

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/popover-dark.png">
  <img src="docs/popover-light.png" alt="ClaudeMeter popover with four accounts" width="340">
</picture>

<img src="docs/menubar.png" alt="Menu bar label at 42 %, 86 % and 97 %" width="218">

A macOS menu bar app that shows Claude subscription usage (session and weekly limits) for
several Claude Code accounts. The same email in two organizations counts as two accounts.

The menu bar shows a gauge and the tightest limit of the account in use, for example `69%`; with
sessions on several accounts, the highest of their numbers.
It turns orange at 80 % and red at 95 %, and shows `–` when there is no data, the last probe
failed, or the numbers are more than 30 minutes old. The popover lists every account with its
session, week and per-model limits, reset times, extra usage when it is enabled, and its live
sessions.

## Install

Requires macOS 14 or later on Apple silicon.

1. Download `ClaudeMeter-<version>.zip` from
   [Releases](https://github.com/qiayuanl/claude-meter/releases) and unzip it.
2. Move `ClaudeMeter.app` to `/Applications`.
3. Open it. The app is signed ad hoc and not notarized, so macOS blocks the first open.
   Allow it in **System Settings > Privacy & Security > Open Anyway**, or run
   `xattr -dr com.apple.quarantine /Applications/ClaudeMeter.app`.

## Build from source

Requires Swift 6 (the Command Line Tools are enough).

```sh
make build     # debug build
make test      # unit tests (Swift Testing); plain `swift test` runs none with only the CLT
make app       # build/ClaudeMeter.app, signed ad hoc
make install   # copies the app to /Applications and registers it
```

`ClaudeMeter --probe-once <folder>` probes one account folder, prints the parsed result as
JSON and exits with status 1 when the probe failed. Each run is a real `/usage` request.
`ClaudeMeter --sessions` prints each live session's config folder and burn; it runs no `claude`.
`make previews` writes the images above from fictional accounts
(`ClaudeMeter --render-previews docs`).

## Accounts

Each account is a Claude Code config folder in `~/.claude-accounts/<slug>`. **Add Account…**
asks for a name, creates the folder (mode 0700) and opens Terminal with `claude auth login`
for it. To track a second organization with the same email, add another account and pick that
organization while signing in. Settings renames (double-click), reorders (drag), signs in
again and removes accounts. Removing only forgets the account; the folder stays. Settings
warns when two accounts are signed in as the same email and organization.

## Which account each session uses

Every 5 s ClaudeMeter reads `<folder>/sessions/<pid>.json` in `~/.claude`, in each account
folder and in every other folder in `~/.claude-accounts`. A sessions folder that several config
folders share by symlink is read once. A session counts while its process is alive; ClaudeMeter's
own `claude` runs do not count.

A session belongs to the `CLAUDE_CONFIG_DIR` its process started with. ClaudeMeter reads that
one variable through sysctl and keeps no other. The value must equal an account's folder exactly:
Claude Code keys its Keychain item on that string, so another spelling is a separate login and
shows under **Other sessions**. A session without the variable runs in `~/.claude`.

`~/.claude` follows `claude auth login` switches. Each refresh, and after every sign-in there,
ClaudeMeter runs `/usage` for `~/.claude` and picks the account whose limits reset at the same
times. The profile in `~/.claude.json` is only a fallback, because it can keep an old
organization after a switch. That account's own folder is not probed in the same round.

Each account lists its sessions (see below). `In use · 2` marks an account with two sessions.
Without a live session, the menu bar shows the account used last.

## Several accounts at once (`cl`)

`scripts/cl.zsh` defines `cl`, which runs `claude` on an account folder. Install it once, from the
repository folder:

```sh
ln -s "$PWD/scripts/cl.zsh" ~/.oh-my-zsh/custom/claude-accounts.zsh
```

Without oh-my-zsh, source the file from `~/.zshrc` after `compinit`.

```sh
cl work               # claude on ~/.claude-accounts/work; Tab completes the name
cl work -c            # other arguments go to claude
cl                    # the account ClaudeMeter advises for the session's model
```

The same file wraps plain `claude`. Both refuse to start a session that could delete shared
conversations (see below): when the config folder's `projects` is a link and its `settings.json`, a
`.claude/settings.json` or `.claude/settings.local.json` from the working directory up to `/`, or a
`--settings` or `--setting-sources` argument could make `cleanupPeriodDays` less than 36500 days.
ClaudeMeter's probes check the account's settings the same way.

The name is the account's folder in `~/.claude-accounts`. Hovering over an account's name in the
popover shows it, for example `Start a session: cl work`.

Without a name, `cl` opens the account that ClaudeMeter advises (see below) for the session's
model family: Fable when `--model` or the `model` setting names Fable, else Opus. ClaudeMeter
writes that account's folder to `next-account-fable` and `next-account-opus` in
`~/Library/Application Support/ClaudeMeter`. Without a usable account there is no file, and `cl`
asks for an account name.

### Which account each session should use

ClaudeMeter places sessions so that every account's room is used before its weekly reset, Fable
room goes to Fable sessions, and no 5-hour window caps. It never moves a session itself.

- **Burn.** Every 60 s it reads the lines appended to each live session's transcript and to its
  subagents' transcripts, decoding only the type, time, message id, model and token counts, and
  the organization of `session-owner` records. A reply costs a factor × its price at API list
  prices: 0.0717 pp per dollar for Opus and 0.176 for Fable, fitted on 7 days of transcripts
  against weekly usage (R² 0.92; over 20 to 60 minutes the error is about 10 to 30 %). A session's
  burn is the higher of its last 30 minutes and its last 5 hours, in pp per hour (`%/h`: percent of
  one account's week per hour).
- **Room.** Per account: weekly room; Fable room, from the Fable limit and its share of the week
  (`weekly_scoped_shares` in Claude Code's usage cache); session room; and the room the 5-hour
  windows let you use before the weekly reset.
- **Next.** For each family, the account whose room per hour to its reset exceeds the burn already
  on it by the most. Opus counts only room that Fable cannot use, so Opus goes to Fable room only
  when no other is left. An account whose session window cannot hold its burn until it closes
  loses up to 1 pp/h. `Next`, `Next Fable` or `Next Opus` tags the account.
- **Sessions.** Each line shows the burn and, within 2 hours, when its account runs out of a limit
  at the current burn: `robot-sim · Fable 3.2%/h · session cap in 25 min`. A hint follows when
  a limit runs out within 30 minutes (`Move at its next pause to …`), or when the session has been
  idle for an hour, so its prompt cache is cold, and another account gains at least 0.3 pp/h
  (`On resume, use …`). Its button copies `cd <working directory> && cl <account> --resume <id>`;
  quit the session first. Moving a warm session re-reads its whole context on the new account.
  Hints name only accounts of the organization that owns the session (the last `session-owner`
  record in its transcript, else the organization of its account): Claude Code stops a session
  resumed on an account of another organization and offers only to exit, change the login, or copy
  it to a new session.

### Shared sessions, conversations and settings

Claude Code finds other sessions (ListAgents, SendMessage) only in its own `sessions` folder and
conversations only in its own `projects` folder. `scripts/share-config.zsh` links these entries of
every account folder to `~/.claude`, in this order:

| Entry | Why |
|---|---|
| `settings.json`, `plugins` | model, effort, permissions, status line, plugins, and `cleanupPeriodDays` |
| `sessions` | sessions of all accounts find and message each other |
| `projects` | conversations and auto-memory: `cl <account> --resume <id>` finds any conversation |
| `CLAUDE.md`, `skills` | the same instructions and skills; `skills/synced` keeps one folder per organization and user |

`.claude.json` (sign-in, user MCP servers), `history.jsonl` (prompt history) and the rest stay per
account.

**`projects` needs `cleanupPeriodDays`.** Every Claude Code session deletes conversations older than
`cleanupPeriodDays` (default 30) from its `projects` folder. One session on an account folder that
shares `projects` without that setting deletes the old conversations of all accounts. The script and
Add Account therefore link `projects` only when the account's `settings.json` is the shared one and
sets `cleanupPeriodDays` to at least 36500 (100 years); the script replaces a `projects` link whose
account fails that check with an empty folder. Project settings (`.claude/settings.json` in a
repository) and organization-managed settings override yours, so keep a backup of
`~/.claude-shared`; on APFS, `cp -cRp ~/.claude-shared/ ~/.claude-snapshots/$(date +%F-%H%M)/` makes a
copy in seconds that takes almost no space and survives deletions.

**Memory writes.** Claude Code asks before a write that leads into another session's config folder,
whatever the permission rules say. Conversations therefore live outside every config folder, and
`~/.claude/settings.json` allows memory writes there:
`"permissions": {"allow": ["Edit(~/.claude-shared/projects/*/memory/**)"]}`. Move them there before
running the script, so each account's link names the real folder:

```sh
mkdir -p -m 700 ~/.claude-shared
mv ~/.claude/projects ~/.claude-shared/projects && ln -s ~/.claude-shared/projects ~/.claude/projects
```

```sh
scripts/share-config.zsh --all          # link every account folder
scripts/share-config.zsh --undo --all   # replace the links with the backed-up copies
```

Before it links an entry, the script copies the conversations, synced skills and synced plugins that
only the account folder has into `~/.claude` (existing files win), then moves the entry to
`<folder>/.pre-share-backup/<time>/`; it deletes nothing. `--undo` puts back the newest backed-up copy
of each entry that is not itself a link, and an empty folder for `sessions` and `skills` without one.
`projects` becomes an empty folder and its old copy stays in the backup, because the restored
`settings.json` may delete old conversations. The script skips a folder that a running process
uses; `--force` links it anyway, and running sessions read the shared settings when Claude Code
reloads them.

Caveats: sessions of all accounts see each other, and may see ClaudeMeter's short `/usage` probes. A
session in "ask" permission mode holds messages from other sessions for approval. Claude Code does
not document these folders, so an update can change them.

## All accounts

The block above the accounts treats all accounts as one pool. It appears once every signed-in
account has numbers. The unit is one account's weekly limit, so the pool assumes every account
has the same limit (for example, Team seats of one tier).

- **Bar.** The weekly room left in all accounts, for example `3.6 of 8 left`.
- **Tick.** The room that even use of each account would leave: each account used at an even
  rate that reaches 100 % at its weekly reset. An account that resets in 70 hours would have
  70/168 of its week left.
- **Daily budget.** `Up to 1.3 a day until the Wed 5 PM refill`: the most you can use per day,
  on average, without running out before any weekly reset in the next 7 days. For each reset,
  the room usable before it counts the room now, the refills of earlier resets, and at most one
  full session (about 17 %) per account per 5 hours; divided by the days until that reset, it
  gives a budget. The line shows the smallest budget and its reset, so a reset that refills little does
  not hide a long wait for the next one. When earlier resets count, the line says how many:
  `…, with 2 refills before it`.
- **Verdict.** A forecast at your pace: `Runs out Wed 2 PM at your pace` (red),
  `~0.8 expires unused by Nov 8, 2 PM` (orange) or `Lasts the week at your pace` (green).

Your pace is the pool's use over the last 7 days. Each probe books an account's weekly increase
into hourly totals in `history.json`; after 7 days the pace also follows the hour-of-week
pattern of the last 4 weeks. Before 7 days of history, and for 7 days after use went unbooked
(a reset passed while the app was not probing, or an account was added in the middle of its
week), only a lower bound is known: all weekly use in the open windows over the age of the
oldest window. The verdict then shows only a run-out that the lower bound already reaches
(`Runs out by …`).

The forecast simulates the next 7 days in 10-minute steps. Each step's use goes to the account
with the most room per active hour left before its weekly reset; active hours weigh clock hours
by the hour-of-week pattern, so nights and weekends without use count less. Each account gives
at most its weekly room and its 5-hour session room. One session holds about 17 % of a week;
the app learns the exact size from its probes. A reset refills the account, and a reset that
has passed counts as a full account whose next reset is 7 days later. The pool runs out when
more than 0.05 account of use cannot be served. The menu bar adds `!` when no account has room
now or the pool runs out within 24 hours.

## Data source and rate limits

ClaudeMeter runs the official CLI and never reads credentials or calls Anthropic itself:

```sh
claude -p /usage --output-format stream-json --verbose --no-session-persistence --strict-mcp-config
claude auth status
```

Anthropic allows about 30 usage requests per hour per account, so ClaudeMeter probes one
account at a time, every account and `~/.claude` every 5 minutes, and on Refresh at most once
per minute. After a "rate limited" answer it skips that account for 15 minutes. "Updated" in
the tooltip is the time Claude Code fetched the numbers (`cachedUsageUtilization.fetchedAtMs`).
When the report cannot be read and the account is neither signed out nor rate limited, the
numbers Claude Code fetched last stand in, and the popover shows their time.
A limit whose reset time has passed counts as 0 %.

State lives in `~/Library/Application Support/ClaudeMeter/state.json` and the usage history
in `history.json` next to it (no secrets). A file that cannot be decoded is renamed to
`<name>.bad` and the app starts fresh.

## Releasing

`git tag v0.1.0 && git push origin v0.1.0` builds the app and publishes a GitHub release.

## License

GPL-3.0. See [LICENSE](LICENSE).
