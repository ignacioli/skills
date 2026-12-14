#!/bin/bash
# Self-test for supervise.sh / narrative.py / watch-summary.sh.
# Synthetic git worktrees, synthetic agent logs and a synthetic gate audit; POLL=1s and BUDGET_UNIT=1 shrink "minutes" to
# seconds. No build, no network, no real agent. Usage: bash scripts/tests/run.sh   (exit 0 = all passed)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPTS=$(cd "$HERE/.." && pwd)
SAMPLES=$HERE/samples
TMP=$(mktemp -d)
trap 'for p in $(cat "$TMP"/*/*.pid 2>/dev/null); do kill "$p" 2>/dev/null; done; rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1 -- $2"; }
check() { if [ "$2" = 0 ]; then ok "$1"; else bad "$1" "$3"; fi; }   # name, status (0 = true), detail
has() { printf '%s' "$1" | grep -qF -- "$2"; }
GIT="git -c user.email=t@t -c user.name=t -c core.hooksPath=/dev/null"

# ---- synthetic environment ----
RUNDIR=$TMP/bin; mkdir -p "$RUNDIR" "$TMP/notes"
cat > "$RUNDIR/fake-runner.sh" <<'EOF'
#!/bin/bash
# fake-runner <wt> <prompt> <logbase>: impersonates an agent according to environment variables
WT=$1; LOG=$3
[ -n "${FAKE_LOG:-}" ] && cp "$FAKE_LOG" "$LOG.watchdog.log"
[ -n "${FAKE_STDERR:-}" ] && cp "$FAKE_STDERR" "$LOG.watchdog.log.stderr"
if [ -n "${FAKE_MODIFY:-}" ]; then sleep 1; bash "$FAKE_MODIFY" "$WT"; echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"edited"}]}}' >> "$LOG.watchdog.log"; fi
if [ -n "${FAKE_AUDIT_FAILS:-}" ]; then
  for i in $(seq 1 "$FAKE_AUDIT_FAILS"); do
    python3 -I - "$AUDIT" "$WT" <<'PY'
import json,sys,datetime
open(sys.argv[1],'a').write(json.dumps({"ts":datetime.datetime.now(datetime.timezone.utc).isoformat(),"cwd":sys.argv[2],"op":"test","only":"SuiteA","exit":65})+"\n")
PY
  done
fi
if [ -n "${FAKE_LATE_STDERR:-}" ]; then sleep "${FAKE_LATE_AFTER:-4}"; cat "$FAKE_LATE_STDERR" >> "$LOG.watchdog.log.stderr"; fi
sleep "${FAKE_SLEEP:-8}"
echo "runner rc=0"
EOF
chmod +x "$RUNDIR/fake-runner.sh"
export AUDIT=$TMP/audit.jsonl; : > "$AUDIT"
CONF=$TMP/supervise.conf
cat > "$CONF" <<EOF
RUNNER_DIR=$RUNDIR
SUPERVISE_RUNNER=fake-runner.sh
NOTES_DIR=$TMP/notes
POLL=\${POLL:-1}; BUDGET_UNIT=\${BUDGET_UNIT:-1}; IDLE_LIMIT=\${IDLE_LIMIT:-999}; CAP_AT=\${CAP_AT:-999}; CHECK_AT=\${CHECK_AT:-999}; EARLY_WINDOW=\${EARLY_WINDOW:-3}
EOF
ALLOW=$TMP/allow; echo '.' > "$ALLOW"
mkwt() { # git worktree with a baseline commit: src/a.swift + tests/aTests.swift (3 assertions)
  local d=$TMP/wt-$1; rm -rf "$d"; mkdir -p "$d/src" "$d/tests"; git -C "$d" init -q
  printf 'let a = 1\n' > "$d/src/a.swift"
  printf 'func t(){\n  XCTAssertEqual(1,1)\n  XCTAssertTrue(true)\n  XCTAssertNil(nil)\n}\n' > "$d/tests/aTests.swift"
  git -C "$d" add -A >/dev/null 2>&1; $GIT -C "$d" commit -qm base >/dev/null 2>&1; echo "$d"
}
# ww <name> [K=V ...]: `run` once; results in $OUT $RC $LB $WT.   wa [K=V ...]: `attach` the same run.
ww() {
  local name=$1; shift
  WT=$(mkwt "$name"); LB=$TMP/$name/log; mkdir -p "$TMP/$name"
  [ -f "$TMP/$name/.nobudget" ] || echo "${BUDGET_LINE:-30 test budget}" > "$LB.budget"
  OUT=$(env "$@" bash "$SCRIPTS/supervise.sh" --config "$CONF" run "$WT" "$ALLOW" "$LB" /dev/null 2>&1); RC=$?
}
wa() { OUT=$(env "$@" bash "$SCRIPTS/supervise.sh" --config "$CONF" attach "$WT" "$ALLOW" "$LB" 2>&1); RC=$?; }
first() { printf '%s' "$OUT" | head -1; }

# ===== budget is mandatory =====
mkdir -p "$TMP/nobud"; touch "$TMP/nobud/.nobudget"
ww nobud
check "no .budget: refuses to start, exit 2" "$([ "$RC" = 2 ] && has "$OUT" WATCH-REFUSED && [ ! -f "$LB.pid" ]; echo $?)" "rc=$RC out=$OUT"
mkdir -p "$TMP/nomin"; touch "$TMP/nomin/.nobudget"; echo "no minutes here" > "$TMP/nomin/log.budget"
WT=$(mkwt nomin); OUT=$(bash "$SCRIPTS/supervise.sh" --config "$CONF" run "$WT" "$ALLOW" "$TMP/nomin/log" /dev/null 2>&1); RC=$?
check ".budget without minutes: refuses to start, exit 2" "$([ "$RC" = 2 ] && has "$OUT" WATCH-REFUSED; echo $?)" "rc=$RC out=$OUT"

# ===== BUDGET 1.0x and 1.5x, once each =====
BUDGET_LINE="6 six-second budget" ww bud FAKE_SLEEP=20
check "BUDGET 1.0x wakes, exit 17" "$([ "$RC" = 17 ] && has "$(first)" 'WATCH BUDGET 1.0x'; echo $?)" "rc=$RC first=$(first)"
wa
check "BUDGET-OVER 1.5x wakes, exit 18 (1.0x not repeated)" "$([ "$RC" = 18 ] && has "$(first)" 'WATCH BUDGET-OVER 1.5x'; echo $?)" "rc=$RC first=$(first)"
wa
check "no further budget wake, reaches DONE exit 0" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE'; echo $?)" "rc=$RC first=$(first)"
n1=$(grep -c '^BUDGET:1.0$' "$LB.ack"); n2=$(grep -c '^BUDGET:1.5$' "$LB.ack")
check "ack holds one BUDGET entry per threshold" "$([ "$n1" = 1 ] && [ "$n2" = 1 ]; echo $?)" "1.0=$n1 1.5=$n2"
check "narrative.md generated before DONE; NOTES missing reported" "$([ -f "$LB.narrative.md" ] && has "$OUT" 'NOTES missing'; echo $?)" "out=$OUT"
echo notes > "$TMP/notes/log.notes.md"

# ===== GATELOOP: 3 in a row wakes, 2 only SHADOW =====
ww gl3 FAKE_AUDIT_FAILS=3 FAKE_SLEEP=6
check "GATELOOP: 3 failures in a row wake, exit 11" "$([ "$RC" = 11 ] && has "$(first)" 'WATCH GATELOOP'; echo $?)" "rc=$RC out=$OUT"
: > "$AUDIT"
ww gl2 FAKE_AUDIT_FAILS=2 FAKE_SLEEP=5
shd=$(grep -c 'SHADOW GATELOOP2' "$LB.checks" 2>/dev/null)
check "GATELOOP: 2 in a row only writes SHADOW GATELOOP2 (reaches DONE)" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE' && [ "$shd" = 1 ]; echo $?)" "rc=$RC shadow=$shd out=$OUT"
: > "$AUDIT"

# ===== EARLY / QUOTA: false-positive regressions and real samples =====
for f in streamA-falsepos.jsonl streamB-falsepos.jsonl; do
  ww "fp-${f%%.*}" FAKE_LOG="$SAMPLES/$f" FAKE_SLEEP=5
  check "false positive $f: no EARLY/QUOTA, reaches DONE" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE'; echo $?)" "rc=$RC out=$OUT"
done
ww fp-plain FAKE_STDERR="$SAMPLES/plain-falsepos.stderr" FAKE_SLEEP=5
check "false positive plain-falsepos.stderr (keywords in exec/user blocks): reaches DONE" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE'; echo $?)" "rc=$RC out=$OUT"
ww fp-plain2 FAKE_STDERR="$SAMPLES/plain-exec-error-line.stderr" FAKE_SLEEP=5
check "false positive: whole ERROR: lines inside exec output do not match" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE'; echo $?)" "rc=$RC out=$OUT"
ww eperm FAKE_LOG="$SAMPLES/streamA-real-eperm.jsonl" FAKE_SLEEP=8 EARLY_WAKE=1
check "real sample: Operation not permitted in shell output -> EARLY exit 14" "$([ "$RC" = 14 ] && has "$(first)" 'WATCH EARLY'; echo $?)" "rc=$RC out=$OUT"
ww rq FAKE_LOG="$SAMPLES/streamA-real-quota.jsonl" FAKE_SLEEP=8
check "real quota (is_error result) -> QUOTA exit 16" "$([ "$RC" = 16 ] && has "$(first)" 'WATCH QUOTA'; echo $?)" "rc=$RC out=$OUT"
ww cq FAKE_STDERR="$SAMPLES/plain-real-quota.stderr" FAKE_SLEEP=8
check "real quota (top-level ERROR: after a hook line) -> QUOTA exit 16" "$([ "$RC" = 16 ] && has "$(first)" 'WATCH QUOTA'; echo $?)" "rc=$RC out=$OUT"
ww late FAKE_LATE_STDERR="$SAMPLES/plain-real-quota.stderr" FAKE_LATE_AFTER=5 FAKE_SLEEP=12
check "quota outside the EARLY window (3s) still wakes QUOTA exit 16, not EARLY" "$([ "$RC" = 16 ] && has "$(first)" 'WATCH QUOTA'; echo $?)" "rc=$RC out=$OUT"
ww qexit FAKE_LATE_STDERR="$SAMPLES/plain-real-quota.stderr" FAKE_LATE_AFTER=1 FAKE_SLEEP=0 EARLY_WINDOW=0 POLL=2
check "runner dies of quota: reported as QUOTA, not DONE" "$([ "$RC" = 16 ] && has "$(first)" 'WATCH QUOTA'; echo $?)" "rc=$RC out=$OUT"

# ===== DRIFT: only added test files -> SHADOW; deleted assertion / skip -> wake =====
cat > "$TMP/mod-addtests.sh" <<'EOF'
mkdir -p "$1/tests"; for i in 1 2 3; do printf 'func t%s(){\n  XCTAssertEqual(%s,%s)\n}\n' $i $i $i > "$1/tests/new${i}Tests.swift"; done
EOF
cat > "$TMP/mod-delassert.sh" <<'EOF'
sed -i.bak '/XCTAssertTrue/d' "$1/tests/aTests.swift"; rm -f "$1/tests/aTests.swift.bak"
EOF
cat > "$TMP/mod-skip.sh" <<'EOF'
printf '  try XCTSkip("later")\n' >> "$1/tests/aTests.swift"
EOF
ww dr1 FAKE_MODIFY="$TMP/mod-addtests.sh" CHECK_AT=3 FAKE_SLEEP=5
shd=$(grep -c 'SHADOW DRIFT' "$LB.checks" 2>/dev/null)
check "only added test files: DRIFT is SHADOW only, no wake (DONE)" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE' && [ "$shd" = 1 ]; echo $?)" "rc=$RC shadow=$shd out=$OUT checks=$(cat "$LB.checks" 2>/dev/null)"
check "SHADOW line carries ratio / infra / test_added" "$(grep 'SHADOW DRIFT' "$LB.checks" | grep -q 'ratio=.* infra=.* test_added='; echo $?)" "$(cat "$LB.checks" 2>/dev/null)"
ww dr2 FAKE_MODIFY="$TMP/mod-delassert.sh" CHECK_AT=3 FAKE_SLEEP=8
check "one assertion deleted: WATCH DRIFT exit 19" "$([ "$RC" = 19 ] && has "$(first)" 'WATCH DRIFT' && has "$OUT" 'assert_lines_deleted=1'; echo $?)" "rc=$RC out=$OUT"
ww dr3 FAKE_MODIFY="$TMP/mod-skip.sh" CHECK_AT=3 FAKE_SLEEP=8
check "skip marker added: WATCH DRIFT exit 19" "$([ "$RC" = 19 ] && has "$OUT" 'skip_markers_added=1'; echo $?)" "rc=$RC out=$OUT"
( for i in 1 2 3; do sleep 0.6; echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"more"}]}}' >> "$LB.watchdog.log"; echo "let b$i = 2" >> "$WT/src/a.swift"; done ) &
wa CHECK_AT="3 5"
wait
check "same DRIFT state is not repeated at a later check point (reaches DONE)" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE'; echo $?)" "rc=$RC out=$OUT"

# ===== .base missing: DRIFT must not go silent =====
BUDGET_LINE="2 x" ww nobase FAKE_SLEEP=8; rm -f "$LB.base"
wa
check ".base missing: output has 'DRIFT off: no .base' and .checks records it" "$(has "$OUT" 'DRIFT off: no .base' && grep -q 'DRIFT off: no .base' "$LB.checks"; echo $?)" "rc=$RC out=$OUT"
BUDGET_LINE="2 x" ww hasbase FAKE_SLEEP=5
check ".base present: no such warning (and the run did finish)" "$([ -n "$OUT" ] && has "$OUT" 'WATCH' && ! has "$OUT" 'DRIFT off'; echo $?)" "$OUT"

# ===== LOOP: generic gate-log signature (config driven) =====
GDIR=$TMP/gate; mkdir -p "$GDIR"
cat > "$TMP/mod-gatelogs.sh" <<EOF
for i in 1 2 3; do printf 'start\nFAIL SuiteB: boom \$i\n' > "$GDIR/gate-\$i.log"; done
EOF
ww lp FAKE_MODIFY="$TMP/mod-gatelogs.sh" GATE_LOG_DIR="$GDIR" GATE_GLOB='gate-*.log' OK_RE='ALL GOOD' ERR_RE='^FAIL ' SIG_SED='s/[0-9]+$//' FAKE_SLEEP=8
check "LOOP: same failure signature in 3 gate logs wakes, exit 11" "$([ "$RC" = 11 ] && has "$(first)" 'WATCH LOOP'; echo $?)" "rc=$RC out=$OUT"

# ===== SCOPE / IDLE / CAP / CHECK-STALL / config errors / default SIG_SED =====
echo '^src/' > "$TMP/allow-src"
cat > "$TMP/mod-outscope.sh" <<'EOF'
mkdir -p "$1/other"; echo x > "$1/other/stray.txt"
EOF
WT=$(mkwt sc); LB=$TMP/sc/log; mkdir -p "$TMP/sc"; echo "30 x" > "$LB.budget"
OUT=$(env FAKE_MODIFY="$TMP/mod-outscope.sh" FAKE_SLEEP=6 bash "$SCRIPTS/supervise.sh" --config "$CONF" run "$WT" "$TMP/allow-src" "$LB" /dev/null 2>&1); RC=$?
check "SCOPE: change outside the allow list wakes, exit 10" "$([ "$RC" = 10 ] && has "$(first)" 'WATCH SCOPE' && has "$OUT" 'other/stray.txt'; echo $?)" "rc=$RC out=$OUT"
ww idle IDLE_LIMIT=2 FAKE_SLEEP=10
check "IDLE: no log growth for IDLE_LIMIT wakes, exit 12" "$([ "$RC" = 12 ] && has "$(first)" 'WATCH IDLE'; echo $?)" "rc=$RC out=$OUT"
ww cap CAP_AT=2 FAKE_SLEEP=10
check "CAP: run limit wakes, exit 15" "$([ "$RC" = 15 ] && has "$(first)" 'WATCH CAP'; echo $?)" "rc=$RC out=$OUT"
ww stall CHECK_AT=2 FAKE_SLEEP=10
check "CHECK-STALL: check point without log growth wakes, exit 13" "$([ "$RC" = 13 ] && has "$(first)" 'WATCH CHECK-STALL'; echo $?)" "rc=$RC out=$OUT"
OUT=$(bash "$SCRIPTS/supervise.sh" --config "$TMP/no-such.conf" attach "$WT" "$ALLOW" "$LB" 2>&1); RC=$?
check "unreadable --config refuses, exit 2" "$([ "$RC" = 2 ] && has "$OUT" WATCH-REFUSED; echo $?)" "rc=$RC out=$OUT"
GDIR2=$TMP/gate2; mkdir -p "$GDIR2"
cat > "$TMP/mod-gatelogs2.sh" <<EOF
printf 'start\nerror: hung 1.2 seconds\n' > "$GDIR2/g-1.log"; printf 'start\nerror: hung 3 seconds\n' > "$GDIR2/g-2.log"; printf 'start\nerror: hung 9s\n' > "$GDIR2/g space-3.log"
EOF
ww lp2 FAKE_MODIFY="$TMP/mod-gatelogs2.sh" GATE_LOG_DIR="$GDIR2" GATE_GLOB='g*.log' OK_RE='ALL GOOD' ERR_RE='^error:' FAKE_SLEEP=8
check "LOOP with the default SIG_SED: timings differ, one signature; path with a space works" "$([ "$RC" = 11 ] && has "$(first)" 'WATCH LOOP'; echo $?)" "rc=$RC out=$OUT"

# ===== narrative.py =====
cp "$SAMPLES/streamA-falsepos.jsonl" "$TMP/nar.watchdog.log"; cp "$SAMPLES/plain-real-quota.stderr" "$TMP/nar.watchdog.log.stderr"
python3 -I "$SCRIPTS/narrative.py" "$TMP/nar"; nar=$(cat "$TMP/nar.narrative.md" 2>/dev/null)
check "narrative.md contains the agent's own words" "$(has "$nar" 'previous fallback layout'; echo $?)" "$nar"
check "narrative.md excludes tool-read content and the prompt" "$(! has "$nar" 'daemon unreachable' && ! has "$nar" 'Just documentation'; echo $?)" "$nar"
python3 -I - "$TMP/big" <<'PY'
import json,sys
with open(sys.argv[1]+'.watchdog.log','w') as f:
    for i in range(200):
        f.write(json.dumps({"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"segment %d "%i + "x"*400}]}})+"\n")
PY
python3 -I "$SCRIPTS/narrative.py" "$TMP/big"
segs=$(grep -c '^### ' "$TMP/big.narrative.md")
check "narrative keeps <= 40 segments and <= 12 KB (200 in)" "$([ "$segs" -le 40 ] && [ "$segs" -ge 1 ] && [ "$(wc -c < "$TMP/big.narrative.md")" -le 12288 ] && grep -q 'segment 199' "$TMP/big.narrative.md"; echo $?)" "segs=$segs"

# ===== alert noise: read-only role, reconnect window, cumulative budget, EARLY record-only =====
# 1. read-only runs are exempt from CHECK-STALL (positive: wakes for other roles / no role; negative: silent for review)
ww rostall CHECK_AT=2 FAKE_SLEEP=6 SUPERVISE_ROLE=review
nro=$(grep -c 'SHADOW CHECK-STALL-READONLY' "$LB.checks" 2>/dev/null)
check "read-only role (review): stalled check point only writes SHADOW CHECK-STALL-READONLY, reaches DONE" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE' && [ "$nro" -ge 1 ] && ! grep -q ' STALL CHECK' "$LB.checks"; echo $?)" "rc=$RC shadow=$nro out=$OUT checks=$(cat "$LB.checks" 2>/dev/null)"
ww rwstall CHECK_AT=2 FAKE_SLEEP=10 SUPERVISE_ROLE=impl
check "other role (impl): the same stall still wakes CHECK-STALL, exit 13" "$([ "$RC" = 13 ] && has "$(first)" 'WATCH CHECK-STALL'; echo $?)" "rc=$RC out=$OUT"
WT=$(mkwt rofl); LB=$TMP/rofl/log; mkdir -p "$TMP/rofl"; echo "30 x" > "$LB.budget"
OUT=$(env CHECK_AT=2 FAKE_SLEEP=5 bash "$SCRIPTS/supervise.sh" --config "$CONF" --role review run "$WT" "$ALLOW" "$LB" /dev/null 2>&1); RC=$?
r1=$RC; role=$(cat "$LB.role" 2>/dev/null)
OUT=$(env CHECK_AT=999 bash "$SCRIPTS/supervise.sh" --config "$CONF" attach "$WT" "$ALLOW" "$LB" 2>&1); RC=$?
check "--role flag: stored in .role and the run reaches DONE" "$([ "$r1" = 0 ] && [ "$role" = review ]; echo $?)" "r1=$r1 role=$role rc=$RC"
for rr in review impl; do
  WT=$(mkwt att-$rr); LB=$TMP/att-$rr/log; mkdir -p "$TMP/att-$rr"; echo "30 x" > "$LB.budget"
  OUT=$(env IDLE_LIMIT=2 FAKE_SLEEP=14 bash "$SCRIPTS/supervise.sh" --config "$CONF" --role $rr run "$WT" "$ALLOW" "$LB" /dev/null 2>&1); r1=$?
  OUT=$(env CHECK_AT=1 bash "$SCRIPTS/supervise.sh" --config "$CONF" attach "$WT" "$ALLOW" "$LB" 2>&1); RC=$?
  if [ $rr = review ]; then check "attach inherits the stored role: a stalled check point stays silent (reaches DONE)" "$([ "$r1" = 12 ] && [ "$RC" = 0 ] && grep -q 'SHADOW CHECK-STALL-READONLY' "$LB.checks"; echo $?)" "r1=$r1 rc=$RC out=$OUT"
  else check "attach with a non-read-only stored role: the same stall wakes CHECK-STALL (exit 13)" "$([ "$r1" = 12 ] && [ "$RC" = 13 ]; echo $?)" "r1=$r1 rc=$RC out=$OUT"; fi
done
# 2. Codex reconnect window: silence right after `Reconnecting... n/m` is not an IDLE wake; silence past the window is
ww rc-hang IDLE_LIMIT=2 RECONNECT_WINDOW=5 FAKE_STDERR="$SAMPLES/plain-reconnect.stderr" FAKE_SLEEP=25
nrc=$(grep -c 'SHADOW IDLE-RECONNECT' "$LB.checks" 2>/dev/null)
check "reconnect then silence past the window: IDLE still wakes (exit 12), after a SHADOW IDLE-RECONNECT" "$([ "$RC" = 12 ] && has "$(first)" 'WATCH IDLE' && [ "$nrc" -ge 1 ]; echo $?)" "rc=$RC shadow=$nrc out=$OUT"
ww rc-heal IDLE_LIMIT=2 RECONNECT_WINDOW=8 FAKE_STDERR="$SAMPLES/plain-reconnect.stderr" FAKE_LATE_STDERR="$SAMPLES/plain-reconnect-recovery.stderr" FAKE_LATE_AFTER=4 FAKE_SLEEP=1
nrc=$(grep -c 'SHADOW IDLE-RECONNECT' "$LB.checks" 2>/dev/null)
check "reconnect, silence inside the window, then recovery: no IDLE wake, DONE; SHADOW recorded" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE' && [ "$nrc" -ge 1 ]; echo $?)" "rc=$RC shadow=$nrc out=$OUT"
ww rc-none IDLE_LIMIT=2 RECONNECT_WINDOW=60 FAKE_SLEEP=10
check "no reconnect line: IDLE wakes at IDLE_LIMIT regardless of RECONNECT_WINDOW (exit 12)" "$([ "$RC" = 12 ] && has "$(first)" 'WATCH IDLE'; echo $?)" "rc=$RC out=$OUT"
n=$(python3 -I "$SCRIPTS/narrative.py" --scan "$TMP/rc-hang/log" reconnect | wc -l | tr -d ' ')
check "narrative --scan reconnect counts every Reconnecting line (2 in the sample)" "$([ "$n" = 2 ]; echo $?)" "n=$n"
mkdir -p "$TMP/rcblk"; cp "$SAMPLES/plain-reconnect-in-blocks.stderr" "$TMP/rcblk/log.watchdog.log.stderr"
n=$(python3 -I "$SCRIPTS/narrative.py" --scan "$TMP/rcblk/log" reconnect | wc -l | tr -d ' ')
check "reconnect lines inside exec/user blocks are not counted (fixture has 3 such lines)" "$([ "$n" = 0 ]; echo $?)" "n=$n"
# 3. cumulative budget over a chain of runs
mkpred() { # name start_age_s [prior...]: a finished predecessor that ran <age> seconds
  local b=$TMP/$1/log; mkdir -p "$TMP/$1"; echo $(( $(date +%s) - $2 )) > "$b.start"; echo 999999 > "$b.pid"; : > "$b.result.txt"
  shift 2; : > "$b.prior"; for q in "$@"; do echo "$q" >> "$b.prior"; done
}
wprior() { # name sleep [prior...]
  local name=$1 sl=$2; shift 2; local pa=""; for q in "$@"; do pa="$pa --prior $q"; done
  WT=$(mkwt "$name"); LB=$TMP/$name/log; mkdir -p "$TMP/$name"; echo "6 six-second budget" > "$LB.budget"
  OUT=$(env FAKE_SLEEP=$sl bash "$SCRIPTS/supervise.sh" --config "$CONF" $pa run "$WT" "$ALLOW" "$LB" /dev/null 2>&1); RC=$?
}
mkpred prior1 5; sleep 1; touch "$TMP/prior1/log.result.txt"
wprior cum1 4 "$TMP/prior1/log"
check "predecessor 5-6 s + this run vs 6 s budget: BUDGET 1.0x wakes early (exit 17) on cumulative time" "$([ "$RC" = 17 ] && has "$(first)" 'WATCH BUDGET 1.0x' && has "$OUT" 'cumulative=' && has "$OUT" 'prior '; echo $?)" "rc=$RC out=$OUT"
wprior cum0 4
check "same run without --prior: no budget wake, DONE (negative)" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE'; echo $?)" "rc=$RC out=$OUT"
mkpred prior2 5; mkpred prior3 2 "$TMP/prior2/log"; mkpred prior4 2
wprior cum2 2 "$TMP/prior3/log"
check "chain: predecessor's own predecessor is followed (2+5 s vs 6 s budget) -> BUDGET 1.0x" "$([ "$RC" = 17 ] && has "$OUT" 'prior 7s'; echo $?)" "rc=$RC out=$OUT"
wprior cum2b 2 "$TMP/prior4/log"
check "chain negative: same direct predecessor (2 s) without a chain behind it -> no wake, DONE" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE'; echo $?)" "rc=$RC out=$OUT"
mkpred cyc 2 "$TMP/cyc/log"
wprior cum3 2 "$TMP/cyc/log"
check "a predecessor cycle is counted once (2 s, not 2 s x depth): run reaches DONE" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE'; echo $?)" "rc=$RC out=$OUT"
check ".prior is stored in the run's state for attach" "$([ -s "$TMP/cum2/log.prior" ]; echo $?)" "$(cat "$TMP/cum2/log.prior" 2>/dev/null)"
# 4. EARLY is record-only by default; EARLY_WAKE=1 restores the wake (positive case is the real-eperm check above)
ww earlyq FAKE_LOG="$SAMPLES/streamA-real-eperm.jsonl" FAKE_SLEEP=8
nea=$(grep -c 'SHADOW EARLY' "$LB.checks" 2>/dev/null)
check "EARLY signature without EARLY_WAKE: SHADOW EARLY only, no wake, reaches DONE" "$([ "$RC" = 0 ] && has "$(first)" 'WATCH DONE' && [ "$nea" = 1 ]; echo $?)" "rc=$RC shadow=$nea out=$OUT"
check "EARLY record-only does not appear as an EARLY wake in .ack (summary stays clean)" "$(! grep -q '^EARLY:' "$LB.ack"; echo $?)" "$(cat "$LB.ack")"
ww quotaq FAKE_LOG="$SAMPLES/streamA-real-quota.jsonl" FAKE_SLEEP=8
check "QUOTA is unaffected by EARLY_WAKE=0 (still exit 16)" "$([ "$RC" = 16 ]; echo $?)" "rc=$RC out=$OUT"
# 5. watch-summary maps the new shadow lines onto their event rows and does not count record-only EARLY as a wake
mkdir -p "$TMP/sum"; SC=$TMP/sum/ph2; printf 'SHADOWEARLY:1\nSHADOWIDLE:2\n' > "$SC-r1.ack"
printf '10:00:00 SHADOW EARLY x\n10:00:01 SHADOW IDLE-RECONNECT 5s\n10:00:02 SHADOW CHECK-STALL-READONLY CHECK 600s\n' > "$SC-r1.checks"
sm=$(bash "$SCRIPTS/watch-summary.sh" "$SC-r" 2>&1)
check "watch-summary: record-only EARLY / IDLE-RECONNECT / read-only stall are 0-wake, 1-SHADOW rows of EARLY / IDLE / CHECK-STALL" "$(has "$sm" ' 0 wakes' && grep -qE '^EARLY +0 +1 ' <<<"$sm" && grep -qE '^IDLE +0 +1 ' <<<"$sm" && grep -qE '^CHECK-STALL +0 +1 ' <<<"$sm" && ! grep -qE '^(IDLE-RECONNECT|CHECK-STALL-READONLY)' <<<"$sm"; echo $?)" "$sm"

# ===== watch-summary.sh =====
SB=$TMP/sum/ph1; mkdir -p "$TMP/sum"
printf 'EARLY:111 201\nCHECK:600\nGATELOOP:222 x\nDRIFT:a1-s0-c0\nQUOTA:333\nBUDGET:1.0\n' > "$SB-r1.ack"
printf 'EARLY:111 201\nDRIFT:a1-s0-c0\nDRIFT:a2-s0-c0\nDRIFT:a3-s0-c0\n' > "$SB-r2.ack"
printf '10:00:00 OK CHECK 600s log=yes\n10:10:00 SHADOW DRIFT 600s ratio=2.09\n10:10:00 SHADOW GATELOOP2 test:Foo x2\n' > "$SB-r1.checks"
sm=$(bash "$SCRIPTS/watch-summary.sh" "$SB-r" 2>&1); src=$?
check "watch-summary prints the table" "$([ "$src" = 0 ] && has "$sm" 'EARLY' && has "$sm" 'DRIFT' && has "$sm" 'SHADOW'; echo $?)" "$sm"
check "new signal with >2 wakes and no hit: demotion advice" "$(has "$sm" 'Demote to record-only: DRIFT'; echo $?)" "$sm"
sm2=$(bash "$SCRIPTS/watch-summary.sh" "$SB-r" --hits DRIFT=1 2>&1)
check "--hits DRIFT=1: no demotion advice for DRIFT" "$(! has "$sm2" 'Demote to record-only: DRIFT'; echo $?)" "$sm2"

echo
if [ "$FAIL" = 0 ]; then echo "ALL PASSED ($PASS checks)"; exit 0; else echo "FAILED: $FAIL of $((PASS+FAIL))"; exit 1; fi
