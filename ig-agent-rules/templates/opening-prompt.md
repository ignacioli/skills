# Opening prompts

Rules load automatically in the primary checkout and in any Claude Code session with the SessionStart hook. Use these when starting Codex, Cursor or agy in a fresh worktree, or right after the private rules changed and no Claude session has run since. Replace the three questions with the `[probe]` questions from the repository's config.

## A: self-check, then the task

```text
Before the task, check the rules:
1. In this checkout run: python3 <skill-dir>/scripts/agent_rules.py install
   If it says the private source is missing, or fails, stop and tell me.
   (In a new worktree run the repository's bootstrap script first, if it has one.)
2. Without reading files, answer from your loaded rules, one line each:
   (a) <question about the public AGENTS.md>
   (b) <question about a fact in the middle of the private rules>
   (c) <question about the last rule of the private rules>
   If you cannot answer one, say "NOT LOADED" and stop.
3. Then read the handoff note <path, or "none"> and start the task.

Task: <one-line goal>
Scope: <files or directories you may change>; out of scope: <exclusions>
Done when: <gates or tests that must pass>. Push, pull requests and design decisions still need my approval.
```

## B: handoff only

```text
Run python3 <skill-dir>/scripts/agent_rules.py install (new worktree: run the bootstrap script first) and confirm it printed no warnings. Then read the handoff note <path>, tell me the current state and the next step as you understand them, and wait for my go-ahead.
```

When agy acts as the coordinator, add: "Read `.agents/rules/<name>-private-<on_demand_name>.md` first." Its coordination rules load on demand.
