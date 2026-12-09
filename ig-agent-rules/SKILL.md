---
name: ig-agent-rules
description: >-
  Layer a repository's agent rules so every coding agent (Claude Code, Codex,
  Cursor, Antigravity CLI) loads the same constraints: a slim public AGENTS.md,
  private process rules kept in a separate repository and generated into each
  tool's local rule file, a three-point probe that proves each tool loaded all
  of it, and cheap git hooks for the few rules worth enforcing mechanically.
  Use when landing this on a repository, when checking that agents load the
  private rules, after changing the private rules or upgrading an agent CLI,
  or when installing the commit guards. Skip for repositories whose rules can
  all be public in AGENTS.md.
---

# ig-agent-rules

A repository that is public, or shared with people who should not see the process, ends up with two kinds of rules: product and engineering constraints any reader needs, and process rules (dispatching, gates, approvals, private issue links) that belong to the owner. Several agents take turns on the work and each loads rules differently. This skill keeps one private source, generates what each tool reads, and proves the result.

`<skill-dir>` below is the directory that contains this `SKILL.md`; resolve it from where this file was loaded. All commands run inside any checkout of the target repository (`$REPO`).

```bash
python3 "<skill-dir>/scripts/agent_rules.py" <subcommand>
```

## Branch

- **Land**: the repository has no config yet and the user asked to apply the scheme.
- **Status** (default): check what is installed. Read-only.
- **Refresh**: the private rules changed, or a new worktree was created. Run `install`.
- **Probe**: after landing, after a rules change that moved text near the end, or after upgrading an agent CLI.
- **Hooks**: install or update the commit guards.

## Layers

| Layer | Holds | Lives in |
|---|---|---|
| Public rules | Stack, build and test commands, privacy, format contracts, design-token rules: what any reader of the code needs | `$REPO/AGENTS.md`; `CLAUDE.md` contains only `@AGENTS.md` |
| Private rules | Dispatching, gates, checkpoints, approval rules, private issue workflow | a separate private repository, for example `specs/agent-rules/private.md` |
| Global rules | The person's habits across projects | `~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md`, Cursor user rules, `~/.gemini/GEMINI.md` |
| Task prompt | This task's scope, allowed files, done criteria | injected per dispatch |

Put a precedence line at the top of the private file: process questions follow the private rules, product and technical questions follow `AGENTS.md`. When moving text out of a public file, drop stale items and repair cross-references; stale rules mislead the next agent.

## Land

First check that the repository needs a private layer. If every rule can be published, write them all in `AGENTS.md` (every tool reads it), use `ig-worktree-gate` alone, and stop here.

The user's request can be the one sentence in [templates/prompts.md](templates/prompts.md); this section holds the procedure, so do not ask for a step-by-step prompt.

Work on a topic branch of `$REPO` (see `ig-worktree-gate` if installed). Ask the user which rules are private when that is unclear; it is their decision.

1. Split the rules into the layers above. Archive the removed public text in the private repository.
2. Copy `templates/agent-rules.conf.example` to `<primary>/.agent-rules.conf` (or `<primary>/.handoff/agent-rules.conf` when `.handoff/` is ignored) and fill it in. The config names the private repository, so keep it untracked.
3. Add the generated paths to `$REPO/.gitignore`: `CLAUDE.local.md`, `AGENTS.override.md`, `.cursor/rules/private.mdc`, `.agents/rules/<name>-private-*.md`, the config file, and any `[links]` destinations. `install` warns about each generated file that is not ignored.
4. Run `install`, then `status`.
5. Wire refreshes (below), including the `.handoff/bin/private-rules.sh` wrapper, and install the hooks.
6. Probe every tool in `[rules] tools`. Launching another agent CLI needs the user's approval; without it, give the user the probe commands and stop.

Never commit a generated file, and never copy private rule text into the public repository.

## What `install` generates

| Tool | File | Why this shape |
|---|---|---|
| Claude Code | `CLAUDE.local.md` → symlink to the source | Loaded after `CLAUDE.md`; symlinks work |
| Codex | `AGENTS.override.md` = `AGENTS.md` + source | The override replaces `AGENTS.md` instead of merging, so it must carry both. Over `project_doc_max_bytes` (default 32 KiB) Codex truncates silently; `install` warns against `[codex] max_bytes` |
| Cursor | `.cursor/rules/private.mdc` with `alwaysApply: true` | Copied, not linked. cursor-agent also reads `CLAUDE.local.md`, so it sees the private rules twice; harmless but costs context |
| Antigravity CLI (agy) | `.agents/rules/<name>-private-N.md` (`always_on`, split at `##` sections, or at paragraphs for an oversized section, to ≤ `chunk_bytes` each; never inside a code fence) and `<name>-private-<on_demand_name>.md` (`model_decision`) | agy reads only `GEMINI.md`, `AGENTS.md` and `.agents/rules/`. Each file is capped (24 KB) and all rules share one budget; overflowing it silently drops `~/.gemini/GEMINI.md`. Only when the always-on rules would overflow, move coordination-only sections on demand (`[agy] on_demand_sections`, off by default; overflow shows in the probe's fourth answer, not in `install`); agy may skip them, so never move a rule every task needs |
| any | `[links]` entries | e.g. a SpecKit constitution kept next to the private source |

`install` is idempotent and rewrites only changed files. It never touches a file tracked by git, leaves a regular `CLAUDE.local.md` alone, and moves any other file it did not generate (or a regular file at a `[links]` destination) to a new `<git-common-dir>/agent-rules-backup/<time>-*/` directory before writing. It removes stale agy chunks only when they carry its own `generated by ig-agent-rules` marker. With `--hook` it prints only warnings, and a config error is reported instead of raised.

Measured facts and the exact probe commands per tool are in [references/tool-loading.md](references/tool-loading.md). They change with CLI versions: re-probe after an upgrade.

## Refresh wiring

- **Claude Code**: a user-level SessionStart hook that runs `install --hook` in the current checkout. The script reads its config and the private source from the primary checkout, so a fresh worktree is covered as long as the hook calls the skill by absolute path. Example for `~/.claude/settings.json` (`hooks.SessionStart[].hooks[]`, type `command`):

  ```sh
  git rev-parse --show-toplevel >/dev/null 2>&1 || exit 0; s="<skill-dir>/scripts/agent_rules.py"; [ -f "$s" ] && python3 "$s" install --hook; exit 0
  ```

  Without a config the command is silent, so it is safe for every repository.
- **Worktrees**: `ig-worktree-gate`'s `bootstrap-local-worktree.sh` runs `.handoff/bin/private-rules.sh` when it exists. Create that gitignored one-line wrapper on the primary checkout (`.handoff/` is linked into every worktree):

  ```sh
  #!/usr/bin/env bash
  exec python3 "<skill-dir>/scripts/agent_rules.py" install "$@"
  ```
- **Codex, Cursor, agy** have no session-start hook, and their files are copies, not links. A fresh worktree gets them only when the wrapper exists and the worktree went through `bootstrap-local-worktree.sh`; otherwise run `install` once in it. After editing the private rules, run `install` in every checkout where these tools will start (the primary and each existing worktree; `status` marks stale copies). Only `CLAUDE.local.md` is a live symlink.

Do not make agents run `install` or the probe at the start of every session: a tool loads its rules before the first message, so neither changes what that session sees. Once the probe has passed, a session starts with the task alone. Prompts for landing, daily work and re-probing are in [templates/prompts.md](templates/prompts.md).

## Probe

Three facts, answered with no tools and no file reads: one from the public rules, one from the middle of the private rules, one from the very end of the private rules (catches truncation). A fourth question lists the loaded rule files and anything excluded by a budget, which catches global rules squeezed out.

```bash
python3 "<skill-dir>/scripts/agent_rules.py" probe-prompt > /tmp/probe.txt
# run each tool read-only with that prompt (commands in references/tool-loading.md), save its answer
python3 "<skill-dir>/scripts/agent_rules.py" probe-check /tmp/answer.txt
```

`probe-check` takes the tool's plain-text answer (extract it from stream-json logs first). It ignores an echoed copy of the prompt, and passes when every expected substring from `[probe] a1..a3` is present and nothing says `NOT LOADED`. Also check the tool's log: zero tool calls, otherwise the answer may have come from reading a file. Launching another agent CLI costs that tool's quota; ask the user first when your instructions require it.

## Hooks

```bash
python3 "<skill-dir>/scripts/agent_rules.py" install-hooks [--force]
```

Installs `pre-commit` and `commit-msg` shims into the shared hooks directory, so every worktree and every agent goes through them. An existing foreign hook is kept unless `--force`, which backs it up. With `core.hooksPath` set, install by hand. The hooks fail closed: if this skill moves, or the config has an error (for example a bad regex), every commit is blocked with a message until you reinstall the hooks or fix the config. A repository without a config passes untouched.

| Guard | Hook | Effect |
|---|---|---|
| gitleaks on staged changes | pre-commit | block (`[hooks] gitleaks` = auto, required or off; uses `gitleaks git --staged`, or `protect --staged` on older releases) |
| No direct commit on a protected branch unless `MERGE_HEAD` exists | pre-commit | block (`git merge` runs `pre-merge-commit`, not `pre-commit`, so merges pass) |
| Branch name contains a forbidden token (split on `/ - _ .`) | pre-commit | block |
| Added lines match `private_ref_pattern` | pre-commit | block |
| Added lines in `process_id_paths` match `process_id_pattern` | pre-commit | warn only |
| AI attribution (`Co-Authored-By`, "Generated with …", robot emoji) or `commit_msg_private_pattern` in the message | commit-msg | block |

Enforce a rule with a hook only when a violation is costly, the check is cheap, and the judgment is unambiguous. Leave judgment rules (ask before ambiguous consequential behavior, no screenshot loops, test-data privacy) to the written rules and review; scanning for them gives mostly false alarms.

## Limits

- Everything here is local to one machine. Cloud sessions and other machines see only the public `AGENTS.md`; carry process rules in the task prompt there.
- Generated copies go stale until the next `install`. `status` marks files older than the source.
- Written rules still depend on the model following them; the probe proves loading, not compliance.

## Self-test

```bash
bash "<skill-dir>/scripts/test.sh"
```

Builds throwaway repositories and checks generation, idempotency, warnings, probe checking and every hook guard.
