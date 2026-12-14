#!/bin/bash
# supervise.sh — event-driven, zero-token supervision of a long-running agent.
# The caller (a human or a dispatcher session) is woken only when this script exits; one exit = one event.
# Read-only toward the agent: it never kills, signals or messages it.
#
#   supervise.sh [--config FILE] [--role NAME] [--prior LOGBASE]... run    <worktree> <allow-regex-file> <logbase> <prompt> [runner args...]
#   supervise.sh [--config FILE] [--role NAME] [--prior LOGBASE]... attach <worktree> <allow-regex-file> <logbase>
#
#   --role NAME     what this run is (e.g. review). Roles listed in READONLY_ROLES (default "review readonly") are exempt
#                   from CHECK-STALL wakes: a stalled check point is only written to <logbase>.checks as
#                   `SHADOW CHECK-STALL-READONLY`. Stored in <logbase>.role, so `attach` inherits it (env: SUPERVISE_ROLE).
#   --prior LOGBASE the run this one continues (repeatable). BUDGET / BUDGET-OVER then judge the cumulative active time
#                   of this run plus its predecessors (and theirs) against THIS run's .budget. Stored in <logbase>.prior.
#
# `run` starts the runner (`<runner> <worktree> <prompt> <logbase> [args...]`, which must write
# <logbase>.watchdog.log and optionally <logbase>.watchdog.log.stderr) and watches it. It refuses to start
# without <logbase>.budget: one line, "<minutes> <budget text>" (deliverable | validation | rounds | stop condition).
# `attach` re-attaches to a run that is still going after an event; events already reported are not reported again
# (state lives in <logbase>.ack). Without a .budget file `attach` simply skips the budget events.
#
# Refusals (exit 2, first line `WATCH-REFUSED ...`): missing/invalid .budget, no runner, unreadable --config.
# Optional: CHECK_WAKE=1 wakes at every check point instead of only on stall.
# Exit events. The first output line is always `WATCH <EVENT> ...`; only a few lines follow, details are in files.
#   DONE         0   runner exited (prints the first lines of <logbase>.result.txt)
#   SCOPE       10   worktree has changes outside the allow list (git status, untracked included)
#   LOOP        11   a failing gate log signature repeated >= LOOP_N (3) times (needs GATE_GLOB, see the example config)
#   GATELOOP    11   gate audit: the same target failed >= GATELOOP_N (3) times in a row with no pass between
#                    (exactly 2 in a row is only written to <logbase>.checks as `SHADOW GATELOOP2`)
#   IDLE        12   no log growth for IDLE_LIMIT seconds and the host lock (HOST_LOCK) is not held. Not during the
#                    RECONNECT_WINDOW (default 360 s) after the agent printed a reconnect line (RECONNECT_RE, default
#                    Codex `Reconnecting... n/m`): that is only written as `SHADOW IDLE-RECONNECT`; if the log is still
#                    silent when the window ends, IDLE wakes as usual.
#   CHECK-STALL 13   at a CHECK_AT point: log did not grow, or neither the change fingerprint nor the audit count moved
#                    (healthy check points are only recorded in <logbase>.checks; CHECK_WAKE=1 wakes at every point)
#   EARLY       14   within EARLY_WINDOW seconds the agent's OWN output shows an environment/auth/network error signature.
#                    Record-only by default (`SHADOW EARLY` in <logbase>.checks); EARLY_WAKE=1 restores the wake.
#   CAP         15   elapsed >= CAP_AT: stop the agent and reassess
#   QUOTA       16   quota / rate-limit signature, checked for the whole run and once more after the runner exits
#   BUDGET      17   elapsed (plus the --prior chain's active time) reached 1.0x the start budget: direction checkpoint
#   BUDGET-OVER 18   the same total reached 1.5x the start budget: stop and do a pause self-check
#   DRIFT       19   at a check point (via watch.sh): assertions deleted, skip markers added or commented-out assertions
#                    added. test_to_source_ratio / new_test_infra_count / test_added_lines are only written to
#                    <logbase>.checks as `SHADOW DRIFT ...`, never wake.
# Before any exit event: <logbase>.narrative.md is generated (narrative.py); `NOTES missing` is printed when
# <NOTES_DIR>/<run>.notes.md does not exist; `DRIFT off: no .base` when <logbase>.base is missing.
# `run` also records `git rev-parse HEAD` of the worktree in <logbase>.base (the DRIFT baseline).
#
# Configuration: a bash file given by --config (sourced), then environment variables. See templates/supervise.conf.example.
# Everything project specific (runner dir, lock path, audit file, gate log patterns, signatures) comes from there.
set -u
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
CONF=""; ROLE_ARG=""; PRIOR_ARGS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config|--role|--prior)
      [ $# -ge 2 ] || { echo "WATCH-REFUSED $1 needs a value"; exit 2; }
      case "$1" in
        --config) CONF=$2 ;;
        --role) ROLE_ARG=$2 ;;
        --prior) PRIOR_ARGS="$PRIOR_ARGS$2"$'\n' ;;
      esac
      shift 2 ;;
    *) break ;;
  esac
done
[ $# -ge 4 ] || { echo "usage: supervise.sh [--config FILE] [--role NAME] [--prior LOGBASE]... run|attach <worktree> <allow-regex-file> <logbase> [<prompt> [runner args...]]"; exit 2; }
MODE=$1; WT=$2; ALLOW=$3; LOG=$4; shift 4
# shellcheck disable=SC1090
if [ -n "$CONF" ]; then [ -r "$CONF" ] || { echo "WATCH-REFUSED config not readable: $CONF"; exit 2; }; . "$CONF"; fi

: "${RUNNER_DIR:=}"; : "${SUPERVISE_RUNNER:=}"; : "${HOST_LOCK:=}"; : "${NOTES_DIR:=$(dirname "$LOG")}"
: "${IDLE_LIMIT:=300}"; : "${POLL:=30}"; : "${CHECK_AT:=600 1200 1800 2400 3000}"; : "${CAP_AT:=3600}"; : "${BUDGET_UNIT:=60}"
: "${EARLY_WINDOW:=600}"; : "${LOOP_N:=3}"; : "${GATELOOP_N:=3}"
: "${EARLY_WAKE:=0}"; : "${READONLY_ROLES:=review readonly}"; : "${RECONNECT_WINDOW:=360}"
: "${RECONNECT_RE:=Reconnecting\.\.\. ?[0-9]+/[0-9]+}"
: "${GATE_LOG_DIR:=$(dirname "$LOG")}"; : "${GATE_GLOB:=}"; : "${OK_RE:=}"; : "${ERR_RE:=}"; : "${SIG_SED:=s/[0-9]+(\.[0-9]+)? ?(seconds|s)([^a-zA-Z]|$)/\3/g}"
: "${AUDIT:=}"; : "${AUDIT_TS_FIELD:=ts}"; : "${AUDIT_CWD_FIELD:=cwd}"; : "${AUDIT_OP_FIELD:=op}"
: "${AUDIT_TARGET_FIELDS:=only action scope}"; : "${AUDIT_EXIT_FIELD:=exit}"
: "${NARRATIVE:=$SELF_DIR/narrative.py}"; : "${WATCH_SH:=$SELF_DIR/watch.sh}"
# signatures are read by narrative.py from the environment: QUOTA_RE AUTH_RE ENV_RE STRIP_RE IGNORE_RE
export QUOTA_RE AUTH_RE ENV_RE STRIP_RE IGNORE_RE RECONNECT_RE
[ -z "${QUOTA_RE:-}" ] && unset QUOTA_RE; [ -z "${AUTH_RE:-}" ] && unset AUTH_RE; [ -z "${ENV_RE:-}" ] && unset ENV_RE
[ -z "${STRIP_RE:-}" ] && unset STRIP_RE; [ -z "${IGNORE_RE:-}" ] && unset IGNORE_RE

scan() { python3 -I "$NARRATIVE" --scan "$LOG" "$1" 2>/dev/null; }
# the first field of the budget line must be a positive integer (minutes)
budget_min() { head -1 "$LOG.budget" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $1 > 0 {print $1}'; }

if [ "$MODE" = run ]; then
  PROMPT=${1:-}; [ $# -gt 0 ] && shift
  if [ -z "$(budget_min)" ]; then
    echo "WATCH-REFUSED missing start budget: write $LOG.budget first, one line \"<minutes> <budget text>\", e.g. 45 deliver T1-T3 | unit tests | 2 rounds"
    exit 2
  fi
  RUNNER_CMD=${RUNNER:-$SUPERVISE_RUNNER}
  [ -n "$RUNNER_CMD" ] || { echo "WATCH-REFUSED no runner: set SUPERVISE_RUNNER (config) or RUNNER (env)"; exit 2; }
  case "$RUNNER_CMD" in */*) ;; *) [ -n "$RUNNER_DIR" ] && [ -x "$RUNNER_DIR/$RUNNER_CMD" ] && RUNNER_CMD="$RUNNER_DIR/$RUNNER_CMD" ;; esac
  date +%s > "$LOG.start"
  git -C "$WT" rev-parse HEAD > "$LOG.base" 2>/dev/null
  : > "$LOG.ack"
  : > "$LOG.prior"; rm -f "$LOG.role"
  nohup "$RUNNER_CMD" "$WT" "$PROMPT" "$LOG" "$@" > "$LOG.result.txt" 2>&1 &
  echo $! > "$LOG.pid"
elif [ "$MODE" != attach ]; then
  echo "usage: supervise.sh [--config FILE] run|attach ..."; exit 2
fi
PID=$(cat "$LOG.pid"); START=$(cat "$LOG.start")
# role and predecessors are stored beside the other state so `attach` inherits them
ROLE=${ROLE_ARG:-${SUPERVISE_ROLE:-}}
if [ -n "$ROLE" ]; then echo "$ROLE" > "$LOG.role"; else ROLE=$(head -1 "$LOG.role" 2>/dev/null); fi
while IFS= read -r p; do
  [ -n "$p" ] && ! grep -qxF -- "$p" "$LOG.prior" 2>/dev/null && echo "$p" >> "$LOG.prior"
done <<< "$PRIOR_ARGS"
# active seconds a run spent (start to its latest log write, or to now while its pid lives), plus its own predecessors;
# each logbase is counted once per chain and the depth is limited. PRIOR_S is computed once, when this run starts or attaches.
mt() { stat -f%m "$1" 2>/dev/null || stat -c%Y "$1" 2>/dev/null || echo 0; }
run_secs() { # logbase depth seen ("|a|b|": logbases already counted on this chain, so a cycle is counted once)
  local b=$1 d=$2 seen=${3:-|} s e m f t=0 p pp
  [ "$d" -gt 8 ] && { echo 0; return; }
  case "$seen" in *"|$b|"*) echo 0; return ;; esac
  seen="$seen$b|"
  s=$(cat "$b.start" 2>/dev/null); [ -n "$s" ] || { echo 0; return; }
  pp=$(cat "$b.pid" 2>/dev/null)
  if [ -n "$pp" ] && kill -0 "$pp" 2>/dev/null; then e=$(date +%s)
  else e=$s; for f in "$b.result.txt" "$b.watchdog.log" "$b.watchdog.log.stderr"; do [ -e "$f" ] && { m=$(mt "$f"); [ "$m" -gt "$e" ] && e=$m; }; done; fi
  while IFS= read -r p; do [ -n "$p" ] && t=$(( t + $(run_secs "$p" $(( d + 1 )) "$seen") )); done < "$b.prior" 2>/dev/null
  echo $(( e - s + t ))
}
PRIOR_S=0
while IFS= read -r p; do [ -n "$p" ] && PRIOR_S=$(( PRIOR_S + $(run_secs "$p" 1 "|$LOG|") )); done < "$LOG.prior" 2>/dev/null
[ -f "$LOG.ack" ] || : > "$LOG.ack"
BUDGET_S=0; bm=$(budget_min); [ -n "$bm" ] && BUDGET_S=$(( bm * BUDGET_UNIT ))
BASE=$(cat "$LOG.base" 2>/dev/null)
DRIFT_OFF=""; [ -z "$BASE" ] && { DRIFT_OFF="DRIFT off: no .base"; echo "$(date +%H:%M:%S) $DRIFT_OFF" >> "$LOG.checks"; }

sz() { echo $(( $(stat -f%z "$LOG.watchdog.log" 2>/dev/null || stat -c%s "$LOG.watchdog.log" 2>/dev/null || echo 0) + $(stat -f%z "$LOG.watchdog.log.stderr" 2>/dev/null || stat -c%s "$LOG.watchdog.log.stderr" 2>/dev/null || echo 0) )); }
alert() { # kind key -> 0 the first time, 1 when already reported
  grep -qxF "$1:$2" "$LOG.ack" && return 1
  echo "$1:$2" >> "$LOG.ack"; return 0
}
# hand-over material, produced before every exit event
fin() {
  python3 -I "$NARRATIVE" "$LOG" >/dev/null 2>&1 || echo "NARRATIVE failed (narrative.py)"
  [ -n "$DRIFT_OFF" ] && echo "$DRIFT_OFF"   # command output is only readable at exit, so this follows the event line
  [ -f "$NOTES_DIR/$(basename "$LOG").notes.md" ] || echo "NOTES missing ($NOTES_DIR/$(basename "$LOG").notes.md)"
  exit "$1"
}
shadow() { echo "$(date +%H:%M:%S) SHADOW $*" >> "$LOG.checks"; }
fp() { { git -C "$WT" status --porcelain --untracked-files=all; git -C "$WT" diff --stat; } 2>/dev/null | cksum | cut -d' ' -f1; }
audits() { # count | loop (target failing >= GATELOOP_N in a row) | shadow (exactly 2 in a row); no AUDIT file -> empty
  [ -n "$AUDIT" ] || { [ "$1" = count ] && echo 0; return 0; }
  python3 -I - "$AUDIT" "$WT" "$START" "$1" "$GATELOOP_N" "$AUDIT_TS_FIELD" "$AUDIT_CWD_FIELD" "$AUDIT_OP_FIELD" "$AUDIT_TARGET_FIELDS" "$AUDIT_EXIT_FIELD" <<'PY'
import json,sys,datetime,collections
path,wt,start,mode,n_loop=sys.argv[1],sys.argv[2],int(sys.argv[3]),sys.argv[4],int(sys.argv[5])
tsf,cwdf,opf,tgt,exf=sys.argv[6],sys.argv[7],sys.argv[8],sys.argv[9].split(),sys.argv[10]
n=0; bad=collections.Counter()
try:
  for l in open(path):
    try: d=json.loads(l)
    except Exception: continue
    if not str(d.get(cwdf,'')).startswith(wt): continue
    ts=datetime.datetime.fromisoformat(str(d[tsf]).replace('Z','+00:00')).timestamp()
    if ts<start: continue
    n+=1
    target=next((d[f] for f in tgt if d.get(f)),None)
    k=f"{d.get(opf)}:{target}"
    if str(d.get(exf))!='0': bad[k]+=1
    else: bad[k]=0   # consecutive-failure count: one pass resets it
except FileNotFoundError: pass
if mode=='count': print(n)
elif mode=='shadow':
  top=[f"{k} x{v}" for k,v in bad.items() if v==2 and n_loop>2]
  print(top[0] if top else '')
else:
  top=[f"{k} x{v}" for k,v in bad.items() if v>=n_loop]
  print(top[0] if top else '')
PY
}
# zero-token DRIFT sampling at a check point; prints key=value facts, nothing on failure
drift_facts() {
  [ -n "$BASE" ] && [ -f "$WATCH_SH" ] || return 0
  bash "$WATCH_SH" --worktree "$WT" --base "$BASE" --log "$LOG.watchdog.log" 2>/dev/null \
    | grep -E '^(assert_lines_deleted|skip_markers_added_count|commented_out_assertions_added_count|test_to_source_ratio|new_test_infra_count|test_added_lines)='
}
ck_sz=$(sz); ck_fp=$(fp); ck_au=$(audits count)
# a fresh run starts with no reconnects; on attach the lines already in the log are history, not a new retry
rc_at=0; if [ "$MODE" = run ]; then rc_n=0; else rc_n=$(scan reconnect | wc -l | tr -d " "); fi
last=$(sz); idle=0; scan_sz=""
while kill -0 "$PID" 2>/dev/null; do
  sleep "$POLL"
  el=$(( $(date +%s) - START ))
  # SCOPE
  out=$(git -C "$WT" status --porcelain --untracked-files=all | cut -c4- | grep -vEf "$ALLOW")
  if [ -n "$out" ]; then
    new=""; while IFS= read -r p; do alert SCOPE "$p" && new="$new$p"$'\n'; done <<< "$out"
    [ -n "$new" ] && { echo "WATCH SCOPE pid=$PID"; printf '%s' "$new" | head -10; fin 10; }
  fi
  # QUOTA (whole run) and EARLY (inside the window); rescan only when the logs grew
  cur=$(sz)
  if [ "$cur" != "$scan_sz" ]; then
    scan_sz=$cur
    qhit=$(scan quota | head -3)
    if [ -n "$qhit" ] && alert QUOTA "$(echo "$qhit" | head -1 | cksum)"; then echo "WATCH QUOTA pid=$PID elapsed=${el}s"; echo "$qhit" | cut -c1-200; fin 16; fi
    if [ "$EARLY_WINDOW" -gt 0 ] && [ "$el" -le "$EARLY_WINDOW" ]; then
      hit=$( { scan env; scan auth; } | head -5 | cut -c1-200)
      if [ -n "$hit" ]; then
        if [ "$EARLY_WAKE" = 1 ]; then
          alert EARLY "$(echo "$hit" | head -1 | cksum)" && { echo "WATCH EARLY pid=$PID elapsed=${el}s"; echo "$hit"; fin 14; }
        else
          alert SHADOWEARLY "$(echo "$hit" | head -1 | cksum)" && shadow "EARLY $(echo "$hit" | head -1 | cut -c1-200)"
        fi
      fi
    fi
    # reconnect lines: a rising count restarts the window in which silence is expected (the agent is backing off)
    n=$(scan reconnect | wc -l | tr -d " ")
    if [ "$n" -gt "$rc_n" ]; then rc_at=$(date +%s); fi
    rc_n=$n
  fi
  # LOOP: failing gate logs written since the run started, grouped by their first error line (needs GATE_GLOB)
  if [ -n "$GATE_GLOB" ] && [ -n "$ERR_RE" ]; then
    files=$(find "$GATE_LOG_DIR" -maxdepth 1 -name "$GATE_GLOB" -newer "$LOG.start" 2>/dev/null)
    # read line by line so paths with spaces survive; logs matching OK_RE passed and are skipped
    sigs=$(printf '%s\n' "$files" | while IFS= read -r f; do
      [ -n "$f" ] || continue
      if [ -n "$OK_RE" ] && grep -q -E "$OK_RE" "$f" 2>/dev/null; then continue; fi
      grep -h -m1 -E "$ERR_RE" "$f" 2>/dev/null
    done | sed -E "$SIG_SED" | sort | uniq -c)
    sig=$(echo "$sigs" | awk -v n="$LOOP_N" '$1>=n' | head -1)
    if [ -n "$sig" ] && alert LOOP "$(echo "$sig" | sed -E "s/^ *[0-9]+ //" | cksum)"; then echo "WATCH LOOP pid=$PID"; echo "$sig" | cut -c1-300; fin 11; fi
    s2=$(echo "$sigs" | awk '$1==2' | head -1)
    if [ -n "$s2" ] && [ "$LOOP_N" -gt 2 ] && alert SHADOWLOOP "$(echo "$s2" | sed -E "s/^ *[0-9]+ //" | cksum)"; then shadow "LOOP2 $(echo "$s2" | cut -c1-200)"; fi
  fi
  gsig=$(audits loop)
  if [ -n "$gsig" ] && alert GATELOOP "$(echo "$gsig" | sed -E 's/ x[0-9]+$//' | cksum)"; then echo "WATCH GATELOOP pid=$PID"; echo "$gsig"; fin 11; fi
  g2=$(audits shadow)
  if [ -n "$g2" ] && alert SHADOWGL "$(echo "$g2" | sed -E 's/ x[0-9]+$//' | cksum)"; then shadow "GATELOOP2 $g2"; fi
  # BUDGET: reaching the budget is a direction checkpoint
  if [ "$BUDGET_S" -gt 0 ]; then
    tot=$(( el + PRIOR_S )); cum=""; [ "$PRIOR_S" -gt 0 ] && cum=" cumulative=${tot}s (prior ${PRIOR_S}s)"
    if [ "$tot" -ge $(( BUDGET_S * 3 / 2 )) ] && alert BUDGET 1.5; then alert BUDGET 1.0 >/dev/null; echo "WATCH BUDGET-OVER 1.5x pid=$PID elapsed=${el}s$cum budget=$(( BUDGET_S / BUDGET_UNIT ))min"; head -1 "$LOG.budget" | cut -c1-200; fin 18; fi
    if [ "$tot" -ge "$BUDGET_S" ] && alert BUDGET 1.0; then echo "WATCH BUDGET 1.0x pid=$PID elapsed=${el}s$cum budget=$(( BUDGET_S / BUDGET_UNIT ))min"; head -1 "$LOG.budget" | cut -c1-200; fin 17; fi
  fi
  # CAP / CHECK
  if [ "$el" -ge "$CAP_AT" ] && alert CAP "$CAP_AT"; then echo "WATCH CAP ${CAP_AT}s pid=$PID elapsed=${el}s"; fin 15; fi
  for t in $CHECK_AT; do
    if [ "$el" -ge "$t" ] && alert CHECK "$t"; then
      n_sz=$(sz); n_fp=$(fp); n_au=$(audits count)
      g_log=$([ "$n_sz" != "$ck_sz" ] && echo yes || echo no); g_fp=$([ "$n_fp" != "$ck_fp" ] && echo yes || echo no); g_au=$(( n_au - ck_au ))
      line="CHECK ${t}s log=$g_log diff=$g_fp audit+=$g_au files=$(git -C "$WT" status --porcelain --untracked-files=all | wc -l | tr -d ' ')"
      ck_sz=$n_sz; ck_fp=$n_fp; ck_au=$n_au
      # DRIFT: shadow facts always, a wake only for the high-precision signals
      facts=$(drift_facts); drift_wake=""
      if [ -n "$facts" ]; then
        v() { echo "$facts" | sed -n "s/^$1=//p" | head -1; }
        a=$(v assert_lines_deleted); s=$(v skip_markers_added_count); c=$(v commented_out_assertions_added_count)
        shadow "DRIFT ${t}s ratio=$(v test_to_source_ratio) infra=$(v new_test_infra_count) test_added=$(v test_added_lines) assert_del=${a:-0} skip_add=${s:-0} cmt_assert=${c:-0}"
        if [ "${a:-0}" -ge 1 ] || [ "${s:-0}" -ge 1 ] || [ "${c:-0}" -ge 1 ]; then
          alert DRIFT "a$a-s$s-c$c" && drift_wake="assert_lines_deleted=${a:-0} skip_markers_added=${s:-0} commented_out_assertions_added=${c:-0}"
        fi
      fi
      if [ "${CHECK_WAKE:-0}" = 1 ]; then echo "WATCH CHECK ${t}s pid=$PID elapsed=${el}s"; echo "$line"; fin 13; fi
      if [ "$g_log" = yes ] && { [ "$g_fp" = yes ] || [ "$g_au" -gt 0 ]; }; then verdict=OK; else verdict=STALL; fi
      readonly_run=""; case " $READONLY_ROLES " in *" $ROLE "*) [ -n "$ROLE" ] && readonly_run=1 ;; esac
      if [ "$verdict" = STALL ] && [ -n "$readonly_run" ]; then shadow "CHECK-STALL-READONLY $line role=$ROLE"; else echo "$(date +%H:%M:%S) $verdict $line" >> "$LOG.checks"; fi
      if [ -n "$drift_wake" ]; then echo "WATCH DRIFT ${t}s pid=$PID elapsed=${el}s"; echo "$drift_wake"; echo "$line"; fin 19; fi
      if [ "$verdict" = STALL ] && [ -z "$readonly_run" ]; then echo "WATCH CHECK-STALL ${t}s pid=$PID elapsed=${el}s"; echo "$line"; fin 13; fi
    fi
  done
  # IDLE
  now=$(sz)
  if [ "$now" = "$last" ]; then idle=$((idle+POLL)); else idle=0; last=$now; fi
  if [ $idle -ge "$IDLE_LIMIT" ]; then
    if [ -n "$HOST_LOCK" ] && [ -d "$HOST_LOCK" ]; then idle=0
    elif [ "$rc_at" -gt 0 ] && [ $(( $(date +%s) - rc_at )) -lt "$RECONNECT_WINDOW" ]; then
      alert SHADOWIDLE "$now" && shadow "IDLE-RECONNECT ${idle}s silent, reconnect line $(( $(date +%s) - rc_at ))s ago (window ${RECONNECT_WINDOW}s)"
    elif alert IDLE "$now"; then echo "WATCH IDLE ${IDLE_LIMIT}s pid=$PID bytes=$now"; fin 12; fi
  fi
done
# the runner has exited: one last quota scan (an agent that dies of quota is already gone when the loop would notice)
el=$(( $(date +%s) - START ))
qhit=$(scan quota | head -3)
if [ -n "$qhit" ] && alert QUOTA "$(echo "$qhit" | head -1 | cksum)"; then echo "WATCH QUOTA pid=$PID elapsed=${el}s (runner exited)"; echo "$qhit" | cut -c1-200; fin 16; fi
echo "WATCH DONE pid=$PID elapsed=${el}s"
head -2 "$LOG.result.txt"
fin 0
