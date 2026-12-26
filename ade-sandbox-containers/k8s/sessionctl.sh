#!/bin/sh
#
# sessionctl.sh — snapshot what a dev sandbox pod was running, so the pod
# behind it can be replaced and the sessions recovered.
#
# WHERE IT RUNS
#   Delivered by ConfigMap `sandbox-sessionctl` (k8s/sessionctl.yaml), mounted
#   read-only at /opt/sandbox/sessionctl.sh in both statefulsets, and invoked by
#   their preStop hook:
#
#     preStop: exec: ["/bin/sh","-c","/opt/sandbox/sessionctl.sh snapshot || true"]
#
#   A ConfigMap, not a COPY in the Dockerfiles: fixing the resume logic must not
#   need an image rebuild + rollout, and the rollout is the very event this
#   script exists to survive. One file, shared by both statefulsets.
#
#   k8s/sessionctl.yaml holds this file verbatim, indented four spaces, under
#   data.sessionctl.sh. Regenerate it after every edit to this file — see the
#   command in k8s/README.md.
#
# OUTPUT
#   ${HOME}/workspace/.cmux-sandbox/
#     sessions.<epoch>.json   every cmux session snapshot, slurped into one array
#     sessions.<epoch>.list.json  the raw `session list` output the snapshots
#                                 were taken from ([] on the proc backend, which
#                                 has no session list to dump)
#     agents.<epoch>.json     `cmux-tui agent list` ([] on the proc backend)
#     manifest.<epoch>.json   the replay manifest
#     manifest.json           symlink -> the newest manifest.<epoch>.json
#
#   ~/workspace, not $HOME: ~/workspace is the PVC on BOTH pods today. The
#   "$HOME is the PVC" change (subPath: home) is what persists ~/.claude, and a
#   path relative to $HOME would be the first thing to break if that mount ever
#   moved. ~/workspace/.cmux-sandbox is the one location
#   k8s/sandbox-reconnect.sh --resume can rely on.
#
# BACKENDS — selected by binary availability, never by pod name
#   cmux-tui  a cmux-tui binary is reachable (cmux-dev-0, and any pod that ships
#             one). Sessions come from `session list`; terminals from each
#             session's `snapshot`.
#   proc      no cmux-tui (orca-dev-0 ships only `orca` and `orca-ide`). The
#             agent stores under ~/.claude, ~/.codex and
#             ~/.local/share/opencode plus /proc are swept for live sessions.
#
# MANIFEST
#   {"version":1,"pod":"<hostname>","saved_at":"<iso8601>",
#    "backend":"cmux-tui"|"proc","session":{...from session list...},
#    "terminals":[{"id","workspace","cwd","agent","agent_session","argv"}]}
#
#   argv is what the mac side replays:
#     cmux workspace <sel> run --on-exit keep -- <argv...>
#
# FAILURE
#   Never fatal. A failing preStop hook raises a FailedPreStopHook event —
#   survivable but noisy — so every capture step tolerates its own failure and
#   the script exits 0 even when it could only write a partial manifest.
#
# ENV OVERRIDES (for testing; the preStop hook sets neither)
#   SESSIONCTL_OUT          output dir   (default ${HOME}/workspace/.cmux-sandbox)
#   SESSIONCTL_STOP_SERVER  0 skips the `server stop` step (default 1)
#   SESSIONCTL_BUDGET       total capture budget in seconds (default 25)
#   SESSIONCTL_TMO_CALL     per-call timeout for the capture (default 10)
#   SESSIONCTL_LIB_ONLY     1 defines the functions and runs nothing, so the
#                           manifest logic can be exercised on its own:
#                             SESSIONCTL_LIB_ONLY=1 . ./sessionctl.sh

set -eu

# --- configuration ---------------------------------------------------------

# HOME may be unset in a container whose USER comes from the image config, and
# the preStop hook runs without a login shell. Fall back to the passwd entry.
if [ -z "${HOME:-}" ]; then
  HOME=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)
fi
[ -n "${HOME:-}" ] || HOME=/root

OUT="${SESSIONCTL_OUT:-${HOME}/workspace/.cmux-sandbox}"
STOP_SERVER="${SESSIONCTL_STOP_SERVER:-1}"
# Defaults so the file is sane when it is only sourced (see the hook below);
# detect_backend overwrites both when the script actually runs.
BACKEND=${BACKEND:-proc}
CMUX_TUI=${CMUX_TUI:-}

# A preStop hook gets terminationGracePeriodSeconds and then SIGKILL — 30 in the
# cmux statefulset, 60 in orca's. A capture that outran it would be killed
# mid-write, which is the one failure mode that hides its own damage. So the
# capture is bounded twice: every external call gets its own `timeout`, and the
# sweep carries a total budget checked between units of work. 25 is under
# cmux's 30 with room for write_manifest and the `server stop` below it.
BUDGET="${SESSIONCTL_BUDGET:-25}"
TMO_CALL="${SESSIONCTL_TMO_CALL:-10}"
# `server stop` gets its own, smaller budget: it runs after the capture and
# needs to fit inside whatever grace period the capture left.
TMO_STOP="${SESSIONCTL_TMO_STOP:-10}"

# `timeout` is coreutils: it is in both images. Guarded anyway, because a mac
# without coreutils has no `timeout` at all, and the header advertises sourcing
# this file from one. Empty means "run it directly" rather than "skip it" —
# losing the timeout must not lose the capture.
TMO_BIN=$(command -v timeout 2>/dev/null) || TMO_BIN=""

note() { printf 'sessionctl: %s\n' "$*" >&2; }
warn() { printf 'sessionctl: warning: %s\n' "$*" >&2; }

# tmo <seconds> <cmd...> — an external call under a hard timeout.
tmo() {
  _tmo_s=$1
  shift
  if [ -n "$TMO_BIN" ]; then
    "$TMO_BIN" "$_tmo_s" "$@"
  else
    "$@"
  fi
}

# left_budget — seconds left of the capture budget, negative once it is gone.
# One `date` per check; the alternative (reading $SECONDS) is not portable here
# because the file is also sourced into a shell that may not track it usefully.
DEADLINE=$(( $(date +%s) + BUDGET ))
left_budget() {
  printf '%s' "$(( DEADLINE - $(date +%s) ))"
}

# --- small helpers --------------------------------------------------------

# json_norm <file> — cat the file, or `[]` when it is empty/unparsable.
# The cmux CLI writes one JSON result per call; an empty file means the call
# produced nothing, and a manifest built from "" is not valid JSON.
json_norm() {
  if [ -s "$1" ] && jq -e . "$1" >/dev/null 2>&1; then
    cat "$1"
  else
    printf '[]'
  fi
}

# mtime_of <path> — mtime in seconds since the epoch.
# GNU stat wants -c, BSD/macOS wants -f, and the two fail differently rather
# than one of them winning: on a mac `stat -c` errors, and with a bare
# `|| echo 0` every file scores 0, so `sort -rn` ranks them by name instead of
# by mtime and the function silently returns the oldest match. Both forms are
# tried; 0 is the last resort when neither works.
mtime_of() {
  _mo_t=$(stat -c %Y "$1" 2>/dev/null) \
    || _mo_t=$(stat -f %m "$1" 2>/dev/null) \
    || _mo_t=0
  printf '%s' "$_mo_t"
}

# newest_file <dir> <glob> — newest match by mtime; empty when there is none.
newest_file() {
  [ -d "$1" ] || return 0
  find "$1" -type f -name "$2" 2>/dev/null \
    | while IFS= read -r f; do
        printf '%s %s\n' "$(mtime_of "$f")" "$f"
      done \
    | sort -rn \
    | head -n 1 \
    | cut -d' ' -f2-
}

# slug <cwd> — Claude Code's project-directory slug: every "/" becomes "-".
slug() { printf '%s' "$1" | sed 's|/|-|g'; }

# stem_of <path> — basename without extension.
stem_of() {
  b=${1##*/}
  printf '%s' "${b%.jsonl}"
}

# codex_id_of <path> — the session UUID inside a rollout filename:
#   rollout-2026-07-19T00-06-06-019f7932-4859-7252-b254-710821da8507.jsonl
#                  ^^^^^^^^^^^^^^^^^^^^^^ the timestamp is stripped, the rest
#                  is the session id codex resume takes.
#
# The timestamp is matched field by field, not as `[0-9T-]+`. That character
# class is greedy and `-` is in both the timestamp and the UUID: on the name
# above, `[0-9T-]+-` eats through `019f7932-` as well, and `codex resume` is
# handed a truncated id that matches no rollout. Spelled out, the regex stops
# at the last hyphen of the timestamp and leaves the whole UUID intact.
codex_id_of() {
  b=${1##*/}
  printf '%s' "$b" \
    | sed -E -e 's/^rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-//' \
             -e 's/\.jsonl$//'
}

# pids_of <pid> — the pid and its descendants, breadth-first, depth-capped.
# A terminal's foreground pid is often a wrapper (the cmux shim exec's
# `cmux-tui agent claude-wrapper`, which exec's the real claude), so the pid
# that holds the agent session id is not necessarily the terminal's own.
pids_of() {
  _po_seen=" $1 "
  printf '%s\n' "$1"
  _po_level=$1
  _po_depth=0
  while [ -n "$_po_level" ] && [ "$_po_depth" -lt 4 ]; do
    _po_depth=$((_po_depth + 1))
    _po_next=""
    for _po_p in $_po_level; do
      for _po_c in $(cat "/proc/$_po_p/task/$_po_p/children" 2>/dev/null); do
        case "$_po_seen" in
          *" $_po_c "*) continue ;;
        esac
        _po_seen="${_po_seen}${_po_c} "
        _po_next="${_po_next} $_po_c"
      done
    done
    _po_level=${_po_next# }
    [ -n "$_po_level" ] && printf '%s\n' "$_po_level"
  done
  return 0
}

# --- agent resolution -----------------------------------------------------

# base_of <path> — basename, empty-safe.
base_of() {
  [ -n "$1" ] || return 0
  basename "$1" 2>/dev/null || true
}

# pid_names <pid> — every name a process can be recognised by: argv[0], the
# basename of /proc/<pid>/exe, comm, and argv[1] when argv[0] is a shell.
#
# argv[0] alone is not enough. The agent CLIs are symlinks to *.exe / *.js
# files, and a script started through a shebang reports the INTERPRETER as
# argv[0] — `exec claude "$@"` from the shim leaves argv[0] = /bin/sh for a
# script that is really claude. So argv[1] is taken into account when argv[0]
# is a shell, which is what makes the rule below fire for wrapped agents.
pid_names() {
  _pn_p=$1
  _pn_cl=""
  _pn_out=""
  [ -r "/proc/$_pn_p/cmdline" ] || return 0
  _pn_cl=$(tr '\0' '\n' < "/proc/$_pn_p/cmdline" 2>/dev/null) || _pn_cl=""
  _pn_out=$(base_of "$(printf '%s\n' "$_pn_cl" | sed -n 1p)")
  case "$_pn_out" in
    sh|bash|dash|busybox)
      _pn_out="${_pn_out} $(base_of "$(printf '%s\n' "$_pn_cl" | sed -n 2p)")"
      ;;
  esac
  _pn_out="${_pn_out} $(base_of "$(readlink "/proc/$_pn_p/exe" 2>/dev/null)")"
  _pn_out="${_pn_out} $(base_of "$(cat "/proc/$_pn_p/comm" 2>/dev/null)")"
  printf '%s' "$_pn_out"
}

# agent_for <pid> — the agent name the terminal's process tree is running.
agent_for() {
  _af_name=""
  for _af_p in $(pids_of "$1"); do
    for _af_n in $(pid_names "$_af_p"); do
      _af_n=${_af_n%.exe}
      case "$_af_n" in
        claude*)    _af_name=claude;   break ;;
        codex*)     [ -n "$_af_name" ] || _af_name=codex ;;
        opencode*)  [ -n "$_af_name" ] || _af_name=opencode ;;
      esac
    done
    # claude wins outright: it is the only agent with a pid -> session map, so
    # a tree holding both a codex parent and a claude child is a claude tree.
    if [ "$_af_name" = "claude" ]; then
      break
    fi
  done
  printf '%s' "$_af_name"
}

# resolve_session <pid> <cwd> — sets RS_AGENT / RS_SID / RS_LAUNCHER / RS_FLAG.
#
# Priority order:
#   a. ~/.claude/sessions/<pid>.json — Claude Code's own pid -> sessionId map,
#      {"pid":1046,"sessionId":"61692778-...","cwd":"/home/cmux/workspace/..."}.
#      This is the PRIMARY path, not a fallback: when a terminal's cwd is a
#      plain home dir there is no matching slug under ~/.claude/projects at all
#      (a live cmux-dev-0 carries only -home-cmux-workspace-git-ai-shared, no
#      -home-cmux), so the projects scan alone finds nothing for it.
#   b. newest *.jsonl under ~/.claude/projects/<slug>/, slug = cwd with / -> -.
#   c. codex: newest ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl.
#   d. opencode: newest file under ~/.local/share/opencode/storage/.
resolve_session() {
  _rs_pid=$1
  _rs_cwd=$2
  RS_AGENT=""
  RS_SID=""
  RS_LAUNCHER=""
  RS_FLAG=""

  for _rs_p in $(pids_of "$_rs_pid"); do
    _rs_f="$HOME/.claude/sessions/$_rs_p.json"
    [ -f "$_rs_f" ] || continue
    RS_AGENT=claude
    RS_SID=$(jq -r '.sessionId // empty' "$_rs_f" 2>/dev/null) || RS_SID=""
    if [ -n "$RS_SID" ]; then
      break
    fi
  done

  if [ -z "$RS_AGENT" ]; then
    RS_AGENT=$(agent_for "$_rs_pid")
    case "$RS_AGENT" in
      claude)
        _rs_f=$(newest_file "$HOME/.claude/projects/$(slug "$_rs_cwd")" '*.jsonl')
        if [ -n "$_rs_f" ]; then
          RS_SID=$(stem_of "$_rs_f")
        fi
        ;;
      codex)
        _rs_f=$(newest_file "$HOME/.codex/sessions" 'rollout-*.jsonl')
        if [ -n "$_rs_f" ]; then
          RS_SID=$(codex_id_of "$_rs_f")
        fi
        ;;
      opencode)
        _rs_f=$(newest_file "$HOME/.local/share/opencode/storage" '*.json')
        if [ -n "$_rs_f" ]; then
          RS_SID=$(jq -r '.id // empty' "$_rs_f" 2>/dev/null) || RS_SID=""
          if [ -z "$RS_SID" ]; then
            RS_SID=$(stem_of "$_rs_f")
          fi
        fi
        ;;
    esac
  fi

  # Launch via the cmux shim, not the bare binary: ~/.local/share/cmux-tui/shims
  # is not on a plain login shell's PATH, and starting /opt/node/bin/claude
  # directly produces an agent cmux never learns about (the shim is 420 bytes:
  # exec '/home/cmux/.local/bin/cmux-tui' agent claude-wrapper "$@").
  case "$RS_AGENT" in
    claude)
      RS_FLAG=--resume
      if [ -x "$HOME/.local/share/cmux-tui/shims/claude" ]; then
        RS_LAUNCHER="$HOME/.local/share/cmux-tui/shims/claude"
      else
        RS_LAUNCHER=/opt/node/bin/claude
      fi
      ;;
    codex)
      RS_FLAG=resume
      if [ -x "$HOME/.local/share/cmux-tui/shims/codex" ]; then
        RS_LAUNCHER="$HOME/.local/share/cmux-tui/shims/codex"
      else
        RS_LAUNCHER=/opt/node/bin/codex
      fi
      ;;
    opencode)
      RS_FLAG=--session
      RS_LAUNCHER=opencode
      ;;
  esac
}

# term_entry <id> <workspace> <cwd> <agent> <agent_session> <argv-json>
# -> one manifest terminal object on stdout.
term_entry() {
  jq -n \
    --arg id "$1" \
    --arg workspace "$2" \
    --arg cwd "$3" \
    --arg agent "$4" \
    --arg agent_session "$5" \
    --argjson argv "$6" \
    '{id: $id, workspace: $workspace, cwd: $cwd,
      agent: (if $agent == "" then null else $agent end),
      agent_session: (if $agent_session == "" then null else $agent_session end),
      argv: $argv}'
}

# --- socket discovery -----------------------------------------------------

# find_socket — the mux socket of the running server, from any process's
#   --mux-socket argument. Scanned out of /proc/<pid>/cmdline (NUL-split), NOT
#   parsed out of `ps` output: ps truncates long argv at terminal width, which
#   is exactly why the naive approach finds nothing.
find_socket() {
  _fs_sock=""
  for _fs_f in /proc/[0-9]*/cmdline; do
    [ -r "$_fs_f" ] || continue
    _fs_args=$(tr '\0' '\n' < "$_fs_f" 2>/dev/null) || continue
    _fs_prev=""
    # Globbing off for the split below. Word splitting on the newlines is the
    # point, but an unquoted expansion does both splitting AND pathname
    # expansion, so one argument containing `*`, `?` or `[` would expand against
    # the working directory instead of being matched as a string — a process
    # started with `--mux-socket '*[x]'`-style arguments would scramble the
    # scan. set -f disables just the second half.
    #
    # Inside the loop body, not above it: the enclosing /proc glob above MUST
    # expand, and the body runs after that expansion has already happened.
    set -f
    for _fs_a in $_fs_args; do
      case "$_fs_a" in
        --mux-socket=*)
          _fs_sock=${_fs_a#--mux-socket=}
          break
          ;;
      esac
      if [ "$_fs_prev" = "--mux-socket" ] && [ -n "$_fs_a" ]; then
        _fs_sock=$_fs_a
        break
      fi
      _fs_prev=$_fs_a
    done
    set +f
    if [ -n "$_fs_sock" ]; then
      break
    fi
  done
  printf '%s' "$_fs_sock"
}

# --- backend detection ----------------------------------------------------

detect_backend() {
  BACKEND=proc
  CMUX_TUI=""
  for _db_c in "$(command -v cmux-tui 2>/dev/null)" \
              "$HOME/.local/bin/cmux-tui" \
              /home/cmux/.local/bin/cmux-tui \
              /home/orca/.local/bin/cmux-tui; do
    [ -n "$_db_c" ] || continue
    [ -x "$_db_c" ] || continue
    CMUX_TUI=$_db_c
    BACKEND=cmux-tui
    return 0
  done
  return 0
}

# --- backend: cmux-tui ----------------------------------------------------

capture_cmux() {
  SOCK=$(find_socket) || SOCK=""
  if [ -z "$SOCK" ]; then
    SOCK="/tmp/cmux-tui-$(id -u)/cmux.sock"
    note "no --mux-socket found in /proc, falling back to $SOCK"
  fi
  note "backend cmux-tui ($CMUX_TUI), socket $SOCK"

  # 1. session list -> the selectors to snapshot.
  if ! tmo "$TMO_CALL" "$CMUX_TUI" --socket "$SOCK" session list --json \
        > "$TMP/sessions.json" 2>"$TMP/err"; then
    warn "session list failed or timed out: $(head -c 200 "$TMP/err")"
    : > "$TMP/sessions.json"
  fi
  SESSIONS_JSON=$(json_norm "$TMP/sessions.json")
  printf '%s' "$SESSIONS_JSON" > "$OUT/sessions.$EPOCH.list.json"

  # 2. every session's snapshot, concatenated into one JSON array. The syntax is
  #    `session <selector> snapshot` — there is no `session snapshot` form.
  : > "$TMP/snapshots.ndjson"
  printf '%s' "$SESSIONS_JSON" \
    | jq -r '(if type == "array" then . else [.] end)[] | (.name // .id // empty)' 2>/dev/null \
    > "$TMP/selectors.txt" || : > "$TMP/selectors.txt"
  while IFS= read -r sel; do
    [ -n "$sel" ] || continue
    # Budget check per session: the snapshot loop is the unbounded one on a pod
    # with many terminals, and it is the loop that must yield first. Sessions
    # already snapshotted keep their output; the rest are simply absent.
    if [ "$(left_budget)" -le 0 ]; then
      warn "budget of ${BUDGET}s exhausted at session '$sel' — later sessions skipped"
      break
    fi
    if tmo "$TMO_CALL" "$CMUX_TUI" --socket "$SOCK" session "$sel" snapshot --json \
         > "$TMP/snap.json" 2>"$TMP/err"; then
      jq -c '.' "$TMP/snap.json" >> "$TMP/snapshots.ndjson" 2>/dev/null \
        || warn "session $sel: snapshot output was not JSON"
    else
      warn "session $sel snapshot failed: $(head -c 200 "$TMP/err")"
    fi
  done < "$TMP/selectors.txt"
  jq -s '.' "$TMP/snapshots.ndjson" > "$OUT/sessions.$EPOCH.json" 2>/dev/null \
    || printf '[]' > "$OUT/sessions.$EPOCH.json"

  # The `session` field of the manifest: the single session this pod owns.
  printf '%s' "$SESSIONS_JSON" \
    | jq -c '(if type == "array" then .[0] // {} else . end)' 2>/dev/null > "$TMP/session.json" \
    || printf '{}' > "$TMP/session.json"
  [ -s "$TMP/session.json" ] || printf '{}' > "$TMP/session.json"

  # 3. agent state.
  if ! tmo "$TMO_CALL" "$CMUX_TUI" --socket "$SOCK" agent list --json \
       > "$TMP/agents.json" 2>"$TMP/err"; then
    warn "agent list failed or timed out: $(head -c 200 "$TMP/err")"
    : > "$TMP/agents.json"
  fi
  json_norm "$TMP/agents.json" > "$OUT/agents.$EPOCH.json"

  # 4. terminals: every terminal in every snapshot, joined to its workspace name
  #    through tab -> pane -> screen -> workspace.
  : > "$TMP/terminals.ndjson"
  jq -c '
      (if type == "array" then . else [.] end)[] as $s
      | ( $s.workspaces // [] ) as $WS
      | ( $s.panes      // [] ) as $PN
      | ( $s.screens    // [] ) as $SC
      | ( $s.tabs       // [] ) as $TB
      | ( $s.terminals  // [] )[] as $t
      | ([ $TB[] | select(.content_id == $t.id) | .pane_id   ][0]) as $pane
      | ([ $PN[] | select(.id       == $pane)   | .screen_id ][0]) as $screen
      | ([ $SC[] | select(.id       == $screen) | .workspace_id ][0]) as $wsid
      | ([ $WS[] | select(.id       == $wsid)   | .name ][0]) as $name
      | { id: $t.id, cwd: ($t.cwd // ""), workspace: ($name // "") }
    ' "$TMP/snapshots.ndjson" > "$TMP/terms.jsonl" 2>/dev/null || : > "$TMP/terms.jsonl"

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    tid=$(printf '%s' "$line" | jq -r '.id')
    cwd=$(printf '%s' "$line" | jq -r '.cwd')
    wsname=$(printf '%s' "$line" | jq -r '.workspace')
    resolve_session_for_terminal "$tid" "$cwd" "$SOCK" "$wsname"
  done < "$TMP/terms.jsonl"
  [ -s "$TMP/terminals.ndjson" ] || : > "$TMP/terminals.ndjson"
}

# resolve_session_for_terminal <term-id> <cwd> <socket> <workspace>
# -> appends one entry to $TMP/terminals.ndjson
resolve_session_for_terminal() {
  _rt_id=$1
  _rt_cwd=$2
  _rt_sock=$3
  _rt_ws=$4
  # ONE `process show` per terminal, both fields read out of the same cached
  # response. It was two calls — one for .pid, one for .argv — which doubles
  # the per-terminal cost against a 25s budget and, worse, can read two
  # different processes: a terminal that exits and is replaced between the two
  # calls yields a pid and an argv that never belonged to the same program.
  # Rewritten each iteration and consumed within it, so it needs no unique name.
  tmo "$TMO_CALL" "$CMUX_TUI" --socket "$_rt_sock" terminal "$_rt_id" process show --json \
    > "$TMP/proc.json" 2>/dev/null || : > "$TMP/proc.json"
  _rt_pid=$(jq -r '.pid // empty' "$TMP/proc.json" 2>/dev/null) || _rt_pid=""
  _rt_argv=$(jq -c '.argv // []' "$TMP/proc.json" 2>/dev/null) || _rt_argv='[]'
  [ -n "$_rt_pid" ] || _rt_pid=""

  resolve_session "$_rt_pid" "$_rt_cwd"

  if [ -n "$RS_SID" ]; then
    _rt_argv=$(jq -n --arg l "$RS_LAUNCHER" --arg f "$RS_FLAG" --arg s "$RS_SID" \
                  '[$l, $f, $s]')
    term_entry "$_rt_id" "$_rt_ws" "$_rt_cwd" "$RS_AGENT" "$RS_SID" "$_rt_argv" \
      >> "$TMP/terminals.ndjson"
  else
    term_entry "$_rt_id" "$_rt_ws" "$_rt_cwd" "$RS_AGENT" "" "$_rt_argv" \
      >> "$TMP/terminals.ndjson"
  fi
}

# --- backend: proc + agent stores (no cmux-tui) --------------------------

capture_proc() {
  note "backend proc (no cmux-tui reachable): sweeping agent stores + /proc"
  : > "$TMP/terminals.ndjson"
  : > "$TMP/seen.txt"

  for p in /proc/[0-9]*; do
    pid=${p#/proc/}
    [ "$pid" = "$$" ] && continue
    # Budget check per pid. resolve_session shells out to jq once per candidate
    # and pids_of walks up to four levels deep, so this loop is the expensive
    # one on a busy pod; it stops rather than being cut off by the kubelet
    # mid-write. Whatever was found before the stop is a complete manifest.
    if [ "$(left_budget)" -le 0 ]; then
      warn "budget of ${BUDGET}s exhausted mid-sweep — later processes skipped"
      break
    fi
    # Same name-matching rules as the cmux backend: argv[0] / exe / comm, plus
    # argv[1] when argv[0] is a shell (see pid_names).
    agent=""
    for n in $(pid_names "$pid"); do
      n=${n%.exe}
      case "$n" in
        claude*)    agent=claude;   break ;;
        codex*)     [ -n "$agent" ] || agent=codex ;;
        opencode*)  [ -n "$agent" ] || agent=opencode ;;
      esac
    done
    [ -n "$agent" ] || continue
    cwd=$(readlink -f "$p/cwd" 2>/dev/null) || cwd=""
    resolve_session "$pid" "$cwd"
    # Only the agent's own session counts: a child of a `--resume`d process
    # would resolve through the same path and double the entry.
    [ -n "$RS_SID" ] || continue
    case "$RS_AGENT" in
      "$agent") ;;
      *)        continue ;;
    esac
    case " $(cat "$TMP/seen.txt" 2>/dev/null) " in
      *" $RS_SID "*) continue ;;
    esac
    printf '%s %s\n' "$RS_SID" "$RS_AGENT" >> "$TMP/seen.txt"
    argv=$(jq -n --arg l "$RS_LAUNCHER" --arg f "$RS_FLAG" --arg s "$RS_SID" \
                  '[$l, $f, $s]')
    # No cmux terminal id exists on this backend: the id is `proc_<pid>`.
    term_entry "proc_$pid" "" "$cwd" "$RS_AGENT" "$RS_SID" "$argv" \
      >> "$TMP/terminals.ndjson"
  done

  printf '{"name": null, "id": null, "source": "proc"}' > "$TMP/session.json"
  printf '[]' > "$OUT/agents.$EPOCH.json"
}

# --- manifest -------------------------------------------------------------

write_manifest() {
  POD_NAME=$(hostname 2>/dev/null) || POD_NAME=unknown
  [ -n "$POD_NAME" ] || POD_NAME=unknown
  SAVED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  if [ ! -s "$TMP/terminals.ndjson" ]; then
    : > "$TMP/terminals.ndjson"
  fi
  [ -s "$TMP/session.json" ] || printf '{}' > "$TMP/session.json"

  jq -s '.' "$TMP/terminals.ndjson" > "$TMP/terminals.json" 2>/dev/null \
    || printf '[]' > "$TMP/terminals.json"

  # Built in $TMP and moved into place only once jq has produced a whole file.
  #
  # The redirect alone is not enough, because main runs as `main "$@" || _rc=$?`
  # and errexit is therefore suppressed for this entire function: a jq failure
  # (an unparseable session.json passed to --argjson, say) would leave a
  # 0-byte manifest.$EPOCH.json AND still run the ln below, repointing
  # manifest.json from the last good snapshot onto an empty file. The damage is
  # invisible — the old manifest is still there, unreferenced — and it is
  # discovered on the mac, by the one script that needed it. mv is atomic
  # within the directory; the ln only runs if it succeeded.
  if jq -n \
       --arg pod "$POD_NAME" \
       --arg saved "$SAVED_AT" \
       --arg backend "$BACKEND" \
       --argjson session "$(cat "$TMP/session.json")" \
       --argjson terminals "$(cat "$TMP/terminals.json")" \
       '{version: 1, pod: $pod, saved_at: $saved, backend: $backend,
         session: $session, terminals: $terminals}' > "$TMP/manifest.$EPOCH.json" &&
       [ -s "$TMP/manifest.$EPOCH.json" ]; then
    if mv -f "$TMP/manifest.$EPOCH.json" "$OUT/manifest.$EPOCH.json"; then
      ln -sfn "manifest.$EPOCH.json" "$OUT/manifest.json"
      sync
      note "wrote $OUT/manifest.$EPOCH.json"
    else
      warn "manifest written to $TMP but could not be moved into $OUT"
      return 1
    fi
  else
    warn "manifest build failed — keeping the previous manifest.json"
    rm -f "$TMP/manifest.$EPOCH.json"
    return 1
  fi
}

# --- cmux-tui only: stop the server, clear the locks it held -------------

stop_and_clean() {
  sess_name=$(jq -r '.session.name // "cmux"' "$TMP/session.json" 2>/dev/null) || sess_name=cmux
  [ -n "$sess_name" ] || sess_name=cmux
  if [ "$STOP_SERVER" != "0" ]; then
    # A per-call timeout is what stops this hanging the rollout; the `&&` gate
    # is what stops the rm below deleting locks a still-running server holds
    # when the stop fails. Both are load-bearing.
    #
    # The cmux-tui path, not /usr/local/bin/cmux: the latter is a symlink to
    # cmuxd-remote, which has no `server` command at all.
    if tmo "$TMO_STOP" "$CMUX_TUI" --socket "$SOCK" server stop --session "$sess_name" --force; then
      note "server session '$sess_name' stopped"
      # State-dir-global, so it survives on purpose: it is not session-scoped.
      rm -f "$HOME"/.local/state/cmux-tui/sessions/terminal-hosts-*/*.live
      # [ -e ] follows the link and is FALSE for a dangling one — which is
      # exactly what a lock left behind by a SIGKILLed server looks like, so
      # the test alone would skip precisely the stale locks this loop exists to
      # clear. -L catches them.
      for f in "$HOME"/.local/state/cmux-tui/sessions/session-locks/* \
               "$HOME"/.local/state/cmux-tui/sessions/session-locks/.*; do
        [ -L "$f" ] || [ -e "$f" ] || continue
        case "${f##*/}" in
          .|..|.coordinator.lock) continue ;;
        esac
        rm -f "$f"
      done
      # ~/.local/state, not ~/.local/share: the design's share/ path does not
      # exist, and `rm -f` on a non-matching glob silently no-ops.
      rm -f "$HOME"/.local/state/cmux/remote/sessions/*/link.sock
      sync
    else
      warn "server stop failed or timed out — locks left in place"
    fi
  else
    note "SESSIONCTL_STOP_SERVER=0 — server left running"
  fi
}

# --- main -----------------------------------------------------------------

usage() {
  cat <<'EOF'
usage: sessionctl.sh [snapshot]

  snapshot   write the replay manifest for this pod (the default)

Writes ${SESSIONCTL_OUT:-$HOME/workspace/.cmux-sandbox}/{sessions,agents,manifest}.*
EOF
}

main() {
  case "${1:-snapshot}" in
    snapshot) ;;
    -h|--help|help)
      usage
      exit 0
      ;;
    *)
      warn "unknown subcommand: $1"
      usage >&2
      exit 2
      ;;
  esac

  if ! command -v jq >/dev/null 2>&1; then
    warn "jq not found — cannot build a manifest"
    exit 0
  fi

  EPOCH=$(date +%s)
  TMP=$(mktemp -d "${TMPDIR:-/tmp}/sessionctl.XXXXXX")
  mkdir -p "$OUT" || { warn "cannot create $OUT"; rm -rf "$TMP"; exit 0; }

  # Any failure inside capture is survivable by design: a preStop hook that
  # exits non-zero is noisy, not fatal. `main "$@" || rc=$?` also disables the
  # set -e abort inside the whole function, which is what lets a partial
  # manifest still get written.
  detect_backend
  case "$BACKEND" in
    cmux-tui) capture_cmux ;;
    *)        capture_proc ;;
  esac
  # write_manifest reports its own failure and returns non-zero when the
  # manifest never landed; _mr carries that out of the function so the block at
  # the bottom has something to say about it.
  _mr=0
  write_manifest || _mr=1
  if [ "$BACKEND" = "cmux-tui" ]; then
    stop_and_clean
  fi
  rm -rf "$TMP"
  return "$_mr"
}

if [ "${SESSIONCTL_LIB_ONLY:-0}" != "1" ]; then
  _rc=0
  main "$@" || _rc=$?
  # Printed, not propagated: the hook's `|| true` swallows the exit status
  # either way, so the only channel left is the log. This is what turns "the
  # manifest is missing" from a mystery on the mac into one line in the pod's
  # termination output.
  [ "$_rc" -eq 0 ] || note "exited with status $_rc — the manifest may be partial or absent"
  exit 0
fi
