#!/usr/bin/env bash
#
# test-sandbox-reconnect.sh — PATH-shim regression test for
# k8s/sandbox-reconnect.sh, built around the third health state it grew: an
# [ssh:error] workspace whose carrier is still alive.
#
# How the machine is faked
# ------------------------
# The script takes cmux from `command -v cmux` and ssh/kubectl/nc from PATH,
# so a temp dir of shims in front of PATH replaces the whole world:
#
#   cmux      serves a canned `workspace list` fixture, logs every
#             `workspace close`, and for `ssh` logs the attach and spawns a
#             carrier of its own — so step 8's verification finds one.
#   ssh       the auth probe / manifest fetch (argv carries BatchMode=yes)
#             exits 0. Anything else is a carrier's tunnel child, and it
#             becomes `exec -a ssh /bin/sleep 300` so ps shows argv[0]
#             "ssh" — the basename scan_carriers greps for. (A plain shell
#             script would show as "/bin/sh .../ssh ..." and never count.
#             `exec -a` is a bashism that works because the mac's /bin/sh
#             is bash in sh-mode; under dash on Linux it would fail
#             silently. Mac-targeted test — that is fine.)
#   kubectl   prints one pod row;   nc exits 0;   ssh-keygen logs and exits 0.
#   cmux-tui  the carrier. Invoked as
#             `cmux-tui remote ssh <dest> ... ControlPath=<path>` so its
#             command line holds exactly the substrings scan_carriers greps
#             out of ps. Its ssh child is a real process: kill the child and
#             the carrier idles on as a zombie — the state step 5 reaps.
#
# $HOME is a temp dir as well, so the ~/.cmux/ssh socket GC has something to
# work on: a `deadhash` file no carrier claims, plus one file per carrier's
# ControlPath — those must survive while their carrier is live.
#
# The script under test runs against `--host fake-dev.invalid`, not its own
# default 10.10.111.139. On a mac that has a real cmux sandbox connected, the
# real carrier's argv matches scan_carriers' patterns too, and every scenario
# would silently start out "already connected" — see the HOST comment below.
# Each scenario kills the carriers the previous one left behind first.
#
# Scenarios
#   A  [ssh:error] + a phantom [ssh:connected] sibling, the carrier behind
#      the errored one       -> errored closed, carrier reaped, RE-ATTACHED
#   B  [ssh:connected], no carrier           -> close-all + attach (as today)
#   C  [ssh:connected] + carrier             -> "already connected", nothing closed
#   D  [ssh:error] + [ssh:connected], each with its own carrier
#                             -> errored closed, healthy carrier kept, NOT re-attached
#   E  A's state under --dry-run -> every decision printed, nothing mutated, and
#      the printed decisions are the ones a REAL run would make (the state
#      cannot leave a survivor, so the re-attach is real)
#   F  D's state under --dry-run -> the same honesty in the other direction: a
#      healthy carrier provably survives the close, so the dry run stops at
#      "still connected" and prints no close-remaining and no attach
#
# No --resume anywhere: that path needs jq and a manifest over ssh. Each
# scenario's script run sits behind a 60s watchdog, so a hang fails the
# scenario instead of wedging the suite.
#
# Known coverage gap, deliberately left open until the suite is next touched:
#   - the settle guard's slow-death path is never exercised. The fake `close`
#     kills the ssh child instantly, so attempt 1 of the retry loop always
#     sees dying >= 1 and the `[ dying -gt 0 ]` guard is never load-bearing.
#     Covering it needs a carrier that ignores the TERM and loses its child
#     only after a few seconds.
#   - the close-FAILURE path is never exercised either: the fake cmux always
#     succeeds, so the `else` branch of cmux_close — including the CLOSE_ERR
#     text it collects — has no test. Covering it needs a ref the fake cmux
#     refuses to close.
# Both are reachable from a single fixture each; neither is asserted today.
#
# Usage: k8s/test-sandbox-reconnect.sh [-k]     (-k keeps the temp dirs)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/sandbox-reconnect.sh"

# The destination. The fake carriers must carry it in their argv or
# scan_carriers' destflag never sets — and it must NOT be the real sandbox's
# 10.10.111.139: this machine may well have a live cmux tunnel of its own,
# whose carrier scan_carriers would then count as one of ours. A bogus host
# keeps the two apart, and the script takes it on the command line.
HOST="fake-dev.invalid"
DEST="cmux@$HOST"

KEEP=0
if [ "${1:-}" = "-k" ]; then
  KEEP=1
fi

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/sandbox-reconnect-test.XXXXXX")
SHIM="$ROOT/shim"
STATE="$ROOT/state"
FAKEHOME="$ROOT/home"
SOCKDIR="$FAKEHOME/.cmux/ssh"

PASS=0
FAIL=0

# --- harness ---------------------------------------------------------------

say_ok()  { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
say_bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }

is() {   # $1 label   $2 expected   $3 actual
  if [ "$2" = "$3" ]; then
    say_ok "$1"
  else
    say_bad "$1"
    printf '          expected: [%s]\n          actual:   [%s]\n' "$2" "$3"
  fi
}

has() {   # $1 label   $2 file   $3 ERE
  if grep -Eq -- "$3" "$2" 2>/dev/null; then
    say_ok "$1"
  else
    say_bad "$1  (no line matching /$3/ in $2)"
  fi
}

lacks() {
  if grep -Eq -- "$3" "$2" 2>/dev/null; then
    say_bad "$1  (unexpected line matching /$3/ in $2)"
  else
    say_ok "$1"
  fi
}

count() {   # lines in a file; 0 when it is empty or missing
  [ -f "$1" ] || { printf '0\n'; return; }
  wc -l < "$1" | tr -d '[:space:]'
}

# Liveness that survives zombies: `kill -0` answers for a not-yet-reaped
# child, so the process state has to be checked as well.
alive() {
  local st
  st=$(ps -o stat= -p "$1" 2>/dev/null)
  st="${st#"${st%%[![:space:]]*}"}"
  [ -n "$st" ] || return 1
  case "$st" in
    Z*) return 1 ;;
    *) return 0 ;;
  esac
}

is_alive() {   # $1 label   $2 pid   $3 expected: alive|dead
  if alive "$2"; then got=alive; else got=dead; fi
  is "$1" "$3" "$got"
}

gone() {   # $1 label   $2 path
  if [ ! -e "$2" ]; then
    say_ok "$1"
  else
    say_bad "$1  (still there: $2)"
  fi
}

# Run the script under test behind a watchdog. A hang — a carrier holding the
# attach pipe open, say — must fail its scenario instead of wedging the whole
# suite. `alive` skips zombies, so the poll ends as soon as the child exits
# and `wait` then collects its real status.
run_script() {
  HUNG=0
  ( "$SCRIPT" "$@" > "$OUT" 2>&1 ) &
  job=$!
  waited=0
  while alive "$job"; do
    sleep 1
    waited=$((waited + 1))
    if [ "$waited" -ge 60 ]; then
      HUNG=1
      kill -TERM "$job" 2>/dev/null
      break
    fi
  done
  wait "$job"
  rc=$?
}

# --- shims -----------------------------------------------------------------

write_shims() {
  mkdir -p "$SHIM" "$STATE" "$SOCKDIR"

  # --- the fake cmux CLI ----------------------------------------------------
  cat > "$SHIM/cmux" <<'SHIM'
#!/bin/sh
# Fake cmux: `workspace list` serves $FAKE_STATE/listing, `workspace close`
# logs the ref and drops the row, `ssh` logs the attach and spawns the tunnel.
SELF=$(cd "$(dirname "$0")" && pwd)
printf '%s\n' "$*" >> "$FAKE_STATE/invoke.log"
case "$1" in
  workspace)
    case "$2" in
      list)
        cat "$FAKE_STATE/listing"
        ;;
      close)
        ref=""
        shift 2
        while [ $# -gt 0 ]; do
          if [ "$1" = "--workspace" ]; then ref=$2; shift 2; else shift; fi
        done
        printf '%s\n' "$ref" >> "$FAKE_STATE/closes.log"
        # Closing a workspace kills its tunnel's ssh child; the carrier itself
        # stays behind as a zombie, exactly like the real cmux does.
        if [ -n "$ref" ] && [ -f "$FAKE_STATE/carrier-$ref" ]; then
          kill "$(cat "$FAKE_STATE/carrier-$ref")" 2>/dev/null || true
        fi
        if [ -s "$FAKE_STATE/listing" ]; then
          grep -v -- "$ref" "$FAKE_STATE/listing" > "$FAKE_STATE/listing.new" || :
          mv "$FAKE_STATE/listing.new" "$FAKE_STATE/listing"
        fi
        ;;
    esac
    ;;
  ssh)
    printf '%s\n' "$*" >> "$FAKE_STATE/attach.log"
    printf 'OK workspace:1000060099 surface:1\n'
    # The tunnel it just created gets a carrier of its own, so step 8 of the
    # script finds a live carrier with an ssh child.
    # >/dev/null is not cosmetic: the script under test captures this call in
    # $(...), and a carrier that inherits the pipe keeps it open forever — the
    # command substitution never sees EOF and the script hangs on the attach.
    FAKE_LABEL=attach FAKE_SSH="$SELF/ssh" "$SELF/cmux-tui" \
      remote ssh "$FAKE_DEST" --ssh-arg -o --ssh-arg ControlPath="$SOCKDIR/attach" \
      >/dev/null 2>&1 &
    ;;
esac
SHIM

  # --- the fake ssh ---------------------------------------------------------
  cat > "$SHIM/ssh" <<'SHIM'
#!/bin/sh
# Probe / manifest fetch: exit 0. Tunnel child of a carrier: idle as a
# process whose argv[0] is literally "ssh".
case " $* " in
  *" BatchMode=yes "*) exit 0 ;;
esac
exec -a ssh /bin/sleep 300
SHIM

  # --- the fake carrier -----------------------------------------------------
  cat > "$SHIM/cmux-tui" <<'SHIM'
#!/bin/sh
# Fake cmux-tui carrier. Its command line (which is all ps shows) must contain
# "cmux-tui remote ssh <dest>" and end with a ControlPath=... token.
# FAKE_NO_CHILD=1 leaves it with no ssh child: a zombie carrier.
: "${FAKE_LABEL:?FAKE_LABEL not set}"
: "${FAKE_SSH:?FAKE_SSH not set}"

kill_and_forget() {
  if [ -n "$kid" ]; then
    kill "$kid" 2>/dev/null
  fi
  if [ -n "$park" ]; then
    kill "$park" 2>/dev/null
  fi
  rm -f "$FAKE_STATE/pid-$FAKE_LABEL" "$FAKE_STATE/kid-$FAKE_LABEL"
  exit 0
}

kid=""
park=""
if [ "${FAKE_NO_CHILD:-0}" != "1" ]; then
  "$FAKE_SSH" -N "$FAKE_DEST" &
  kid=$!
fi
printf '%s\n' "$$" > "$FAKE_STATE/pid-$FAKE_LABEL"
printf '%s\n' "$kid" > "$FAKE_STATE/kid-$FAKE_LABEL"
trap kill_and_forget TERM INT
if [ -n "$kid" ]; then
  wait "$kid"
fi
# A real carrier does not exit when its ssh child does — it idles, and that
# is precisely the zombie state the script under test reaps. The park sleep is
# a *background* job so `wait` stays a builtin: a trapped signal interrupts it
# at once instead of after the sleep ends.
sleep 300 &
park=$!
wait "$park"
SHIM

  # --- the soft guards ------------------------------------------------------
  cat > "$SHIM/kubectl" <<'SHIM'
#!/bin/sh
printf 'cmux-dev-0   1/1   Running   0   3d4h   10.10.111.139   node-1\n'
SHIM

  cat > "$SHIM/nc" <<'SHIM'
#!/bin/sh
exit 0
SHIM

  cat > "$SHIM/ssh-keygen" <<'SHIM'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_STATE/keygen.log"
exit 0
SHIM

  chmod +x "$SHIM"/*
}

# --- fake carrier plumbing --------------------------------------------------

# Launch one carrier. $3 = 1 leaves it without an ssh child (a zombie).
# The pid files it writes are removed again when the script under test reaps
# it, so the scenarios copy the pids out before running anything.
launch_carrier() {
  local i=0
  FAKE_LABEL="$1" FAKE_SSH="$SHIM/ssh" FAKE_NO_CHILD="${3:-0}" \
    "$SHIM/cmux-tui" remote ssh "$DEST" \
    --ssh-arg -o --ssh-arg ControlPath="$2" >/dev/null 2>&1 &
  printf '%s\n' "$!" >> "$ROOT/carrier-pids"
  touch "$2"        # the ControlPath file the socket GC will look at
  while [ ! -s "$STATE/pid-$1" ] \
     || { [ "${3:-0}" != 1 ] && [ ! -s "$STATE/kid-$1" ]; }; do
    sleep 0.2
    i=$((i + 1))
    [ "$i" -lt 50 ] || break
  done
  CAR_PID=$(cat "$STATE/pid-$1")
  CAR_KID=$(cat "$STATE/kid-$1")
}

reset_state() {
  # Kill the carriers the previous scenario left behind — the fake cmux's
  # attach carrier in particular — or scan_carriers counts them as this
  # scenario's and every scenario after A silently turns into
  # "already connected". Their trap removes the pid files it was given.
  local f pid
  for f in "$STATE"/pid-*; do
    [ -s "$f" ] || continue
    kill -TERM "$(cat "$f")" 2>/dev/null || true
  done
  sleep 0.5
  for f in "$STATE"/pid-*; do
    [ -s "$f" ] || continue
    kill -KILL "$(cat "$f")" 2>/dev/null || true
  done
  : > "$STATE/invoke.log"
  : > "$STATE/closes.log"
  : > "$STATE/attach.log"
  rm -f "$STATE"/carrier-* "$STATE"/pid-* "$STATE"/kid-* "$STATE"/listing.new
  rm -f "$SOCKDIR"/*
  printf 'leftover\n' > "$SOCKDIR/deadhash"
}

# --- scenarios --------------------------------------------------------------

scenario_A() {
  OUT="$ROOT/A.out"
  printf '\n=== A  errored workspace + phantom sibling -> re-attach ===\n'
  reset_state
  cat > "$STATE/listing" <<'EOF'
Workspaces:
* workspace:1000060009  cmux-dev (k8s)  [ssh:error]  [selected]
  workspace:1000060010  cmux-dev (k8s)  [ssh:connected]
  workspace:1000060013  cmux-dev (k8s) copy  [ssh:connected]
  workspace:1000060014  Commit and push to main  [selected]
EOF
  launch_carrier err "$SOCKDIR/aaa"
  PID_ERR=$(cat "$STATE/pid-err")
  printf '%s\n' "$CAR_KID" > "$STATE/carrier-workspace:1000060009"

  run_script --host "$HOST"
  sleep 0.5

  is "A exits 0" 0 "$rc"
  is "A did not trip the 60s watchdog" 0 "$HUNG"
  has "A opens with the errored-pass note" "$OUT" '^note: 1 live carrier'
  is "A closed the errored ref first, then the phantom" \
    "workspace:1000060009 workspace:1000060010" \
    "$(tr '\n' ' ' < "$STATE/closes.log" | sed -E 's/ +$//')"
  lacks "A did not take the already-connected exit" "$OUT" '^already connected'
  has "A fell through to a re-attach" "$OUT" '^note: no healthy carrier left'
  has "A attached" "$OUT" '^attached OK workspace:1000060099 surface:1'
  has "A verified the new carrier" "$OUT" '^carrier [0-9]+ has ssh child [0-9]+'
  is "A reaped the errored carrier" dead "$(alive "$PID_ERR" && echo alive || echo dead)"
  is "A's attach carrier is alive" alive \
    "$(alive "$(cat "$STATE/pid-attach")" && echo alive || echo dead)"
  gone "A unlinked the stale socket" "$SOCKDIR/deadhash"
}

scenario_B() {
  OUT="$ROOT/B.out"
  printf '\n=== B  phantom workspace, no carrier -> close-all + attach ===\n'
  reset_state
  cat > "$STATE/listing" <<'EOF'
Workspaces:
* workspace:1000060020  cmux-dev (k8s)  [ssh:connected]  [selected]
  workspace:1000060014  Commit and push to main  [selected]
EOF

  run_script --host "$HOST"
  sleep 0.5

  is "B exits 0" 0 "$rc"
  is "B did not trip the 60s watchdog" 0 "$HUNG"
  is "B closed the one phantom ref" "workspace:1000060020" \
    "$(tr '\n' ' ' < "$STATE/closes.log" | sed -E 's/ +$//')"
  lacks "B did not announce an errored pass" "$OUT" '^note: [0-9]+ live carrier'
  is "B attached once" 1 "$(count "$STATE/attach.log")"
  has "B attached" "$OUT" '^attached OK workspace:1000060099 surface:1'
  gone "B unlinked the stale socket" "$SOCKDIR/deadhash"
}

scenario_C() {
  OUT="$ROOT/C.out"
  printf '\n=== C  healthy workspace + carrier -> already connected ===\n'
  reset_state
  cat > "$STATE/listing" <<'EOF'
Workspaces:
* workspace:1000060030  cmux-dev (k8s)  [ssh:connected]  [selected]
EOF
  launch_carrier healthy "$SOCKDIR/bbb"

  run_script --host "$HOST"

  is "C exits 0" 0 "$rc"
  is "C did not trip the 60s watchdog" 0 "$HUNG"
  has "C reported the early exit" "$OUT" '^already connected: 1 live carrier'
  has "C says it re-attached nothing" "$OUT" 'not re-attached'
  is "C closed nothing" 0 "$(count "$STATE/closes.log")"
  is "C attached nothing" 0 "$(count "$STATE/attach.log")"
  is "C's carrier is still alive" alive \
    "$(alive "$CAR_PID" && echo alive || echo dead)"
  is "C's tunnel child is still ssh" "ssh 300" "$(ps -o args= -p "$CAR_KID" | sed -E 's/^ +//')"
  is "C kept the healthy carrier's socket file" 1 \
    "$([ -e "$SOCKDIR/bbb" ] && echo 1 || echo 0)"
}

scenario_D() {
  OUT="$ROOT/D.out"
  printf '\n=== D  errored + healthy sibling, each with a carrier -> no re-attach ===\n'
  reset_state
  cat > "$STATE/listing" <<'EOF'
Workspaces:
* workspace:1000060040  cmux-dev (k8s)  [ssh:error]  [selected]
  workspace:1000060041  cmux-dev (k8s)  [ssh:connected]
EOF
  launch_carrier errA "$SOCKDIR/aaa"
  launch_carrier healthyB "$SOCKDIR/bbb"
  PID_ERRA=$(cat "$STATE/pid-errA")
  PID_HEALTHY=$(cat "$STATE/pid-healthyB")
  KID_HEALTHY=$(cat "$STATE/kid-healthyB")
  # Closing the errored workspace kills *its* tunnel child, not the healthy
  # carrier's — the fake cmux looks the victim up by ref.
  printf '%s\n' "$(cat "$STATE/kid-errA")" > "$STATE/carrier-workspace:1000060040"

  run_script --host "$HOST"
  sleep 0.5

  is "D exits 0" 0 "$rc"
  is "D did not trip the 60s watchdog" 0 "$HUNG"
  has "D opened with the errored-pass note" "$OUT" '^note: 2 live carrier'
  is "D closed only the errored ref" "workspace:1000060040" \
    "$(tr '\n' ' ' < "$STATE/closes.log" | sed -E 's/ +$//')"
  has "D reported still connected" "$OUT" '^still connected: 1 live carrier'
  lacks "D did not re-attach" "$OUT" '^attached OK'
  is "D attached nothing" 0 "$(count "$STATE/attach.log")"
  is_alive "D reaped the errored carrier" "$PID_ERRA" dead
  is_alive "D kept the healthy carrier" "$PID_HEALTHY" alive
  is "D's healthy tunnel is intact" "ssh 300" \
    "$(ps -o args= -p "$KID_HEALTHY" | sed -E 's/^ +//')"
  gone "D unlinked the socket of the reaped carrier" "$SOCKDIR/aaa"
  gone "D unlinked the stale socket" "$SOCKDIR/deadhash"
  is "D kept the healthy carrier's socket file" 1 \
    "$([ -e "$SOCKDIR/bbb" ] && echo 1 || echo 0)"
}

scenario_E() {
  OUT="$ROOT/E.out"
  printf '\n=== E  state of A, under --dry-run -> decisions only ===\n'
  reset_state
  cat > "$STATE/listing" <<'EOF'
Workspaces:
* workspace:1000060050  cmux-dev (k8s)  [ssh:error]  [selected]
  workspace:1000060051  cmux-dev (k8s)  [ssh:connected]
EOF
  # A's state: the carrier behind the errored workspace, a phantom sibling
  # with none, and a zombie carrier left over from before. One live carrier
  # against one errored workspace, so the close cannot leave a survivor and
  # the decisions below are the ones a REAL run would make.
  launch_carrier errE "$SOCKDIR/aaa"
  launch_carrier leftover "$SOCKDIR/ccc" 1
  PID_ERRE=$(cat "$STATE/pid-errE")
  PID_LEFT=$(cat "$STATE/pid-leftover")

  run_script --host "$HOST" --dry-run

  is "E exits 0" 0 "$rc"
  is "E did not trip the 60s watchdog" 0 "$HUNG"
  has "E printed the errored-pass note" "$OUT" '^note: 1 live carrier'
  has "E printed the fall-through note" "$OUT" '^note: dry run — the errored workspace'
  lacks "E did not stop at still-connected" "$OUT" '^note: dry run — [0-9]+ live carrier'
  is "E closed nothing for real" 0 "$(count "$STATE/closes.log")"
  is "E printed both closes" 2 "$(grep -c 'workspace close' "$OUT")"
  has "E tagged the errored close" "$OUT" \
    '^DRY: .* workspace close --workspace "workspace:1000060050" .*errored workspace'
  has "E printed the phantom sibling's close too" "$OUT" \
    '^DRY: .* workspace close --workspace "workspace:1000060051"$'
  has "E printed the zombie kill" "$OUT" '^DRY: kill -TERM [0-9]+'
  has "E printed the socket GC" "$OUT" '^DRY: rm -f .*deadhash'
  has "E printed the attach" "$OUT" '^DRY: .* ssh .*--no-focus'
  lacks "E mutated nothing for real" "$OUT" '^(closed|unlinked|attached) '
  is "E attached nothing for real" 0 "$(count "$STATE/attach.log")"
  is_alive "E mutated no carrier (errored)" "$PID_ERRE" alive
  is_alive "E mutated no carrier (zombie)" "$PID_LEFT" alive
  is "E mutated no socket" 1 "$([ -e "$SOCKDIR/deadhash" ] && echo 1 || echo 0)"
}

scenario_F() {
  OUT="$ROOT/F.out"
  printf '\n=== F  state of D, under --dry-run -> no phantom attach ===\n'
  reset_state
  cat > "$STATE/listing" <<'EOF'
Workspaces:
* workspace:1000060060  cmux-dev (k8s)  [ssh:error]  [selected]
  workspace:1000060061  cmux-dev (k8s)  [ssh:connected]
EOF
  # D's state: BOTH siblings carry a live carrier. Two live carriers against
  # one errored workspace, so a healthy carrier provably survives the close:
  # the real run would stop at "still connected". The dry run must not
  # promise the close-remaining and the attach that go with the other state.
  launch_carrier errF "$SOCKDIR/aaa"
  launch_carrier healthyF "$SOCKDIR/bbb"
  PID_ERRF=$(cat "$STATE/pid-errF")
  PID_HEALTHF=$(cat "$STATE/pid-healthyF")

  run_script --host "$HOST" --dry-run

  is "F exits 0" 0 "$rc"
  is "F did not trip the 60s watchdog" 0 "$HUNG"
  has "F printed the errored-pass note" "$OUT" '^note: 2 live carrier'
  has "F stopped at the survivor caveat" "$OUT" '^note: dry run — 2 live carrier\(s\) but only 1 errored'
  lacks "F printed no fall-through note" "$OUT" '^note: dry run — the errored workspace'
  is "F closed nothing for real" 0 "$(count "$STATE/closes.log")"
  is "F printed only the errored close" 1 "$(grep -c 'workspace close' "$OUT")"
  has "F tagged it as the errored one" "$OUT" \
    '^DRY: .* workspace close --workspace "workspace:1000060060" .*errored workspace'
  lacks "F promised no re-attach" "$OUT" '^DRY: .* ssh .*--no-focus'
  has "F still printed the socket GC" "$OUT" '^DRY: rm -f .*deadhash'
  lacks "F mutated nothing for real" "$OUT" '^(closed|unlinked|attached) '
  is "F attached nothing for real" 0 "$(count "$STATE/attach.log")"
  is_alive "F mutated no carrier (errored)" "$PID_ERRF" alive
  is_alive "F mutated no carrier (healthy)" "$PID_HEALTHF" alive
  is "F mutated no socket" 1 "$([ -e "$SOCKDIR/deadhash" ] && echo 1 || echo 0)"
}

# --- run --------------------------------------------------------------------

[ -x "$SCRIPT" ] || { printf 'not executable: %s\n' "$SCRIPT" >&2; exit 2; }

write_shims
: > "$ROOT/carrier-pids"

export FAKE_STATE="$STATE"
export FAKE_HOME="$FAKEHOME"
export FAKE_DEST="$DEST"
export SOCKDIR
export HOME="$FAKEHOME"
export PATH="$SHIM:$PATH"

cleanup() {
  local pid f
  # carrier-pids holds the ones this test launched; $STATE/pid-* also holds
  # the carrier the fake cmux spawned for an attach.
  for f in "$STATE"/pid-*; do
    [ -s "$f" ] || continue
    kill -TERM "$(cat "$f")" 2>/dev/null || true
  done
  for pid in $(cat "$ROOT/carrier-pids" 2>/dev/null); do
    kill -TERM "$pid" 2>/dev/null || true
  done
  sleep 0.5
  for f in "$STATE"/pid-*; do
    [ -s "$f" ] || continue
    kill -KILL "$(cat "$f")" 2>/dev/null || true
  done
  for pid in $(cat "$ROOT/carrier-pids" 2>/dev/null); do
    kill -KILL "$pid" 2>/dev/null || true
  done
  if [ "$KEEP" -eq 0 ]; then
    rm -rf "$ROOT"
  else
    printf '\n(kept: %s)\n' "$ROOT"
  fi
}
trap cleanup EXIT

printf 'sandbox-reconnect.sh regression test\n'
printf 'script under test: %s\n' "$SCRIPT"

scenario_A
scenario_B
scenario_C
scenario_D
scenario_E
scenario_F

printf '\n--- %s passed, %s failed ---\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0