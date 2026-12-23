# claude-code-ratelimit-hook

Pause [Claude Code](https://claude.com/claude-code) automatically when a usage-limit window
fills up, and resume the paused task by itself once the window resets.

Three small POSIX shell scripts, no daemon, no dependencies beyond `jq` and `awk`.

## The problem

When a usage limit is reached mid-task, the session stops making progress and you find out
by watching it fail. You then have to come back later and tell it to continue. On an
unattended host — an agent left running overnight, a remote-control session you drive from
your phone — nobody is there to do that.

## How it works

Claude Code exposes `rate_limits.five_hour` and `rate_limits.seven_day` in exactly one
place: the JSON payload handed to the **statusline command**. That is the hinge the whole
design hangs on.

```
statusline-command.sh   renders the statusline AND caches rate_limits.*
        │                       to ~/.claude/rate-limit-state.json
        ▼
rate-limit-state.json   {five_hour:{used_percentage,resets_at}, seven_day:{…}, updated_at}
        │
        ├──► rate-limit-guard.sh    PreToolUse + UserPromptSubmit, blocking
        │    Over threshold and not past resets_at? Deny the call with a reason
        │    naming the reset time. State stale or unreadable? Warn the agent.
        │
        └──► rate-limit-waiter.sh   PreToolUse + UserPromptSubmit, async
             Sleeps until the soonest blocking reset, then exits 2 so the harness
             rewakes the model, which picks the task back up on its own.
```

Thresholds are 95% for the 5-hour window and 98% for the 7-day one, set at the top of
`rate-limit-guard.sh` and `rate-limit-waiter.sh`.

Some details worth knowing:

- The snippet sets [`refreshInterval: 30`](https://code.claude.com/docs/en/statusline) on the
  statusline. Without it the statusline is only re-run on events of the main session, which
  go quiet while that session waits for a background subagent, so the guard would judge the
  subagent's tool calls by an old percentage.
- Every open session writes the same state file, and each knows only the usage from its own
  last API response. The statusline script therefore merges: the later window wins, and
  within one window the higher percentage wins, so an idle session cannot hide the usage of
  a busy one. Only the session that stored a value can lower it.
- The guard **whitelists** `ScheduleWakeup`, `CronCreate`, `CronDelete` and `CronList`, so
  the model can still arrange its own resume while everything else is blocked.
- The waiter dedupes through `~/.claude/rate-limit-wait.lock`, holding `{resets_at, pid}`
  and checking liveness with `kill -0`. Repeated hook firings while blocked therefore do
  not pile up overlapping sleepers.

## Install

```sh
git clone https://github.com/Mozra-the-great/claude-code-ratelimit-hook.git
cd claude-code-ratelimit-hook
./install.sh
```

Symlinks by default, so `git pull` updates the installed scripts; `./install.sh --copy`
installs real files instead. An existing real file at a target path is backed up to
`<name>.bak-<timestamp>` rather than overwritten. Honours `CLAUDE_CONFIG_DIR`.

The scripts install **flat** into `~/.claude/`, not `~/.claude/hooks/`, because the
settings snippet refers to `bash ~/.claude/<name>.sh`.

Then merge `settings.snippet.json` into `~/.claude/settings.json` — it contains only the
`statusLine` and `hooks` entries, nothing else. `install.sh` prints a `jq` one-liner for it.

**Upgrading from an earlier version:** the scripts alone are not enough, also add
`"refreshInterval": 30` to the `statusLine` entry of your `settings.json`.

Restart Claude Code and confirm the cache is being fed:

```sh
cat ~/.claude/rate-limit-state.json
```

A fresh `updated_at` that keeps moving while the session is idle means it works.
Remove with `./uninstall.sh`.

### Requirements

`jq` (≥1.6), `awk`, GNU `date` (a BSD `date -r` fallback is built in), and `bash` on
`PATH` — the scripts are `#!/bin/sh` POSIX and contain no bashisms, but the settings
snippet invokes them as `bash ~/.claude/…`.

## Known limitations

**The statusline is the only data source.** If your statusline command is not configured,
or the statusline is not rendered in your context, `rate-limit-state.json` is never written
and the guard and waiter are silent no-ops. They fail open by design — nothing is blocked
when there is no data.

This matters most on headless hosts. If you run Claude Code as a service and the state file
never updates, try running it under a pseudo-terminal (`script -qe -c '…' /dev/null`).
Failing that, anything that writes the same JSON schema to `rate-limit-state.json` works as
a drop-in source — for example a watcher parsing usage-limit messages out of the service's
log. The guard and waiter read the file and nothing else, so no changes are needed to swap
the producer.

**Percentages are only as fresh as the last statusline render.** With `refreshInterval` that
is about 30 seconds in an interactive session. When the guard cannot trust the file, it does
not block, because nothing guarantees that the file is ever refreshed. It adds a notice to the
tool call instead, at most once per agent and 15 minutes: usage may be higher than known, save
your progress. What the guard does with each state:

| State file | Guard |
|---|---|
| A window is over its threshold and not past `resets_at` | blocks, however old the file is |
| Older than 15 minutes (`stale_after`), also if the 5-hour window has reset since | notice |
| `updated_at` more than 15 minutes in the future (wrong clock) | notice |
| Empty, broken, or with unusable fields | notice |
| Missing | silent: no statusline, or an account without usage limits |

A block ends at the cached `resets_at` at the latest, by the local clock. A clock that runs
behind therefore blocks for longer. The age is that of the last write by *any* session, so an
idle interactive session can hide that a headless one next to it is not reporting.

**A subagent can still run into the limit**, because the notice does not stop it. The hooks do
not resume anything in that case. Claude Code itself
[waits for the reset and continues](https://code.claude.com/docs/en/interactive-mode#wait-for-a-usage-limit-to-reset)
when the limit stops an interactive session (v2.1.234 or later, on by default); its docs do not
promise that for a background subagent.

**A limit that is raised mid-window can stay blocked.** If the session that stored the higher
percentage is gone, the other sessions cannot lower it. Delete
`~/.claude/rate-limit-state.json`; it is rebuilt on the next statusline render.

## Tests

Behaviour tests for the guard, the waiter, the statusline cache and the installer live in
`tests/`. They are plain POSIX `sh`, need only `jq`, run in a throw-away `HOME` (your real
`~/.claude` is never touched) and stub `sleep`, so no test waits for a real reset:

```sh
sh tests/run-all.sh                # hooks run under sh
TEST_SH=bash sh tests/run-all.sh   # hooks run under bash, as the settings snippet starts them
```

## License

GNU General Public License v3.0 — see [`LICENSE`](LICENSE).
