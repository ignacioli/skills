#!/bin/bash
# watch-summary.sh — friction ledger for supervise.sh: how often did supervision wake the caller, and was it worth it?
# Usage: watch-summary.sh <logbase-prefix> [--hits EVENT=count,EVENT=count]
#   Summarizes <prefix>*.ack and <prefix>*.checks (for example the prefix shared by every run of one phase) into a table
#   and one hand-over line: "N wakes, M from new signals, K real hits".
#   --hits is what you judge: which event types caught a real problem and how many times (default 0).
# Where wake counts come from:
#   .ack event keys (EARLY QUOTA SCOPE LOOP GATELOOP IDLE CAP DRIFT; BUDGET:1.0 counts as BUDGET, BUDGET:1.5 as BUDGET-OVER);
#   STALL lines in .checks count as CHECK-STALL (the CHECK keys in .ack include healthy check points, so they are not wakes).
#   SCOPE counts paths, not wakes, so it can overcount.
# SHADOW counts: `SHADOW <type> ...` lines in .checks (DRIFT, GATELOOP2, LOOP2).
# New signals = BUDGET BUDGET-OVER DRIFT QUOTA. Rule: a new signal that woke the caller more than twice in one phase with no
# real hit should be demoted to record-only.
set -u
PREFIX=${1:-}; shift 2>/dev/null
[ -z "$PREFIX" ] && { echo "usage: watch-summary.sh <logbase-prefix> [--hits EVENT=count,...]"; exit 2; }
HITS=""
while [ $# -gt 0 ]; do case "$1" in --hits) HITS=${2:-}; shift 2 ;; *) shift ;; esac; done
ls "$PREFIX"*.ack "$PREFIX"*.checks >/dev/null 2>&1 || { echo "no .ack/.checks files under prefix: $PREFIX"; exit 1; }
python3 -I - "$PREFIX" "$HITS" <<'PY'
import sys, glob, collections
prefix, hits_arg = sys.argv[1], sys.argv[2]
wake, shadow = collections.Counter(), collections.Counter()
runs = set()
for f in glob.glob(prefix + "*.ack"):
    runs.add(f[:-4])
    for line in open(f, errors="replace"):
        kind, _, key = line.rstrip("\n").partition(":")
        if kind in ("", "CHECK", "SHADOWLOOP", "SHADOWGL", "SHADOWEARLY", "SHADOWIDLE"):
            continue
        if kind == "BUDGET":
            kind = "BUDGET-OVER" if key.strip() == "1.5" else "BUDGET"
        wake[kind] += 1
for f in glob.glob(prefix + "*.checks"):
    runs.add(f[:-7])
    for line in open(f, errors="replace"):
        parts = line.split()
        if len(parts) >= 3 and parts[1] == "STALL":
            wake["CHECK-STALL"] += 1
        elif len(parts) >= 3 and parts[1] == "SHADOW":
            shadow[parts[2]] += 1
hits = collections.Counter()
for item in hits_arg.split(","):
    if "=" in item:
        k, v = item.split("=", 1)
        try: hits[k.strip()] += int(v)
        except ValueError: pass
NEW = ("BUDGET", "BUDGET-OVER", "DRIFT", "QUOTA")
row_of = {"DRIFT": "DRIFT", "GATELOOP2": "GATELOOP", "LOOP2": "LOOP", "IDLE-RECONNECT": "IDLE", "CHECK-STALL-READONLY": "CHECK-STALL"}  # SHADOW type -> table row
sh_by_row = collections.Counter()
for k, v in shadow.items():
    sh_by_row[row_of.get(k, k)] += v
rows = sorted(set(wake) | set(sh_by_row))
print("%-14s %6s %8s %6s" % ("event", "wakes", "SHADOW", "hits"))
for k in rows:
    print("%-14s %6d %8d %6d" % (k, wake[k], sh_by_row[k], hits[k]))
n = sum(wake.values())
m = sum(wake[k] for k in NEW)
kk = sum(hits[k] for k in NEW)
print()
print("This phase (%d runs): %d wakes, %d from new signals, %d real hits (new signals). %d SHADOW records." % (len(runs), n, m, kk, sum(shadow.values())))
for k in NEW:
    if wake[k] > 2 and hits[k] == 0:
        print("Demote to record-only: %s (%d wakes, 0 real hits; if there were real hits, rerun with --hits %s=<count>)" % (k, wake[k], k))
PY
