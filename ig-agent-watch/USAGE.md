# ig-agent-watch: usage examples

Worked example: a Codex run implementing a feature in a worktree (`.worktrees/stage-d`), watched by a human and a Claude session. Paths and numbers are illustrative; nothing here is specific to Codex, Xcode or Swift.

## For a human

1. **One-off check.** Tell your assistant: "use ig-agent-watch on stage-d", with the base commit, the agent's log paths, and the scope / forbidden paths from the task prompt. It runs the script and reports using the reading table in `SKILL.md`.
2. **Timed patrol.** Say: "patrol every 20 minutes, state file at `~/.watch/stage-d.json`". The assistant schedules it (`CronCreate` or `/loop 20m` in Claude Code, cron or launchd elsewhere). Trends (`delta_*`) appear from the second patrol on.
3. **What you read.**
   - Healthy, one line: `[watch 14:20] ok: 3 commits (+1), tasks 20/29, tests 0.66:1, logs growing, process alive`
   - Problem, 2-3 lines: level, evidence (key=value plus the log sample), suggested action, e.g. "2 assertions deleted in `tests/test_app.py`; suggest telling the agent to restore them".
4. **You decide.** The skill never stops or messages the agent. After the report, you choose: tighten the prompt, ask the agent to restore an assertion, or let it run.
5. **Stop retyping parameters.** Put them in `<worktree>/.long-task-watch.conf`:

```
scope=ios/**
scope=design/**
forbid=**/*.xcdatamodeld/**
task-file=specs/004-stage-d/tasks.md
```

Then only `--base` and `--log` are needed.

## For an AI agent (Claude)

On a patrol request:

```bash
bash ig-agent-watch/scripts/watch.sh --worktree .worktrees/stage-d --base cf903d8 \
  --log .handoff/logs/…implement-run.log --log .handoff/logs/…resume1-run.log \
  --scope 'ios/**' --scope 'design/**' --forbid '**/*.xcdatamodeld/**' \
  --task-file specs/004-…/tasks.md --pid-pattern 'codex exec.*stage-d' \
  --state ~/.watch/stage-d.json
```

Then read the output row by row against the reading table:

- `top_error_repeat_count=8` with an Xcode `IDESchemeActionSDKRecord` sample: toolchain noise, not a loop.
- `file_churn` shows `project.pbxproj` in 3/3 commits: a manifest every phase must update, ignore.
- `out_of_scope_count=0`, `forbid_hits_count=0`, `assert_lines_deleted=0`, `test_to_source_ratio=0.66`: all normal.

Result: the one-line ok report above.

A bad patrol looks like `assert_lines_deleted=2`, `skip_markers_added_count=1`, `forbid_hits_count=1`. Report level "needs a human" in 2-3 lines with the evidence and a suggestion, then stop and wait. Do not touch the agent.

## Budget, ledger and pause self-check

Neutral example: a phase that ports an invoice calculator, watched by a human.

Start budget, written before the run:

```
port invoice rounding rules | unit tests, one run ≈ 2 min | 2 rounds, ≈ 90 min | stop if a new test harness seems needed
```

Each patrol compares elapsed time with it: at ≈ 90 min check direction, at ≈ 135 min a human decides.

Friction ledger at phase end:

```
phase 3: 9 wake-ups, 2 with a new signal, 1 true hit (assertion deleted)
shadow signals: test_to_source_ratio > 2 fired 3 times on a healthy run -> record-only
next phase: keep forbid/assert rows, drop the ratio alert
```

Pause self-check: the human types `pause and self-check`; the agent stops writing and answers, for example:

```
1. Goal/budget: "port invoice rounding rules | unit tests | 2 rounds, ≈ 90 min | no new harness".
2. Actual: 140 min, 3 rounds, 11 test runs.
3. Tried: banker's rounding (2 cases fail), half-up (1 case fails), per-line vs per-total.
4. Hypothesis: the spec rounds per line then sums; evidence: 2 of 3 failing cases match. Disproved: locale-dependent rounding.
5. Signals: elapsed 1.5×; same test failing 3 patrols.
6. Cheapest path? A table-driven test from the spec examples is cheaper than the current ad hoc cases.
7. Options: (a) table-driven test, (b) ask the owner which rounding the spec means. Recommend (b), then (a).
```

Then it waits for the human.

## When the agent exits

Run one more patrol: `process_alive=no` is now expected. Check the scope, forbid, assertion and skip rows against the final diff, report, and stop the timer.

## Supervise: events, config, shadow records

`supervise.sh` is for a run you launch yourself. Everything project specific comes from a sourced config (`templates/supervise.conf.example`): runner and its directory, notes directory, host lock, gate audit file and field names, gate log patterns, signature overrides.

| Event | Exit | Meaning | Usual response |
|---|---|---|---|
| DONE | 0 | runner exited | read the report summary |
| SCOPE | 10 | changes outside the allow list | inspect the diff; allow or stop |
| LOOP / GATELOOP | 11 | same failure signature in >= 3 gate logs / same audited target failed 3 times in a row | stop, diagnose |
| IDLE | 12 | no log growth, host lock free, and not inside the reconnect window | check whether it is asking a question |
| CHECK-STALL | 13 | at a check point: no log growth, or no diff and no audit change (not for read-only roles) | read last narrative, `git status` |
| EARLY | 14 | error signature in the agent's own output in the first minutes. Record-only by default; wakes only with `EARLY_WAKE=1` | fix environment or prompt |
| CAP | 15 | run limit reached | stop and reassess |
| QUOTA | 16 | quota or rate limit (whole run, plus one scan after exit) | switch agent; read `<logbase>.narrative.md` first |
| BUDGET | 17 | 1.0x of the start budget (cumulative over `--prior` runs) | direction check against the budget line |
| BUDGET-OVER | 18 | 1.5x of the start budget (cumulative over `--prior` runs) | stop; answer the pause self-check questions |
| DRIFT | 19 | assertions deleted, skip markers added, commented-out assertions added | see the deleted assertions; ask why |

Refusals: `WATCH-REFUSED ...` with exit 2 when `<logbase>.budget` is missing or has no minutes, no runner is configured, or `--config` is unreadable. If `<logbase>.base` is missing the output includes `DRIFT off: no .base` after the event line (DRIFT cannot sample). `CHECK_WAKE=1` wakes at every check point.

How signatures are matched: only the agent's own words and errors, never prompts, file contents it read, or tool results. Shell command output is scanned only for environment signatures (a sandbox failure shows up there). Parsing rules are at the top of `scripts/narrative.py`.

Per-run options (before `run` / `attach`, any order with `--config`):

- `--role NAME` (or env `SUPERVISE_ROLE`): what the run is for. A stalled check point of a role in `READONLY_ROLES` (default `review readonly`) is only written as `SHADOW CHECK-STALL-READONLY`: a review that reads and thinks has no diff by design. Stored in `<logbase>.role`; `attach` inherits it. Other wakes (IDLE, QUOTA, BUDGET, SCOPE) are unchanged, and `CHECK_WAKE=1` still wakes at every check point.
- `--prior LOGBASE` (repeatable): the run this one continues (a resume, a next round). BUDGET and BUDGET-OVER compare *cumulative active time* (this run + predecessors, and their predecessors, depth <= 8) with this run's `.budget`; the event line shows `cumulative=...s (prior ...s)`. A predecessor's active time is its `.start` to the latest write of its `.result.txt` / `.watchdog.log*` (to now while its process is alive), counted once, when this run starts or attaches; each logbase is counted once per chain. Stored in `<logbase>.prior`. Without it every resume starts a fresh budget and overspending is invisible.

Reconnect window: when the agent's own output shows a retry line (`RECONNECT_RE`, default Codex `Reconnecting... n/m`; counted over error/plain lines, not tool output), silence for `RECONNECT_WINDOW` seconds (default 360, must exceed the agent's backoff) is expected. During it IDLE is only written as `SHADOW IDLE-RECONNECT`; each new retry line restarts the window; if the log is still silent when it ends, IDLE wakes as usual (a real hang). Lines already in the log when you `attach` are treated as history.

Shadow records (`<logbase>.checks`, lines starting `SHADOW`): `DRIFT` (ratio, infra, test_added, assert_del, skip_add), `GATELOOP2`, `LOOP2`, `EARLY` (when `EARLY_WAKE` is off), `IDLE-RECONNECT`, `CHECK-STALL-READONLY`. They never wake; read them when a phase went badly, and use `watch-summary.sh <prefix> --hits EVENT=n` at the phase end to write "N wakes, M from new signals, K real hits".

Hand-over: before any exit event `<logbase>.narrative.md` is written (the agent's last 40 segments, at most 12 KB). `NOTES missing` in the output means `<notes-dir>/<run>.notes.md` was not written; ask the next agent to read both files before it starts.
