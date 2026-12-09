# Prompts

## Land (once per repository)

```text
Land ig-worktree-gate and ig-agent-rules on this repository. Private rules go in <private repository path>. Stop after committing on topic branches and wait for my review.
```

The skills carry the procedure. If the agent needs a step-by-step prompt, fix the skill instead.

## Start work (every session)

Rules load automatically once landed (see Refresh wiring in `SKILL.md` for worktrees and rule changes), and the public `AGENTS.md` plus the git hooks, if installed, keep branch discipline, so give the task alone:

```text
Read the handoff note <path> and start <one-line goal>.
Scope: <files you may change>; out of scope: <exclusions>.
Done when: <tests that must pass>.
```

When agy coordinates and the config moves coordination sections on demand, add: "Read `.agents/rules/<name>-private-<on_demand_name>.md` first."

## Re-probe (after landing, a CLI upgrade, or a rules change near the end of the file)

Generate the questions with `probe-prompt` and send them as the first message of a new session; check the answer with `probe-check`. The questions must be answered with no tool calls.
