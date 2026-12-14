#!/usr/bin/env python3
"""narrative.py — agent log parsing for supervise.sh: narrative extraction and zero-token error-signature scanning.

Usage:
  narrative.py <logbase>                 write <logbase>.narrative.md (last 40 segments, <= 12 KB)
  narrative.py --scan <logbase> <kind>   print lines of the agent's own output that match a signature (max 5; kind reconnect prints every hit)
      kind = quota   quota / rate limit (QUOTA_RE)      scans err/plain lines only; used for the whole run
             auth    auth / network (AUTH_RE)           scans err/plain lines only; used in the EARLY window
             env     environment / permission (ENV_RE)  scans err/plain lines plus shell command output
             reconnect  retry lines (RECONNECT_RE)       scans err/plain lines only; prints every hit (no cap of 5)
      Override a pattern with the environment variable QUOTA_RE / AUTH_RE / ENV_RE. STRIP_RE is removed from each
      line before matching (harmless boilerplate); lines matching IGNORE_RE are skipped.

Log formats handled (from real runs of three agent CLIs):
  stream-json A: type=system|user|thinking|assistant|tool_call(started/completed)|result;
                 tool_call.<x>ToolCall.result is tool output (readToolCall = file content, shellToolCall = command output)
  stream-json B: type=session|status|thinking|tool_call|tool_result(callId)|text|final
  json C:        event=init|step_update|result
  plain text:    block headers user / exec / codex / thinking / hook: ... / ERROR: ... / tokens used
Line kinds:
  say    the agent's own words        final  normal final result       err    error events (top-level ERROR:, is_error result)
  plain  text outside any block       shell  command output            tool/user/thinking  never scanned
Exit codes: 0 ok, 2 usage.
"""
import json
import os
import re
import sys

LOGBASE_SUFFIXES = (".watchdog.log", ".watchdog.log.stderr")
CODEX_HEAD = re.compile(
    r"^(user|exec|codex|thinking|mcp\b.*|hook: .*|tokens used.*|ERROR:.*|WARNING:.*|apply_patch.*|file update.*|turn diff.*)$"
)
SHELL_TOOLS = {"bash", "shell", "run_terminal_cmd", "execute", "command"}


def _strs(o, out):
    if isinstance(o, str):
        out.append(o)
    elif isinstance(o, dict):
        for v in o.values():
            _strs(v, out)
    elif isinstance(o, list):
        for v in o:
            _strs(v, out)


def parse_json(d, calls):
    """One JSON event -> [(kind, text, ts)]."""
    t, ev = d.get("type"), d.get("event")
    ts = d.get("timestamp_ms")
    out = []
    if t == "assistant":
        parts = [c.get("text", "") for c in d.get("message", {}).get("content", []) if isinstance(c, dict)]
        out.append(("say", "".join(parts), ts))
    elif t == "text":  # stream-json B
        out.append(("say", d.get("text", ""), ts))
    elif t in ("result", "final") or ev == "result":
        txt = d.get("result") if t == "result" else d.get("text")
        if not isinstance(txt, str):
            txt = d.get("result") if isinstance(d.get("result"), str) else ""
        reason = d.get("reason")
        iserr = d.get("is_error") is True or (isinstance(reason, dict) and reason.get("kind") not in (None, "completed"))
        out.append(("err" if iserr else "final", txt, ts))
    elif t == "tool_call" and d.get("subtype") == "completed":  # stream-json A
        tc = d.get("tool_call") or {}
        key = next((k for k in tc if k.endswith("ToolCall")), "")
        res = tc.get(key, {}).get("result", {}) if key else {}
        buf = []
        _strs(res, buf)
        out.append(("shell" if key == "shellToolCall" else "tool", "\n".join(buf), ts))
    elif t == "tool_call" and "callId" in d:  # stream-json B
        calls[d["callId"]] = str(d.get("tool", "")).lower()
    elif t == "tool_result":  # stream-json B
        kind = "shell" if calls.get(d.get("callId")) in SHELL_TOOLS else "tool"
        out.append((kind, str(d.get("result", "")), ts))
    elif t == "thinking" and "text" in d and d.get("subtype") is None:  # whole-block thinking
        out.append(("think", d["text"], ts))
    # user / thinking delta / status / session / system / step_update: no output
    return out


def parse_plain(text):
    """Plain-text log: split by block headers."""
    out, state = [], {"mode": "plain", "buf": []}

    def flush():
        if state["buf"]:
            out.append((state["mode"], "\n".join(state["buf"]), None))
            state["buf"] = []

    for line in text.split("\n"):
        m = CODEX_HEAD.match(line)
        if not m:
            state["buf"].append(line)
            continue
        head = m.group(1)
        if head.startswith(("ERROR:", "WARNING:")) and state["mode"] in ("shell", "tool", "user", "think"):
            state["buf"].append(line)   # an ERROR: line inside command output or a prompt is content, not a top-level error
            continue
        flush()
        if head == "user":
            state["mode"] = "user"
        elif head == "exec":
            state["mode"] = "shell"
        elif head == "codex":
            state["mode"] = "say"
        elif head == "thinking":
            state["mode"] = "think"
        elif head.startswith(("mcp", "apply_patch", "file update", "turn diff")):
            state["mode"] = "tool"
        elif head.startswith("ERROR:"):
            out.append(("err", head, None))
            state["mode"] = "plain"
        elif head.startswith("WARNING:"):
            out.append(("plain", head, None))
            state["mode"] = "plain"
        else:  # hook: / tokens used: noise between blocks
            state["mode"] = "plain"
    flush()
    return out


def read_events(logbase):
    events = []
    for suf in LOGBASE_SUFFIXES:
        path = logbase + suf
        if not os.path.exists(path):
            continue
        calls, plain_lines = {}, []
        with open(path, errors="replace") as f:
            for line in f:
                line = line.rstrip("\n")
                d = None
                if line.startswith("{"):
                    try:
                        d = json.loads(line)
                    except ValueError:
                        d = None
                if isinstance(d, dict):
                    if plain_lines:
                        events.extend(parse_plain("\n".join(plain_lines)))
                        plain_lines = []
                    events.extend(parse_json(d, calls))
                else:
                    plain_lines.append(line)
        if plain_lines:
            events.extend(parse_plain("\n".join(plain_lines)))
    return events


SCAN = {
    # kind -> (default regex, line kinds that may be scanned)
    "quota": (
        r"usage limit|hit your .{0,30}limit|quota exceeded|exceeded.{0,20}quota|Too Many Requests|rate.?limit|resource.?exhausted",
        {"err", "plain"},
    ),
    "auth": (r"401 Unauthorized|Not logged in|refresh token|stream disconnected|error sending request", {"err", "plain"}),
    "env": (
        r"Operation not permitted|\bEPERM\b|ECONNREFUSED",
        {"err", "plain", "shell"},
    ),
    # the agent is retrying its connection (Codex prints `ERROR: Reconnecting... 2/5`); used to excuse silence, counted not capped
    "reconnect": (r"Reconnecting\.\.\. ?[0-9]+/[0-9]+", {"err", "plain"}),
}
DEFAULT_STRIP = r"(?!x)x"  # matches nothing; set STRIP_RE for boilerplate that contains signature words
DEFAULT_IGNORE = r"echo |print\("


def scan(logbase, kind):
    default_re, allowed = SCAN[kind]
    rx = re.compile(os.environ.get(kind.upper() + "_RE", default_re), re.I)
    strip = re.compile(os.environ.get("STRIP_RE", DEFAULT_STRIP))
    ignore = re.compile(os.environ.get("IGNORE_RE", DEFAULT_IGNORE))
    hits = []
    for k, text, _ in read_events(logbase):
        if k not in allowed:
            continue
        for line in text.split("\n"):
            line = strip.sub("", line)
            if rx.search(line) and not ignore.search(line):
                hits.append(line.strip()[:200])
                if len(hits) >= (100000 if kind == "reconnect" else 5):
                    return hits
    return hits


def narrative(logbase):
    segs = []
    for k, text, ts in read_events(logbase):
        text = text.strip()
        if not text or k not in ("say", "final", "err", "think"):
            continue
        if k == "think" and len(text) < 40:
            continue
        segs.append((k, text, ts))
    # some CLIs split one reply into adjacent short events; merge adjacent short segments
    merged = []
    for k, text, ts in segs:
        if merged and merged[-1][0] == k == "say" and len(merged[-1][1]) < 300:
            merged[-1] = (k, merged[-1][1] + "\n" + text, merged[-1][2])
        else:
            merged.append((k, text, ts))
    tail = merged[-40:]
    label = {"say": "narrative", "final": "result", "err": "error", "think": "plan/thinking"}
    blocks = []
    for k, text, ts in tail:
        if len(text) > 700:
            text = text[:700] + " …(truncated)"
        blocks.append("### [%s]\n%s\n" % (label[k], text))
    head = "# Agent narrative (%s)\n\nThe agent's own words only, no tool output or file contents; last 40 segments at most.\n\n" % os.path.basename(logbase)
    while blocks and len((head + "\n".join(blocks)).encode("utf-8")) > 12 * 1024:
        blocks.pop(0)
    body = head + ("\n".join(blocks) if blocks else "(no narrative found in the logs)\n")
    with open(logbase + ".narrative.md", "w") as f:
        f.write(body)
    return body


def main(argv):
    if len(argv) >= 4 and argv[1] == "--scan" and argv[3] in SCAN:
        for h in scan(argv[2], argv[3]):
            print(h)
        return 0
    if len(argv) == 2 and not argv[1].startswith("-"):
        narrative(argv[1])
        return 0
    sys.stderr.write(__doc__.split("\n\n")[0] + "\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
