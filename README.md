# ClaudeMeter

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/popover-dark.png">
  <img src="docs/popover-light.png" alt="ClaudeMeter popover with four accounts" width="340">
</picture>

A macOS menu bar app for several Claude Code accounts. It shows the usage limits of each account, which live session
runs on which account, and which account to use next. The same email in two organizations counts as two accounts.

- **All accounts** shows the weekly room left in all accounts. The tick marks the room that even use would leave. The
  line below tells whether the weekly limits last at the pace of the last 7 days.
- **Cost at API prices** shows what all replies on this Mac would cost at Anthropic's API list prices, per week (from
  Monday) and month. A click shows earlier ones. Each account shows its own cost of this week and month.
- **Each account** shows its live sessions, the percent used and the time to the reset of the 5-hour (Session), weekly
  and, once used, Fable limits, and the limit resets that you have not used. Accounts in use come first, then those with
  the most room.
- **Next** marks the account for a new session, and the tag names the model family when Opus and Fable differ.
- **Each session** has a filled dot while it works. Orange text says what to do when a limit of its account fills
  within 30 minutes. A click copies the command that resumes the session on another account.

The menu bar shows the highest 5-hour or weekly percent among the accounts with live sessions, orange from 80 % and red
from 95 %. An exclamation mark means that no account has room, or that all accounts run out within a day.

## Install

Requires macOS 14 or later on Apple silicon, and [Claude Code](https://code.claude.com).

1. Download `ClaudeMeter-<version>.zip` from [Releases](https://github.com/qiayuanl/claude-meter/releases), unzip it
   and move `ClaudeMeter.app` to `/Applications`.
2. Open it. The app is signed ad hoc and not notarized, so macOS blocks the first open. Allow it in
   **System Settings > Privacy & Security > Open Anyway**, or run
   `xattr -dr com.apple.quarantine /Applications/ClaudeMeter.app`.

To build it, the Command Line Tools with Swift 6 are enough:

```sh
make test       # unit tests; plain `swift test` needs Xcode
make app        # build/ClaudeMeter.app
make install    # stops a running copy and copies the app to /Applications
make previews   # renders the images above from fictional accounts
```

## Accounts

Every folder in `~/.claude-accounts` is an account. The settings menu adds, renames, orders and signs in
accounts. **Add Account…** creates the folder and opens Terminal for the sign-in. For a second organization of the same
email, add another account and choose that organization in the browser. To remove an account, move its folder away.

A session belongs to the account whose folder is exactly its `CLAUDE_CONFIG_DIR`. A session of plain `claude` runs in
`~/.claude` and belongs to the account with the same email and organization.

## `cl`

`scripts/cl.zsh` starts Claude Code on an account. Link it for oh-my-zsh, or source it from `~/.zshrc` after `compinit`:

```sh
ln -s "$PWD/scripts/cl.zsh" ~/.oh-my-zsh/custom/claude-accounts.zsh
```

```sh
cl work               # Claude Code on ~/.claude-accounts/work; Tab completes the name
cl work -c            # other arguments go to claude
cl                    # the account that ClaudeMeter advises
cl "fix the tests"    # a first argument with a space is a prompt
```

Without a name, `cl` needs the running app. It takes the advice for Fable when `--model` or the `model` setting names
Fable, else the advice for Opus.

### Sessions continue after a usage limit

In a [Ghostty](https://ghostty.org) 1.4 tab, `cl` and `claude` also start `scripts/wake.py`, one background process for
the sessions of all accounts. When a usage limit stops a session in a Ghostty tab, and it has not continued by itself 3
minutes after the reset, the script types a prompt into its tab, and up to 5 more in the next 3 hours when no reply
comes. It closes an open menu first, and never types into a permission prompt, a question or a shell. A session stays
stopped when its limit has no reset time, as for some spend limits, or when the reset was more than 12 hours ago.

The Mac must be awake. `wake.py` keeps it awake while a stopped session waits, but a closed lid still puts it to sleep.
`~/Library/Logs/claude-wake.log` shows which sessions are stopped and what was typed.

## How the advice works

The best account has the most weekly room per hour until its weekly reset, divided by its live sessions plus one.
Accounts with a limit at 95 %, or with one that fills within 30 minutes, are left out, and accounts below 80 % of their
5-hour limit come first. A session moves only to an account of its own organization, because Claude Code stops a session
that is resumed in another one. An unused reset is advised over a move when the limit stays full for more than a day,
the reset expires within 48 hours, or no account has room.

## Shared settings and conversations

A new account folder links to `settings.json`, `plugins`, `sessions`, `CLAUDE.md` and `skills` in `~/.claude`, so all
accounts have the same settings and their sessions can message each other. It also links to `projects` and
`file-history`, so every account can resume every conversation, but only when `cleanupPeriodDays` allows it.

> **Every Claude Code session deletes conversations older than `cleanupPeriodDays`, 30 by default.** With shared
> conversations, one session with a short value deletes the old conversations of all accounts. Set
> `"cleanupPeriodDays": 36500` in `~/.claude/settings.json` before you share them.

`cl`, `claude` and the app refuse to start Claude Code on shared conversations when the account's settings, or
`.claude/settings.json` or `.claude/settings.local.json` of a project, have a smaller value. They do not see settings
that an organization manages, so keep a backup.

## Data source and limits

ClaudeMeter runs the official `claude` and reads what it stores in each account's `.claude.json`. It reads no
credentials and does not call Anthropic itself. These formats are not documented, so an update of Claude Code can change
them.

- **Numbers:** `claude -p /usage` for each account every 5 minutes, one account at a time. Anthropic allows about 30
  requests per hour and account. Sometimes Claude Code answers without new numbers. The last ones then stay, and the
  tooltip of the account name shows their time and the reason.
- **Unused resets:** only the `/usage` screen fetches them. Every 6 hours, and when `claude -p /usage` brings no new
  numbers, the app opens it in a hidden terminal, in a folder that you trusted in that account. It sends no prompt to a
  model and never uses a reset.
- **Sessions:** `sessions/<pid>.json`, the `CLAUDE_CONFIG_DIR` of the process, and the organization and model in the
  transcript of a session that needs advice.
- **Cost:** the token counts in the transcripts, read every 5 minutes, times the prices in `Cost.swift`. The first count
  can take minutes, and conversations deleted before it are missing. A reply belongs to the account whose
  `history.jsonl` has the last prompt of its session. Plain `claude` counts only in the total.

`~/Library/Application Support/ClaudeMeter` holds `state.json` (accounts), `history.json` (use per hour and unused
resets), `costs.json` (tokens per day, account and model) and `next-account-opus` and `next-account-fable` (the advice
for `cl`). A JSON file that cannot be read is renamed to `<name>.bad`.

## Release

`git tag v0.1.0 && git push origin v0.1.0` builds the app and publishes a GitHub release.

## License

GPL-3.0. See [LICENSE](LICENSE).
