#!/bin/sh
#
# tunnel-watchdog.sh — Mac-side passive monitor + self-healing watchdog for
# the cmux -> k8s dev-container SSH tunnel. Supersedes /tmp/cmux-tunnel-monitor.sh
# (same sampling, same log, same line format) and adds a storm response ladder.
#
# WHY THIS SCRIPT EXISTS
# ----------------------
# Overnight on Dec 24-25 the cmux carrier cycled its ssh child every 30-120s
# for ~2 hours. Each cycle blacks out the workspace keyboard/I/O for seconds.
# Proven facts from that incident:
#
#   1. The network path is NOT the cause: a plain idle SSH connection to the
#      same host survived 400s while the carrier own connection died
#      repeatedly.
#   2. A carrier reset did not stop it — the cycling follows the session.
#   3. The trigger correlated perfectly with background subagents running in
#      a RESUMED claude session in the container: churn only while subagent
#      transcripts (~/.claude/projects/*/subagents/*.jsonl) had recent
#      writes, zero churn after they went idle.
#
# Remote claude sessions, terminal hosts, and transcripts survive every
# cycle — so the watchdog never touches the daemon, the terminal hosts, or
# anything but the one unambiguous culprit claude process (see KILL below).
#
# WHAT IT DOES, IN ORDER
# ----------------------
# Sampling (every 30s, identical to the old monitor): carrier pid + ssh-child
# pid, a fresh timed ssh probe, en7 link state + error counters, default
# route; anomalies flagged inline (CHILD_CHANGE, PROBE_FAIL, EN7_DOWN,
# ROUTE_CHANGE); self-trim at 2MB keeping the newest 1MB. Plus a cheap
# hang-report watch on ~/Library/Logs/cmux/hangs/.
#
# Storm detection: 3+ CHILD_CHANGE events in a 10-minute rolling window.
# A single change right after an attach/detach is normal — the threshold is
# what filters it.
#
# On storm, a response ladder; every step is fail-soft (guarded commands,
# never exits the watchdog, never disturbs running sessions):
#   1. NOTIFY + LOG   macOS notification + a decision line in the log.
#   2. REAP           zombie carriers (remote-ssh carrier with no ssh child)
#                     SIGTERMed; ~/.cmux/ssh sockets not claimed by a live
#                     carrier ControlPath argv unlinked. Proven safe: the
#                     cmux daemon respawns carriers. At most one reap per
#                     10 minutes.
#   3. IDENTIFY       read-only ssh into the container: subagent/session
#                     transcripts with mtime < 5min under ~/.claude/projects/,
#                     grouped by project dir; claude --settings processes
#                     mapped to cwd via /proc/<pid>/cwd. Unambiguous only when
#                     exactly ONE project dir is active AND exactly one claude
#                     process has that cwd.
#   4. KILL           only when ALL hold: storm still active after the reap
#                     (another CHILD_CHANGE while in storm state), storm
#                     persisted >= 15 minutes, culprit unambiguous,
#                     KILL_ENABLED=true, and >= 30 minutes since the last
#                     culprit kill. Notify BEFORE killing; SIGTERM the claude
#                     pid only — never the terminal host, never the daemon
#                     (pid pattern --headless --session, excluded again at
#                     kill time), never a session that is not the unambiguous
#                     culprit. Transcript and other sessions survive; resume
#                     with claude --resume <session-id>.
#   5. COOLDOWNS      reap <= 1/10min, kill <= 1/30min, tracked in variables.
#
# HARD CONSTRAINTS
# ---------------
#   - Never close/attach/modify cmux workspaces (sandbox-reconnect.sh job).
#   - Never touch the remote daemon or terminal hosts.
#   - Never kill anything not proven to be the unambiguous culprit.
#   - Survives 24h+: a loop of short-lived commands, bounded variables
#     (the event list prunes itself), no fds held between samples.
#
# Usage: tunnel-watchdog.sh [--dry-run] [--once] [--help]
#   --dry-run   print every action/log line (prefixed DRY), mutate nothing
#   --once      take exactly one sample and exit (for verification)

# --- CONFIG -----------------------------------------------------------------

LOG=/tmp/cmux-tunnel-monitor.log          # same log + line format as the old monitor
LOG_MAX=2097152                            # trim past 2MB
LOG_TRIM=1048576                           # keep newest 1MB
SAMPLE_INTERVAL=30                         # seconds between samples
HOST=10.10.111.139
PORT=2222
SSH_USER=cmux
HANG_DIR=$HOME/Library/Logs/cmux/hangs

STORM_THRESHOLD=3                          # CHILD_CHANGE events ...
STORM_WINDOW=600                           # ... within this many seconds
KILL_ENABLED=true                          # false => notify-only watchdog
KILL_PERSIST_MIN=15                        # storm must persist this long before a kill
REAP_COOLDOWN=600                          # at most one reap per 10 minutes
KILL_COOLDOWN=1800                         # at most one culprit kill per 30 minutes
ACTIVE_MMIN=5                              # transcript mtime window for "active"

STORM_WINDOW_MIN=$((STORM_WINDOW / 60))

# --- storm detector (pure functions — sourceable for unit tests) -----------
#
# Storm state is a space-separated list of epoch seconds of CHILD_CHANGE
# events, oldest first. Pure: no globals touched, deterministic for tests.

# storm_push LIST EPOCH NOW — append EPOCH (empty = prune only), drop events
# older than STORM_WINDOW before NOW, echo the pruned list.
storm_push() {
  _sp_list="$1"
  [ -n "$2" ] && _sp_list="$_sp_list $2"
  _sp_out=""
  for _sp_t in $_sp_list; do
    [ $(( $3 - _sp_t )) -le "$STORM_WINDOW" ] && _sp_out="$_sp_out $_sp_t"
  done
  printf '%s' "${_sp_out# }"
}

# storm_count LIST — echo the number of events in the list.
storm_count() {
  # shellcheck disable=SC2086
  set -- $1
  echo $#
}

# --- helpers ---------------------------------------------------------------

# logline LINE — one audit line to the log (stdout under --dry-run).
logline() {
  if [ "${DRY_RUN:-0}" = 1 ]; then
    printf 'DRY %s\n' "$1"
  else
    printf '%s\n' "$1" >> "$LOG"
  fi
}

# notify TITLE TEXT — macOS notification, fail-soft. Text must not contain
# double quotes (it is embedded in an AppleScript string literal).
notify() {
  if [ "${DRY_RUN:-0}" = 1 ]; then
    logline "NOTIFY(dry) [$1] $2"
    return 0
  fi
  command -v osascript >/dev/null 2>&1 || return 0
  osascript -e "display notification \"$2\" with title \"$1\"" >/dev/null 2>&1 || true
  return 0
}

# --- ladder step 2: reap stale artifacts ------------------------------------
# Same idioms sandbox-reconnect.sh proved on 2026-12-23: a zombie carrier is
# a "remote ssh" carrier with no ssh child (the daemon respawns carriers, so
# SIGTERM is safe); a socket under ~/.cmux/ssh is stale when no live
# carrier ControlPath argv claims it. NEVER unlink a claimed socket — and if
# any live carrier exposes no ControlPath at all, skip socket GC entirely
# rather than risk pulling the live tunnel out from under a session.

reap_artifacts() {
  _rc_claimed=""
  _rc_zombies=""
  _rc_live_no_cp=0
  for _rc_p in $(pgrep -x cmux-tui 2>/dev/null); do
    _rc_args=$(ps -o args= -p "$_rc_p" 2>/dev/null) || continue
    case "$_rc_args" in
      *"remote ssh"*) ;;
      *) continue ;;
    esac
    # live iff a child whose basename is ssh exists — the only real proof
    _rc_live=0
    for _rc_c in $(pgrep -P "$_rc_p" 2>/dev/null); do
      _rc_cargs=$(ps -o args= -p "$_rc_c" 2>/dev/null) || continue
      _rc_ctok=${_rc_cargs%% *}
      _rc_ctok=${_rc_ctok##*/}
      [ "$_rc_ctok" = "ssh" ] && _rc_live=1
    done
    _rc_cp=""
    case "$_rc_args" in
      *ControlPath=*)
        _rc_cp=${_rc_args#*ControlPath=}
        _rc_cp=${_rc_cp%% *}
        _rc_cp=${_rc_cp##*/}
        ;;
    esac
    if [ "$_rc_live" = 1 ]; then
      if [ -n "$_rc_cp" ]; then
        _rc_claimed="$_rc_claimed $_rc_cp"
      else
        _rc_live_no_cp=1
      fi
    else
      _rc_zombies="$_rc_zombies $_rc_p"
    fi
  done

  for _rc_z in $_rc_zombies; do
    if [ "${DRY_RUN:-0}" = 1 ]; then
      logline "$1 REAP would kill -TERM zombie carrier pid=$_rc_z (remote-ssh carrier, no ssh child)"
    else
      logline "$1 REAP killing zombie carrier pid=$_rc_z (remote-ssh carrier, no ssh child)"
      kill -TERM "$_rc_z" 2>/dev/null || logline "$1 REAP kill -TERM failed for pid=$_rc_z"
    fi
  done

  if [ "$_rc_live_no_cp" = 1 ]; then
    logline "$1 REAP socket GC skipped: a live carrier exposes no ControlPath — refusing to guess"
    return 0
  fi
  for _rc_sock in "$HOME/.cmux/ssh"/*; do
    [ -e "$_rc_sock" ] || continue
    _rc_base=${_rc_sock##*/}
    case " $_rc_claimed " in
      *" $_rc_base "*) continue ;;
    esac
    if [ "${DRY_RUN:-0}" = 1 ]; then
      logline "$1 REAP would unlink stale socket $_rc_base (no live carrier claims it)"
    else
      logline "$1 REAP unlinking stale socket $_rc_base (no live carrier claims it)"
      rm -f "$_rc_sock" 2>/dev/null || logline "$1 REAP unlink failed for $_rc_base"
    fi
  done
  return 0
}

# --- ladder step 3: identify the culprit (read-only) ------------------------
#
# One ssh, zero writes on the far side. The remote half groups transcripts
# with mtime < ${ACTIVE_MMIN}min under ~/.claude/projects/ by project dir.
# The layout is projects/<project-dir>/<session-id>/subagents/agent-*.jsonl,
# and the session may also appear as a sibling projects/<project-dir>/<session-
# id>.jsonl — both shapes are globbed. Claude encodes a project dir as the
# cwd with / replaced by -, so /proc/<pid>/cwd of each "claude --settings"
# process maps back to a project dir by the same tr.
#
# Output protocol (key=value lines):
#   NPROJ  active project dirs          PROJ   the single one (NPROJ=1)
#   SESS   its session ids (csv)        MATCH  claude pids on that cwd (csv)
#   IDENT  human-readable list (always)
# No single quotes appear below: the whole script is passed in one quoted
# string to ssh.

REMOTE_IDENTIFY='
base="$HOME/.claude/projects"
projs=""
sess_list=""
if [ -d "$base" ]; then
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel=${f#"$base/"}
    proj=${rel%%/*}
    rest=${rel#"$proj/"}
    [ "$rest" != "$rel" ] || continue
    case "$rest" in
      */*) sess=${rest%%/*} ;;
      *)   sess=${rest%.jsonl} ;;
    esac
    [ -n "$sess" ] || continue
    case " $projs " in *" $proj "*) ;; *) projs="$projs $proj" ;; esac
    case " $sess_list " in *" $proj $sess "*) ;; *) sess_list="$sess_list $proj $sess" ;; esac
  done <<EOF
$(find "$base" -type f -name "*.jsonl" -mmin -5 2>/dev/null)
EOF
fi
nproj=0
for q in $projs; do nproj=$((nproj + 1)); done
proj_only=${projs# }
match=""
cl_desc=""
while IFS= read -r line; do
  [ -n "$line" ] || continue
  t=${line#"${line%%[![:space:]]*}"}
  pid=${t%% *}
  args=${t#"$pid"}
  args=${args#"${args%%[![:space:]]*}"}
  case "$args" in
    *claude*--settings*) ;;
    *) continue ;;
  esac
  cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null)
  enc=""
  [ -n "$cwd" ] && enc=$(printf "%s" "$cwd" | tr / -)
  cl_desc="$cl_desc $pid:${cwd:-?}"
  if [ "$nproj" = 1 ] && [ "$enc" = "$proj_only" ]; then
    case "$match" in
      "") match=$pid ;;
      *)  match="$match,$pid" ;;
    esac
  fi
done <<EOF
$(ps -eo pid=,args= 2>/dev/null)
EOF
echo "NPROJ=$nproj"
if [ "$nproj" = 1 ]; then
  echo "PROJ=$proj_only"
  sess_out=""
  set -- $sess_list
  while [ $# -ge 2 ]; do
    if [ "$1" = "$proj_only" ]; then
      case "$sess_out" in
        "") sess_out=$2 ;;
        *)  sess_out="$sess_out,$2" ;;
      esac
    fi
    shift 2
  done
  echo "SESS=$sess_out"
fi
echo "MATCH=$match"
echo "IDENT=projects[$projs ] sessions[$sess_list ] claude_settings[$cl_desc ]"
'

# identify_culprit — run REMOTE_IDENTIFY, parse, set:
#   culprit_pid culprit_proj culprit_sid culprit_ok
# culprit_ok=1 only when exactly one project dir is active AND exactly one
# claude --settings process has that cwd. Ambiguity is logged and (once per
# distinct identification) notified; it is never a kill trigger.
identify_culprit() {
  _id_out=$(ssh -p "$PORT" -o BatchMode=yes -o ConnectTimeout=5 \
            "$SSH_USER@$HOST" "$REMOTE_IDENTIFY" 2>/dev/null) || {
    logline "$1 IDENTIFY ssh probe failed (container unreachable?) — culprit unknown this round"
    culprit_pid=""
    culprit_ok=0
    return 1
  }
  _id_nproj=$(printf '%s\n' "$_id_out" | sed -n 's/^NPROJ=//p')
  _id_proj=$(printf '%s\n' "$_id_out" | sed -n 's/^PROJ=//p')
  _id_sess=$(printf '%s\n' "$_id_out" | sed -n 's/^SESS=//p')
  _id_match=$(printf '%s\n' "$_id_out" | sed -n 's/^MATCH=//p')
  _id_ident=$(printf '%s\n' "$_id_out" | sed -n 's/^IDENT=//p')

  culprit_pid=""
  culprit_proj="$_id_proj"
  culprit_sid="$_id_sess"
  culprit_ok=0
  case "$_id_match" in
    ""|*,*) culprit_ok=0 ;;   # no match, or several: ambiguous / no culprit
    *)       culprit_pid=$_id_match; culprit_ok=1 ;;
  esac
  [ -n "$culprit_sid" ] || culprit_sid="?"

  logline "$1 IDENTIFY nproj=$_id_nproj proj=$_id_proj sess=$_id_sess match=${_id_match:-none}"

  # Ambiguous with real activity: notify the identification list once per
  # distinct result, and take no kill action.
  if [ "$culprit_ok" = 0 ] && [ "$_id_nproj" -ge 1 ] 2>/dev/null; then
    if [ "$_id_ident" != "$last_ident_notify" ]; then
      last_ident_notify="$_id_ident"
      notify "cmux tunnel storm" "culprit ambiguous, no kill: $_id_ident"
    fi
  fi
  return 0
}

# --- ladder step 4: kill the culprit ----------------------------------------
# Called ONLY with all guards verified by the caller. Re-verifies the far-side
# pid one last time (it may have exited or been replaced between identify and
# kill): it must still be a claude --settings process and must NOT match the
# daemon pattern (--headless). SIGTERM only — the session transcript survives
# and the user resumes with claude --resume <session-id>.

try_kill_culprit() {
  _k_res="SSHFAIL"
  if [ "${DRY_RUN:-0}" = 1 ]; then
    logline "$1 KILL dry-run: would kill -TERM $culprit_pid ($culprit_proj/$culprit_sid) in container"
    return 0
  fi
  _k_res=$(ssh -p "$PORT" -o BatchMode=yes -o ConnectTimeout=5 "$SSH_USER@$HOST" \
    "args=\$(ps -p $culprit_pid -o args= 2>/dev/null); \
     case \"\$args\" in \
       *claude*--settings*) \
         case \"\$args\" in \
           *--headless*) echo SKIP_DAEMON ;; \
           *) if kill -TERM $culprit_pid 2>/dev/null; then echo KILLED; else echo KILLFAIL; fi ;; \
         esac ;; \
       *) echo SKIP_GONE ;; \
     esac" 2>/dev/null) || _k_res="SSHFAIL"

  case "$_k_res" in
    KILLED)
      logline "$1 KILL sent SIGTERM pid=$culprit_pid proj=$culprit_proj sess=$culprit_sid"
      notify "cmux tunnel storm" "culprit pid $culprit_pid terminated — resume the session with claude --resume $culprit_sid"
      ;;
    SKIP_GONE)
      logline "$1 KILL skipped: pid $culprit_pid is no longer a claude --settings process"
      ;;
    SKIP_DAEMON)
      logline "$1 KILL refused: pid $culprit_pid matches the daemon pattern (--headless) — never a kill target"
      ;;
    *)
      logline "$1 KILL failed for pid $culprit_pid: $_k_res"
      ;;
  esac
  return 0
}

# --- hang report watch -------------------------------------------------------
# The cmux app writes main-thread hang reports to HANG_DIR. Each sample, look
# at the newest mtime there; a new/changed entry logs one line and fires one
# notification. First sample initializes silently (old hang files must not
# page anyone at startup).

check_hang() {
  [ -d "$HANG_DIR" ] || return 0
  _h_new=$(ls -t "$HANG_DIR" 2>/dev/null | head -1)
  [ -n "$_h_new" ] || return 0
  _h_key="$_h_new $(stat -f %m "$HANG_DIR/$_h_new" 2>/dev/null)"
  if [ -z "$prev_hang" ]; then
    logline "$1 HANG watch initialized: newest=$_h_new"
  elif [ "$_h_key" != "$prev_hang" ]; then
    logline "$1 HANG new hang report: $_h_new"
    notify "cmux tunnel watchdog" "cmux app hang recorded: $_h_new"
  fi
  prev_hang="$_h_key"
  return 0
}

# Test hook: if this file is SOURCED (not executed), stop here so a harness
# can call storm_push/storm_count/identify_culprit without starting the loop.
(return 0 2>/dev/null) && return 0

# --- arguments --------------------------------------------------------------

usage() {
  cat <<'EOF'
usage: tunnel-watchdog.sh [--dry-run] [--once] [--help]

Passive monitor + self-healing watchdog for the cmux -> k8s dev-container
SSH tunnel. Samples every 30s (same log/format as /tmp/cmux-tunnel-monitor.sh),
detects ssh-child restart storms, and runs a fail-soft response ladder:
notify, reap zombie carriers + stale control sockets, identify the culprit
session container-side, and (only when unambiguous, persistent, enabled and
off cooldown) SIGTERM the culprit claude pid.

  --dry-run   print every action/log line (prefixed DRY), mutate nothing
  --once      take exactly one sample and exit
  --help      this help
EOF
}

DRY_RUN=0
ONCE=0
for _arg in "$@"; do
  case "$_arg" in
    --dry-run) DRY_RUN=1 ;;
    --once)    ONCE=1 ;;
    --help)    usage; exit 0 ;;
    *)
      printf 'tunnel-watchdog: unknown option: %s\n' "$_arg" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# --- state -------------------------------------------------------------------
# All state is scalars or a self-pruning event list — nothing grows without
# bound over 24h+, no fds are held between samples.

prev_child=""
prev_route=""
EVENTS=""                    # CHILD_CHANGE epochs inside the rolling window
storm_active=0
storm_start=0                # epoch of storm detection
storm_continuing=0           # a CHILD_CHANGE seen while storm_active=1
last_reap=0                  # epoch of last reap attempt (cooldown anchor)
last_kill=0                  # epoch of last culprit kill (cooldown anchor)
prev_hang=""                 # "newest-name mtime" of the hang dir
last_ident_notify=""         # last ambiguity notification, to avoid spam
culprit_pid=""
culprit_proj=""
culprit_sid=""
culprit_ok=0

# --- main loop ----------------------------------------------------------------

while :; do
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  now=$(date +%s)

  # --- sampling (identical logic + line format to /tmp/cmux-tunnel-monitor.sh)

  # carrier = the cmux-tui process whose argv is the remote-ssh carrier
  carrier=""
  for _p in $(pgrep -x cmux-tui 2>/dev/null); do
    case "$(ps -o args= -p "$_p" 2>/dev/null)" in
      *"remote ssh"*) carrier=$_p ;;
    esac
  done
  child=""
  [ -n "$carrier" ] && child=$(pgrep -P "$carrier" 2>/dev/null | head -1)

  # fresh probe: own TCP connection, 4s cap. FAIL means new connections
  # cannot be established even if the carrier existing tunnel is alive.
  rtt=$(/usr/bin/time -p ssh -p "$PORT" -o BatchMode=yes -o ConnectTimeout=4 \
        "$SSH_USER@$HOST" 'true' 2>&1 | awk '/^real/{print $2}')
  [ -z "$rtt" ] && rtt=FAIL

  # en7 link state (RUNNING flag) + cumulative I/O errors
  en7_active=$(ifconfig en7 2>/dev/null | grep -c "status: active")
  en7_err=$(netstat -ib -I en7 2>/dev/null | awk 'NR==2{print $6+$9}')

  route=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')

  changed=0
  anom=""
  if [ -n "$prev_child" ] && [ "$child" != "$prev_child" ]; then
    anom="$anom CHILD_CHANGE(${prev_child}->${child})"
    changed=1
  fi
  [ "$rtt" = "FAIL" ] && anom="$anom PROBE_FAIL"
  [ "$en7_active" = "0" ] && anom="$anom EN7_DOWN"
  if [ -n "$prev_route" ] && [ "$route" != "$prev_route" ]; then
    anom="$anom ROUTE_CHANGE(${prev_route}->${route})"
  fi

  logline "$ts carrier=$carrier child=$child probe=${rtt}s en7active=$en7_active en7err=$en7_err route=$route$anom"

  # --- storm detection -------------------------------------------------------
  # 3+ CHILD_CHANGE events in a 10-minute rolling window. The threshold is
  # what filters the single change every attach/detach produces.

  EVENTS=$(storm_push "$EVENTS" "$([ "$changed" = 1 ] && printf '%s' "$now")" "$now")
  _cnt=$(storm_count "$EVENTS")
  if [ "$_cnt" -ge "$STORM_THRESHOLD" ]; then
    if [ "$storm_active" != 1 ]; then
      storm_active=1
      storm_start=$now
      storm_continuing=0
      logline "$ts STORM_DETECTED $_cnt CHILD_CHANGE events in ${STORM_WINDOW_MIN}min (threshold $STORM_THRESHOLD) — entering response ladder"
      notify "cmux tunnel storm" "ssh child restarted $_cnt times in ${STORM_WINDOW_MIN}min — reaping stale artifacts, identifying culprit"
    else
      # condition (a) for a kill: churn observed while already in storm state
      storm_continuing=1
    fi
  elif [ "$storm_active" = 1 ]; then
    storm_active=0
    storm_continuing=0
    logline "$ts STORM_CLEARED window dropped to $_cnt event(s)"
  fi

  # --- response ladder (storm active only) ----------------------------------

  if [ "$storm_active" = 1 ]; then
    # step 2: reap stale artifacts, at most once per REAP_COOLDOWN
    if [ $((now - last_reap)) -ge "$REAP_COOLDOWN" ]; then
      last_reap=$now
      reap_artifacts "$ts"
    fi

    # step 3: identify the culprit container-side (read-only, every sample —
    # the probe above already opens an ssh per 30s; this changes nothing)
    identify_culprit "$ts"

    # step 4: kill, only when ALL guards hold:
    #   KILL_ENABLED, churn ongoing in storm state (a), storm persisted
    #   >= KILL_PERSIST_MIN (b), culprit unambiguous (c), kill cooldown.
    if [ "$KILL_ENABLED" = "true" ] &&
       [ "$storm_continuing" = 1 ] &&
       [ $((now - storm_start)) -ge $((KILL_PERSIST_MIN * 60)) ] &&
       [ "$culprit_ok" = 1 ] &&
       [ $((now - last_kill)) -ge "$KILL_COOLDOWN" ]; then
      logline "$ts KILL_CONDITIONS_MET storm=${KILL_PERSIST_MIN}min+ continuing, culprit=$culprit_pid ($culprit_proj/$culprit_sid)"
      notify "cmux tunnel storm" "killing culprit session $culprit_proj/$culprit_sid pid $culprit_pid — transcript preserved, resume with claude --resume $culprit_sid"
      try_kill_culprit "$ts"
      last_kill=$now
      storm_continuing=0
    fi
  fi

  # --- hang report watch -----------------------------------------------------

  check_hang "$ts"

  # --- self-trim: past 2MB keep the newest 1MB (write-through preserves inode)

  if [ "$DRY_RUN" != 1 ]; then
    _size=$(wc -c < "$LOG" 2>/dev/null || echo 0)
    if [ "$_size" -gt "$LOG_MAX" ]; then
      tail -c "$LOG_TRIM" "$LOG" > "$LOG.trim" 2>/dev/null && \
        cat "$LOG.trim" > "$LOG" 2>/dev/null
      rm -f "$LOG.trim" 2>/dev/null
    fi
  fi

  prev_child=$child
  prev_route=$route

  [ "$ONCE" = 1 ] && break
  sleep "$SAMPLE_INTERVAL"
done

exit 0