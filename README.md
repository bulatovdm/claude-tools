# Claude Code Tools

Custom tools and scripts for [Claude Code](https://claude.ai/claude-code) CLI.

## Features

### Status Line

Visual status bar showing model, thinking effort, context usage, subscription limits, cost, and real work time:

```
Opus 4.6 ✻xhigh │ Context ████░░░░░░░░░░░ 30% │ 5h 6% ◑ 1h34m │ Week 35% ● 6d12h
Work 1d 4h · now 7m │ $1.25 │ Tokens 586M: in 2.3k · cache 580M / 4.9M · out 737k │ 61 tok/s
```

Two lines, grouped by meaning: the first is what is available (model, context, subscription limits), the second is what this session has done (work time, cost, tokens, pace). Labels are gray, values bright, groups separated by `│`.

- **Model** — current model name (cyan)
- **Effort** — thinking effort level (`low`, `medium`, `high`, `xhigh`, `max`), prefixed with ✻ while thinking is enabled
- **Context** — context window usage with progress bar (green → yellow → red)
- **5h** — 5-hour usage window utilization with countdown to reset
- **Week** — 7-day usage window utilization with countdown to reset
- **Cost** — session cost in USD (yellow, second line)
- **Work** — how long the agent actually worked in this session, not wall-clock time since launch; `now` is the running turn (shown only while a turn is in progress). Units: `m`, `h`, `d` (days), `w` (weeks), two largest shown

Work time comes from the transcript: each finished turn has a `turn_duration` record (from the prompt to the end of the answer, including tools and permission waits). Turns interrupted with Esc get none and end at the `[Request interrupted by user]` marker. Subagent transcripts (`<session>/subagents/agent-*.jsonl`) add their first-to-last span. All intervals are united, so parallel and nested agents do not multiply the time, and idle time between turns is excluded. A turn killed without either record is not counted. The previous `Time` was `cost.total_duration_ms` — wall-clock since the session started, idle included.

- **Tokens** — all tokens of the session and its subagents: `in` (uncached input), `cache` read / write, `out` (thinking included), then the session pace in output tokens per second of work time (one decimal below 10). Pauses between turns are excluded and parallel agents count once, as in `Work`; tool time is inside turns, so this is the session pace, not the model's generation speed

Token counts come from `message.usage` of assistant records. Claude Code repeats the same usage on every content block of one API response, so each response is counted once by `message.id`. Counts are truncated (`1.59k` → `1.5k`), never rounded up. Cost is not recomputed: `Cost` already comes from Claude Code on stdin.

Transcripts can reach a gigabyte, so the folded state is cached in `~/.claude/statusline-cache/work-${session_id}.json` and `usage-${session_id}` (totals plus the last 3000 message ids, so a re-read overlap is not counted twice) with the scanned size; later renders read only the new tail (with a 1 MB overlap for a line still being written). A tail over 20 MB — the first render of a big resumed session — is scanned in the background (~20 s for 1 GB) while the line shows `Work ?`.

Timer icons show remaining time until limit reset: ● (>87%) → ◕ (>62%) → ◑ (>37%) → ◔ (>12%) → ○ (reset imminent).

All indicators are color-coded: green (<60%), yellow (60-90%), red (90%+). The effort level has its own scale: `low`/`medium` gray, `high` cyan, `xhigh`/`max` yellow.

Effort and thinking state come from the statusline stdin JSON (`.effort.level` and `.thinking.enabled`). Both are re-read on every render, so switching effort mid-session updates the indicator immediately. Unlike model and context window, they are not frozen at session start.

Each observed value is cached per session in `~/.claude/statusline-cache/` (`effort-${session_id}`, `thinking-${session_id}`; durable across reboots, pruned by `cs` after 30 days of inactivity). When a render arrives without these fields, the last value seen *in that same session* is shown instead — so the indicator never falls back to a level left over from a different session. A `false` value for `.thinking.enabled` is cached as an explicit "off" and is not confused with a missing field.

**Effort leaks between sessions.** Claude Code stores `effortLevel` and `alwaysThinkingEnabled` globally in `~/.claude/settings.json`; switching effort with `/effort` writes there immediately (except `max`, which is session-only). Running sessions hold their level in memory and are unaffected — the leak hits **new and resumed launches**, which read whatever the last session left behind. Claude Code does not restore a session's own effort on `--resume`, and per-session persistence is not supported natively.

The fix lives in the launchers, using the session-scoped `--effort` flag (which never touches the global file):

- **Resume**: the session picker (`cs`) reads the session's actual level from its transcript (`~/.claude/projects/*/${session_id}.jsonl` records `"effort"` on every assistant entry) and launches `claude --effort <level> --resume <id>`.
- **New sessions**: the `cn` alias launches `claude --effort medium`, so a fresh session always starts at a known level regardless of what other sessions wrote to the global settings.

Thinking has no launch flag or environment variable, so its only handle is the global `alwaysThinkingEnabled`: `cs` restores it from the statusline's `~/.claude/statusline-cache/thinking-${session_id}` cache (transcripts record nothing about thinking, so this cache is the only per-session record of it; sessions that never rendered the statusline have nothing to restore from).

The statusline simply trusts stdin, which reports what Claude Code will actually use. The transcript remains a display fallback only for Claude Code versions that don't send the effort field at all. Sessions launched bare (`claude`, `claude --resume`, `claude -c`) keep the global values — the indicator still tells the truth about what will run, it just isn't the session's historical level.

### Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| `STATUSLINE_TRUSTED_FILE` | `~/.claude/statusline-trusted` | List of directories whose projects may add a project segment (see below). |

### Project Segment

A project can add its own lines under the status line. Put an executable `.claude/statusline-segment.sh` in the project root: on every render it receives the same stdin JSON as the status line, and whatever it prints appears below it (ANSI colors welcome).

```
Opus ✻high │ Context ██░░░░░░░░░░░░░ 12% │ 5h 4% ◕ 4h19m │ Week 1% ● 6d17h
Work 0m │ $0.00
● prod  example.com · bus listener alive
```

The project directory comes from `.workspace.project_dir` (falling back to `.cwd`). A segment runs only for projects under a directory listed in `~/.claude/statusline-trusted` — one path per line, `#` for comments:

```
/Users/me/Projects
```

Without the file nothing runs: a cloned repository would otherwise execute its segment on the first render, before any trust prompt. A missing, non-executable or failing segment prints nothing, and the status line itself is unchanged.

### Multi-Session Support

When running multiple Claude Code sessions simultaneously, each session independently tracks its own model and context window size. Model and context window are frozen at session start via a `SessionStart` hook — changes to the global model setting in other sessions don't affect the status line of existing sessions.

### How It Works

Usage limits come only from what Anthropic sends: the `rate_limits` object in the
statusline stdin JSON (Claude Code v2.1.80+), parsed by `usage_native.sh`.

| Row | stdin field |
|-----|-------------|
| `5h` | `rate_limits.five_hour.used_percentage`, `.resets_at` |
| `Week` | `rate_limits.seven_day.used_percentage`, `.resets_at` |

Nothing else is queried — no browser, no claude.ai API, no network, no cache. When a
render arrives without `rate_limits` (an older Claude Code, or before the first API
response of a session), the rows show `5h ?` / `Week ?`.

Model-scoped weekly limits (Sonnet, Fable) are not part of `rate_limits`, so they are
no longer shown. Until v7.0.0 they were read from the claude.ai API through Chrome
AppleScript; that path was removed together with its `STATUSLINE_SHOW_SONNET` /
`STATUSLINE_SHOW_FABLE` switches and every Chrome requirement.

### Session Picker

Interactive session picker for Claude Code — workaround for limited `/resume` functionality:

```bash
cs                    # sessions for current directory and its subdirectories
cs --all              # all sessions across projects
cs --all -n 50        # show up to 50 sessions
cs --list             # non-interactive list (no picker)
cs -p /path/to/repo   # sessions for a specific project
```

Reads `~/.claude/history.jsonl`, groups prompts by session (a project matches by whole path: the directory itself or a folder inside it, so `site-agent` does not pick up `site-agent-mcp`), shows date/duration/message count/title/preview. The title is the session's latest `/rename` (each rename appends a `custom-title` record to the transcript, the last one wins). Transcripts are append-only and can reach hundreds of MB, so the scanned byte offset and title are cached in `~/.claude/statusline-cache/title-${session_id}` and later runs read only the new tail — the first run over a large project takes a few seconds, subsequent ones are under a second. Select a session by number → resumes it with the session's own effort level (`claude --effort <level> --resume <session-id>`).

Before launching, reads the session's own effort level from its transcript and passes it via `claude --effort` (session-scoped, the global settings stay untouched); thinking state is restored into `~/.claude/settings.json` as best-effort. See [Effort leaks between sessions](#status-line) above. For new sessions, the `cn` alias (`claude --effort medium`) gives every fresh start a known level.

If `fzf` is installed, uses fuzzy finder for selection. Otherwise falls back to a numbered list.

### Git Hooks

Global git hooks that clean up auto-generated Claude Code signatures from commit messages:

- Removes `Co-Authored-By: ... <noreply@anthropic.com>` (case-insensitive)
- Removes `🤖 Generated with [Claude Code]`
- Strips trailing blank lines

Two hooks work together so the signature is stripped regardless of how the commit was made:

- **`commit-msg`** cleans the message before the commit is written. Covers plain commits and merges — but `git commit --no-verify` bypasses it entirely (by git design).
- **`post-commit`** cleans the message *after* the commit by amending in place. It runs even with `--no-verify`, so it closes that gap for plain commits and conflict-resolved merge commits. It is re-entry guarded and skips mid-operation states (rebase/cherry-pick).

The one path neither fully covers is a **clean (conflict-free) merge made with `git merge --no-verify`**: git skips `post-commit` for auto-created merge commits, and amending is impossible while `MERGE_HEAD` is set. A normal `git merge` (without `--no-verify`) is still cleaned by `commit-msg`.

If the project has its own `commit-msg` hook in `.git/hooks/`, it will be called after cleanup — so local project hooks (conventional commits validation, etc.) still work.

> **Note:** Projects that override `core.hooksPath` locally (e.g. `core.hooksPath = .githooks`) bypass global hooks entirely — git honours only one hooksPath. Run `scripts/link-global-hooks.sh [PROJECT_DIR]` inside such a project to wire its local hooks dir to the global ones: it installs thin `commit-msg` / `post-commit` delegators that call the global hook and then any pre-existing project hook (which is preserved as `.<hook>.project`). So Claude signatures get cleaned while the project's own logic (conventional-commits validation, composer checks, …) keeps running. Re-running the script is idempotent.

### Mercurial Extension

Git hooks do nothing for Mercurial repositories, so signatures slipped into hg history. The `strip_claude_signature` extension (`scripts/hg-extensions/`) does the same cleanup for every `hg` commit:

- Removes `Co-Authored-By: ... <noreply@anthropic.com>` (case-insensitive) and `🤖 Generated with [Claude Code]`
- Human co-authors (`Co-Authored-By: Ivan <ivan@example.com>`) are kept

Mercurial hooks cannot rewrite a commit message — `pretxncommit` can only reject the commit — so this is an extension rather than a hook. It wraps `localrepo.commitctx`, the single point every changeset is written through: `hg commit -m`, a message typed in the editor, `commit --amend`, rebase, graft, histedit.

The installer copies it to `~/.hgext/strip_claude_signature.py` and enables it in `~/.hgrc`, so it applies to every hg repository of the user. It is skipped when `hg` is not installed. Check that it is active in a given repository with `hg config extensions`.

### Malformed Tool-Call Hook

A `Stop` hook that catches malformed tool calls left as raw text in the model's last message (an unparsed tool-invocation block that never became a real tool_use). When detected, it blocks the stop so the model retries the call cleanly instead of halting and waiting for the user.

Detection anchors on an opening signature tag (`<invoke name=` or `<parameter name=`) at the start of a line — the way a real tool call serializes. Fenced code blocks and inline code are stripped first, so a tag quoted as an example (in ``` or backticks) does not count. Prose that merely mentions the tags mid-sentence (e.g. while editing this hook) no longer triggers a false block.

If the retry is also malformed, the hook keeps nudging — up to 3 attempts per session (tracked in `~/.claude/.malformed-toolcall-attempts/`), then gives up to the user to avoid an infinite loop. A clean turn resets the counter. (Earlier versions bailed out on the very first repeat via the `stop_hook_active` reentrancy guard, which is why the model could still hang after a single failed retry.)

Enabled and disabled independently of the main installer:

```bash
scripts/hooks/malformed-toolcall-hook.sh enable    # install + register in settings.json
scripts/hooks/malformed-toolcall-hook.sh disable   # remove from settings.json
scripts/hooks/malformed-toolcall-hook.sh status    # show current state
```

A kill-switch flag disables the hook globally without changing `settings.json`:

```bash
touch ~/.claude/.disable-malformed-toolcall-hook    # off
rm ~/.claude/.disable-malformed-toolcall-hook       # on
```

Changes take effect from the next Claude Code session (or after opening `/hooks`).

### Phone Notifications

A hook (`scripts/hooks/notify-phone.sh`) that pings your phone when any running Claude Code session needs you — every terminal session, with or without Remote Control. It is registered on three events:

| Event | Message |
|---|---|
| `Stop` + 30 s with no new prompt | 💬 Waiting for your reply |
| `Notification` `permission_prompt` | 🔐 Needs permission, or ❓ Claude asks you a question / 📋 Plan awaits your approval |
| `Notification` `elicitation_dialog` / `elicitation_url_dialog` | MCP server asks for input / to open a URL |
| `Notification` `agent_needs_input` | 🙋 Background session needs input |
| `UserPromptSubmit` | a prompt you typed cancels a pending "waiting for your reply" |

The built-in `idle_prompt` notification is ignored: Claude Code sends it after a fixed 60 s with no setting to shorten it. Instead the `Stop` handler waits `IDLE_NOTIFY_SECONDS` (30 by default) and reports unless, by then, you sent a prompt, a newer turn finished, or Claude resumed on its own (a `user`/`assistant` transcript entry newer than the stop). Unlike `idle_prompt` it cannot see typing that you have not sent yet, so reading a long reply for more than 30 s at the terminal still sends a push. `claude -p` runs never notify.

Claude Code raises the same `permission_prompt` for a question with options (`AskUserQuestion`) and for a plan to approve (`ExitPlanMode`); the hook tells them apart by the tool call in the transcript that is still waiting for its result.

Permission prompts and MCP dialogs keep Claude Code's own presence check: they fire only after about 6 s without typing. The title is `Claude · <project> · <session title>`. The project is the repository root of the folder the session started in (`CLAUDE_PROJECT_DIR`), not the current `cwd`, which follows every `cd` into `packages/server/src`; a git worktree shows as `<repository> (<worktree>)`, e.g. `empirika (client-place-pair)` for `empirika/.claude/worktrees/client-place-pair`; outside git it is the folder name. The session title is the `/rename` one, else the auto-generated one, omitted when the session has neither. Claude's own message text is never sent, because it can contain commands and file paths.

In ntfy every dialog from `Notification` (permission, question, plan, MCP input, background session) carries the `warning` tag, shown as ⚠️ before the title, so it stands out among the frequent "waiting for your reply", which is sent without a tag. Telegram messages are unchanged.

"Waiting for your reply" is held back while the session waits for its own event rather than for you:
- a **background Bash** command started after your last prompt is running — Claude launched it and ended the turn to wait for it (a deploy, a build). When it ends Claude resumes, and the next turn reports instead; a command still running after `BACKGROUND_WAIT_LIMIT_SECONDS` (15 min) is reported anyway, marked "a background task is still running". Commands left over from earlier turns (a forgotten `until` loop) and tasks listening on a TCP port (a dev server) do not count; neither do any until a session has a prompt on record (the `UserPromptSubmit` handler writes it to `/tmp/claude-notify/`);
- a **`/loop`** waits for its next wakeup (the last tool call in the transcript is `ScheduleWakeup` without `stop`).

A **Monitor** never holds the report: Claude Code uses it for a stream of events, which in practice is a listener re-armed every 30 minutes for as long as the session lives, and waiting for it would mute the session for good.

`UserPromptSubmit` also fires for prompts nobody typed: Monitor events, finished background commands and subagent reports (`<task-notification>…`) and messages from other sessions (`<cross-session-message>`). Those are not your reply: they neither cancel a held report nor count as your last prompt.

"Waiting for your reply" is sent **once per prompt**: turns that a listener's events start later do not repeat it until you reply. Permission prompts are not limited.

Delivery is configured in `~/.claude/notify.env` (the installer creates it with a random ntfy topic):

```bash
NTFY_TOPIC=claude-…                # ntfy: install the ntfy app, subscribe to this topic
# NTFY_SERVER=https://ntfy.sh      # or a self-hosted server
# IDLE_NOTIFY_SECONDS=30           # delay before "waiting for your reply"
# BACKGROUND_WAIT_LIMIT_SECONDS=900 # longest hold for a background command
# TELEGRAM_BOT_TOKEN=123:abc       # Telegram: a bot from @BotFather
# TELEGRAM_CHAT_ID=42              # your chat id (send the bot a message, then getUpdates)
```

Updating the hook while a session waits in its `Stop` delay is safe: the installer renames a fresh copy into place, so a running hook keeps its old file, and the script's last line `main; exit` keeps bash from reading on into replaced contents. Both channels can be on at once. Without the file the hook does nothing. A failed delivery (ntfy.sh answers `429` once the free daily quota per IP is used up) is silent: the hook still exits cleanly, so Claude Code shows no "hook failed" line, the other channel is still tried, and the last error is kept in `/tmp/claude-notify/last-send-error`. The ntfy topic is public to anyone who knows its name, so keep it random. Sessions started before the hook was installed pick it up after `/hooks` or a restart.

### Session Journal (this repository)

Work on this repository is logged in `knowledge/journal/YYYY-MM-DD-NN.md`, one file per day, so every session starts knowing what the previous ones did. The harness lives in `.claude/hooks/` and is registered in the project's `.claude/settings.json` — it applies only to sessions opened in this repository and is not installed globally.

| Hook | Event | What it does |
|------|-------|--------------|
| `session-start.sh` | `SessionStart` | Creates today's journal from a template (marked `<!-- НЕ ЗАПОЛНЕН -->`), puts its path, the last three journals and the protocol into the session context |
| `guard-commit.sh` | `PreToolUse` (Bash) | Blocks `git commit` while today's journal is unfilled or unchanged since the last commit. Heredoc bodies are ignored, so a file whose text mentions `git commit` is not a commit |
| `guard-stop.sh` | `Stop` | Once per session, refuses to end a turn when there is uncommitted work outside the journal and the journal is still unfilled |

A journal has four parts: goal, starting state, progress (one line per meaningful step, decision or rejected option, written as it happens) and outcome with an entry point for the next session. Remove the marker line on the first entry. Write the journal and run `git commit` as separate commands — the guard checks the journal before the command runs.

## Requirements

- [Claude Code](https://claude.ai/claude-code) CLI
- `jq` — JSON processor
- macOS

```bash
brew install jq
```

## Installation

### Quick Install

```bash
git clone https://github.com/bulatovdm/claude-tools.git
cd claude-tools
./install.sh
```

The installer will:
1. Install the status line script (with its usage module) to `~/.claude/`; a leftover `usage_chrome.sh` from older versions is removed
2. Install the session picker to `~/.claude/session.sh` and add shell aliases: `cs` (picker) and `cn` (new session with pinned effort)
3. Install the `save-model.sh` SessionStart hook and the `notify-phone.sh` phone-notification hook (Notification, Stop, UserPromptSubmit), register them in `settings.json` and create `~/.claude/notify.env` with a random ntfy topic
4. Install git hooks to `~/.git-hooks/` and set global `core.hooksPath`
5. Install the Mercurial extension to `~/.hgext/` and enable it in `~/.hgrc` (if `hg` is installed)
6. Configure the status line in `settings.json`

The default effort level for the `cn` alias is `medium`; set `CLAUDE_NEW_SESSION_EFFORT` when running the installer to pick another (e.g. `CLAUDE_NEW_SESSION_EFFORT=xhigh ./install.sh`).

### Manual Install

```bash
cp scripts/statusline.sh scripts/usage_native.sh ~/.claude/
chmod +x ~/.claude/statusline.sh
```

Add to `~/.claude/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.claude/statusline.sh"
  }
}
```

## Usage

### Installer Commands

```bash
./install.sh              # Install all tools
./install.sh --force      # Overwrite existing files
./install.sh uninstall    # Remove installed tools
./install.sh status       # Check installation status
./install.sh --help       # Show help
```

### Testing

```bash
bash tests/statusline_test.sh    # Run tests
bash tests/hg_extension_test.sh  # Mercurial extension (isolated HGRCPATH)
bash tests/notify_phone_test.sh  # Phone notifications hook (mocked curl)
bash tests/journal_hooks_test.sh # Session journal hooks (temporary git repo)
~/.claude/statusline.sh --test   # Visual preview
~/.claude/statusline.sh --help   # Show help
~/.claude/session.sh --help      # Session picker help
```

## Uninstallation

```bash
./install.sh uninstall
```

## License

MIT
