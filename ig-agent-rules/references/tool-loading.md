# How each tool loads rules (measured)

Measured on macOS in December 2026 with Claude Code (`claude -p`), Codex CLI (`codex exec`), cursor-agent, and Antigravity CLI 1.5.25 (`agy`). These are observations, not documented guarantees; re-run the probe after upgrading any of them.

| Tool | Reads | Merge or replace | Limits | Notes |
|---|---|---|---|---|
| Claude Code | `CLAUDE.md` (with `@` imports), then `CLAUDE.local.md` | merge | none hit at ~60 KB | A symlinked `CLAUDE.local.md` works. A file written by a SessionStart hook is loaded in that same session (`claude -p`; not measured in the desktop app) |
| Codex | `AGENTS.override.md` if present, else `AGENTS.md`, per directory; plus `~/.codex/AGENTS.md` | the override **replaces** `AGENTS.md` | `project_doc_max_bytes`, default 32 KiB; over it the text is cut **silently** | Set `project_doc_max_bytes = 65536` at the top level of `~/.codex/config.toml` when the concatenation is larger. `codex exec` waits on stdin unless given `</dev/null` |
| cursor-agent | `.cursor/rules/*.mdc` (`alwaysApply: true`), `AGENTS.md`, and also `CLAUDE.local.md` | merge | none hit | Private rules appear twice (from `.mdc` and `CLAUDE.local.md`): correct, costs context |
| agy (Antigravity CLI) | `GEMINI.md`, `AGENTS.md`, `.agents/rules/*.md`, `~/.gemini/GEMINI.md` | merge | 24 KB per rule file; one shared budget for all rules | Does **not** read `AGENTS.override.md` or `CLAUDE.local.md`. Over the shared budget it drops `~/.gemini/GEMINI.md` entirely, with no message (hit with 37 KB private + 20 KB global). Fix: `always_on` chunks ≤ 20 KB keep each file under the limit. Only if the probe still shows an exclusion, move coordination-only sections into a `model_decision` file; agy may skip that file, so it must hold nothing every task needs. OpenCode and Pi also read `.agents/rules/` |

## Probe commands

Write the prompt first: `python3 <skill-dir>/scripts/agent_rules.py probe-prompt > /tmp/probe.txt`. Run each from the checkout under test, then `probe-check` the saved answer. Model names are examples.

```bash
# Claude Code
timeout 120 claude -p --model haiku "$(cat /tmp/probe.txt)" > /tmp/claude.txt 2>&1

# Codex: read-only sandbox; stdin closed or it hangs
timeout 300 codex exec --sandbox read-only -C "$PWD" "$(cat /tmp/probe.txt)" </dev/null > /tmp/codex.txt 2>&1

# cursor-agent: ask mode; count tool calls in the stream-json output
timeout 300 cursor-agent -p --trust --mode ask --output-format stream-json "$(cat /tmp/probe.txt)" </dev/null > /tmp/cursor.jsonl 2>&1

# agy: plan mode, sandbox, empty allow list
timeout 400 agy --mode plan --sandbox --settings '{"permissions":{"allow":[]}}' \
  --print-timeout 0 --output-format stream-json -p "$(cat /tmp/probe.txt)" </dev/null > /tmp/agy.jsonl 2>&1
```

For the stream-json logs, extract the final response text into a plain file before `probe-check`, and confirm that the log shows no tool-call steps.

## Checks that caught real failures

- Asking for the **last** line of the private rules: Codex's 32 KiB default cuts the concatenated file without a message, and only an end-of-file question shows it.
- Asking which global rules were loaded: agy silently dropped `~/.gemini/GEMINI.md` once private rules pushed the total over its budget.
- Probing from a **fresh worktree**: a SessionStart hook that only looked at the current checkout installed nothing there, silently. Fall back to the primary checkout.
