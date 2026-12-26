#!/usr/bin/env bash
#
# sandbox-reconnect.sh — reconnect the cmux-dev k8s sandbox as a cmux workspace.
#
# WHY THIS SCRIPT EXISTS
# ----------------------
# Attaching 10.10.111.139:2222 as the workspace "cmux-dev (k8s)" has been a
# hand procedure for as long as the sandbox has existed (documented step by
# step in the cmux-sandbox-connect skill). Every so often — after every pod
# rollout, every dropped tunnel — the hand procedure starts failing the same
# way:
#
#   Error: SSH authentication requires a terminal.
#   cmux-tui link did not report a socket within the connect timeout.
#
# Two failure classes, one root cause: the workspace badge lies. The
# [ssh:connected] badge in `cmux workspace list` keeps reading "connected"
# for a workspace with nothing behind it — a phantom — and the carrier
# behind a dead workspace leaves its SSH ControlPath unix socket behind in
# ~/.cmux/ssh/. A stale control socket is what makes the next `cmux ssh`
# die with those two messages. And a unix socket cannot be "restored from
# disk": there is nothing to recreate, so the only repair is garbage
# collection — unlink the sockets no live carrier claims.
#
# The badge lies in both directions, and only one direction is safe to
# ignore. Health has three states, and the badge is the whole story in one of
# them:
#
#   healthy  [ssh:connected] + a carrier with an ssh child — the tunnel works;
#   phantom  [ssh:connected] + no carrier at all — the badge is wrong about
#            liveness, so liveness is judged by the carrier, never the badge;
#   errored  [ssh:error] — the in-pod remote daemon died (every pod rollout
#            does this) while the tunnel's ssh child limped on. The carrier
#            count is the signal that lies here: an errored workspace with a
#            live carrier looks exactly like a healthy one.
#
# Trusting the badge only where it says "error" is what fixes the state a pod
# rollout left behind on 2026-12-23: the carrier count read "already
# connected", the errored workspace was never closed, and every re-run
# re-reported the same dead workspace until the user closed it by hand.
#
# So the script does, in order: resolve the cmux binary; confirm the pod and
# the port; verify key auth over the exact path cmux uses (a plain BatchMode
# ssh, NOT `kubectl exec` — sshd builds a session env from a whitelist +
# SetEnv, so exec proves nothing about what an SSH-launched shell sees);
# reap dead same-name workspaces — phantoms by carrier process, errored ones
# by badge, the errored pass running even while carriers count as live — and
# close nothing at all when the destination sits behind a healthy carrier
# alone; kill zombie carriers and GC the sockets they abandoned; attach; and
# verify the new carrier has an ssh child. Idempotent — safe to re-run — and
# --dry-run prints every decision without mutating anything.
#
# --RESUME
# --------
# A pod that goes away without a snapshot loses every terminal it had. The
# preStop hook installed by k8s/cmux-statefulset.yaml and
# k8s/orca-statefulset.yaml runs k8s/sessionctl.sh, which writes
# $HOME/workspace/.cmux-sandbox/manifest.json onto the workspace PVC: for every terminal,
# its workspace name, cwd, agent, agent session id and the argv it was running.
#
# --resume replays that manifest once the connection is back. It reads the
# manifest over the same ssh path the auth probe uses and, for each recorded
# terminal, asks the *sandbox's* cmux-tui to run the recorded argv again:
#
#   cmux-tui workspace <workspace> run --on-exit keep -- <argv...>
#
# The argv are sandbox paths (/home/cmux/.local/share/cmux-tui/shims/claude
# ...), so the relaunch belongs on the far side of the tunnel — a mac terminal
# would not have those binaries. cmux-tui, not cmux: the app's `cmux` CLI has no
# `run` subcommand at all, and the bundled cmux-tui has no session socket of its
# own on the mac, so everything sandbox-side goes through ssh.
#
# Strictly additive: every step is non-fatal. No manifest, no cmux-tui in the
# sandbox, no jq here, or a terminal with no recorded argv is reported and
# skipped, never a die(). Without --resume the script behaves exactly as before.
#
# Supersedes the manual procedure in the cmux-sandbox-connect skill.

set -euo pipefail

# --- defaults ---------------------------------------------------------------

HOST="10.10.111.139"
PORT="2222"
SSH_USER="cmux"
NAME="cmux-dev (k8s)"
NAMESPACE="ade-sandbox"
POD="cmux-dev-0"
SSH_IDENTITY=""
DRY_RUN=0
RESUME=0
# Where sessionctl.sh writes its snapshot on the pod. Must match OUT= at
# sessionctl.sh:73 — ${HOME}/workspace/.cmux-sandbox — which is the workspace
# PVC mounted bare. The second path the fetch below tries, $HOME/.cmux-sandbox,
# is the same directory seen through the subPath: home mount, kept as a
# fallback for a pod where $HOME is the volume and ~/workspace is not a
# separate mount. It is NOT the same string as MANIFEST_DIR: with
# MANIFEST_DIR=".cmux-sandbox" both probes resolve to one path and neither
# matches the writer.
MANIFEST_DIR="workspace/.cmux-sandbox"

DEST="$SSH_USER@$HOST"

usage() {
  cat <<'EOF'
usage: sandbox-reconnect.sh [options]

Reconnects the cmux-dev k8s sandbox as the "cmux-dev (k8s)" cmux workspace.

  --host HOST         sandbox host (default: 10.10.111.139)
  --port PORT         ssh port (default: 2222)
  --user USER         ssh user (default: cmux)
  --name NAME         workspace name (default: "cmux-dev (k8s)")
  --namespace NS      k8s namespace (default: ade-sandbox)
  --pod POD           pod name (default: cmux-dev-0)
  --identity PATH     ssh private key to use, for the auth probe and the
                      cmux ssh attach (default: ssh's own choice)
  --resume            after reconnecting, replay the preStop snapshot that
                      k8s/sessionctl.sh left at
                      $HOME/workspace/.cmux-sandbox/manifest.json on the
                      sandbox: every recorded terminal is relaunched in the
                      sandbox's own workspace with its recorded argv.
                      Non-fatal — a missing manifest is reported, not an error.
  --dry-run           print every command it would run and exit 0
  --help              this help

Every value is overridable; the script never prompts.
EOF
}

# --- helpers ---------------------------------------------------------------

# Everything worth grepping collects here, printed once at the end (and
# flushed even by the failure path, via die).
SUMMARY=""
report() {
  SUMMARY="${SUMMARY}${1}
"
}

print_summary() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '\n--- summary (dry run: nothing was changed) ---\n'
  else
    printf '\n--- summary ---\n'
  fi
  if [ -n "$SUMMARY" ]; then
    printf '%s' "$SUMMARY"
  else
    printf 'clean run: no phantom workspaces, no stale sockets, host key intact\n'
  fi
}

# die() flushes the summary before exiting: when the script fails, the
# closed/unlinked lines it collected so far are exactly the evidence you
# want afterwards — a bare exit swallows them.
die() {
  printf '\nerror: %s\n' "$1" >&2
  if [ -n "$SUMMARY" ]; then
    printf '\n--- summary ---\n' >&2
    printf '%s' "$SUMMARY" >&2
  fi
  exit 1
}

# --- argument parsing -------------------------------------------------------

while [ $# -gt 0 ]; do
  case "$1" in
    --host)
      [ $# -ge 2 ] || die "$1 requires a value"
      HOST="$2"; DEST="$SSH_USER@$HOST"; shift 2 ;;
    --port)
      [ $# -ge 2 ] || die "$1 requires a value"
      PORT="$2"; shift 2 ;;
    --user)
      [ $# -ge 2 ] || die "$1 requires a value"
      SSH_USER="$2"; DEST="$SSH_USER@$HOST"; shift 2 ;;
    --name)
      [ $# -ge 2 ] || die "$1 requires a value"
      NAME="$2"; shift 2 ;;
    --namespace)
      [ $# -ge 2 ] || die "$1 requires a value"
      NAMESPACE="$2"; shift 2 ;;
    --pod)
      [ $# -ge 2 ] || die "$1 requires a value"
      POD="$2"; shift 2 ;;
    --identity)
      [ $# -ge 2 ] || die "$1 requires a value"
      SSH_IDENTITY="$2"; shift 2 ;;
    --resume)    RESUME=1;       shift ;;
    --dry-run)   DRY_RUN=1;      shift ;;
    --help)      usage; exit 0 ;;
    *)
      printf 'sandbox-reconnect: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# --- 1. resolve the cmux binary ---------------------------------------------

if command -v cmux >/dev/null 2>&1; then
  CMUX=$(command -v cmux)
else
  CMUX=/Applications/cmux.app/Contents/Resources/bin/cmux
  if [ ! -x "$CMUX" ]; then
    die "cmux binary not found: tried 'cmux' on PATH, then $CMUX"
  fi
fi

# --- 2. confirm the pod (soft) and the port (hard) --------------------------

if command -v kubectl >/dev/null 2>&1; then
  if pod_row=$(kubectl -n "$NAMESPACE" get pod "$POD" -o wide --no-headers 2>&1); then
    printf 'pod: %s\n' "$pod_row"
  else
    printf 'warning: kubectl check failed, continuing: %s\n' "$pod_row" >&2
  fi
fi

if command -v nc >/dev/null 2>&1; then
  if ! nc -z -G 5 "$HOST" "$PORT"; then
    die "port $PORT on $HOST is closed (nc -z). Is the sandbox pod running and its port reachable from this machine?"
  fi
else
  printf 'warning: nc not found, skipping the port check\n' >&2
fi

# --- 3. verify key auth over the exact path cmux uses -----------------------
# A plain BatchMode ssh goes through the same auth path the cmux tunnel does.
# NOT `kubectl exec`: sshd builds a session env from a whitelist + SetEnv, so
# exec proves nothing about what an SSH-launched shell sees.

ssh_err_file=$(mktemp "${TMPDIR:-/tmp}/sandbox-reconnect.XXXXXX")
trap 'rm -f "$ssh_err_file"' EXIT

# --identity <path>, when given: threaded into the probe and the cmux ssh
# attach. Without it, a host authenticating with a key that isn't ssh's own
# default fails the probe with Permission denied and no way to override.
ssh_identity_opts=()
if [ -n "$SSH_IDENTITY" ]; then
  ssh_identity_opts=(-i "$SSH_IDENTITY")
fi

# One ssh path for everything: $1 is the remote command, $2 the file its stdout
# lands in (stderr always goes to $ssh_err_file). ssh_probe is the auth check
# this script started with; --resume uses the same invocation to fetch the
# manifest and to relaunch terminals, so there is only ever one ssh code path.
ssh_run() {
  ssh ${ssh_identity_opts[@]+"${ssh_identity_opts[@]}"} \
    -p "$PORT" -o BatchMode=yes -o ConnectTimeout=8 "$DEST" "$1" \
    >"$2" 2>"$ssh_err_file"
}

ssh_probe() {
  ssh_run "${1:-echo ok}" /dev/null
}

if ! ssh_probe; then
  ssh_err=$(cat "$ssh_err_file")
  ssh_err_lc=$(printf '%s\n' "$ssh_err" | tr '[:upper:]' '[:lower:]')
  case "$ssh_err_lc" in
    *"host key verification failed"*|*"remote host identification has changed"*)
      printf 'note: host key for %s does not match — clearing and retrying\n' "[$HOST]:$PORT"
      if [ "$DRY_RUN" -eq 1 ]; then
        # No retry probe under dry-run: ssh-keygen -R is skipped, so a retry
        # would just fail on the same mismatch and die — the most common
        # dry-run scenario would print no summary at all, contradicting the
        # "exit 0" promise. The retry happens on the real run.
        printf 'DRY: ssh-keygen -R "[%s]:%s"\n' "$HOST" "$PORT"
        report "host key for [$HOST]:$PORT would be cleared (ssh-keygen -R) and retried"
      else
        ssh-keygen -R "[$HOST]:$PORT"
        if ssh_probe; then
          report "host key for [$HOST]:$PORT was rotated; stale known_hosts entry cleared"
        else
          ssh_err=$(cat "$ssh_err_file")
          ssh_err_lc=$(printf '%s\n' "$ssh_err" | tr '[:upper:]' '[:lower:]')
          case "$ssh_err_lc" in
            *"host key verification failed"*|*"remote host identification has changed"*)
              die "host key for [$HOST]:$PORT still mismatches after ssh-keygen -R"
              ;;
            *"permission denied (publickey)"*)
              die "ssh auth probe failed: Permission denied (publickey).

The sandbox rejected the key. /var/lib/cmux-ssh/authorized_keys in the pod is
derived from the 'cmux-ssh-key' Secret (key: publicKey) on every start, so check
the Secret still holds the public half of the key this machine authenticates
with, and re-apply the deployment if it has drifted (ade-sandbox-deploy
skill):

  kubectl -n $NAMESPACE get secret cmux-ssh-key -o jsonpath='{.data.publicKey}' | base64 -d | ssh-keygen -lf -
"
              ;;
            *)
              die "ssh auth probe failed after host-key clear:

$ssh_err"
              ;;
          esac
        fi
      fi
      ;;
    *"permission denied (publickey)"*)
      die "ssh auth probe failed: Permission denied (publickey).

The sandbox rejected the key. /var/lib/cmux-ssh/authorized_keys in the pod is
derived from the 'cmux-ssh-key' Secret (key: publicKey) on every start, so check
the Secret still holds the public half of the key this machine authenticates
with, and re-apply the deployment if it has drifted (ade-sandbox-deploy
skill):

  kubectl -n $NAMESPACE get secret cmux-ssh-key -o jsonpath='{.data.publicKey}' | base64 -d | ssh-keygen -lf -
"
      ;;
    *)
      die "ssh auth probe failed:

$ssh_err"
      ;;
  esac
fi

# --- 3b. resume: replay the preStop snapshot (only with --resume) -----------
#
# Called from three places — the "already connected" early exit in step 5 (the
# tunnel outlived the pod restart, so there is nothing left to re-attach), the
# --dry-run block in step 7, and after step 8's verification. Each guards on
# $RESUME and returns immediately otherwise, so the no-flag path is untouched.
#
# Every non-fatal by design: a sandbox that never ran the hook has no manifest,
# an orca pod may have no cmux-tui at all (sessionctl.sh falls back to its proc
# backend there), and a terminal whose argv was empty carries nothing to
# re-run. Each case is reported and skipped rather than killing the script —
# the reconnect it follows has already succeeded.

# Single-quote one word for the remote shell. The remote command is parsed by
# the pod's login shell, so bash's %q ($'...') would not survive it; the
# close-quote / escaped-quote / re-open idiom does: it's -> 'it'\''s'.
#
# The replacement lives in a variable rather than being written into
# ${a//...} directly. Inline, bash 3.2 (the mac's /bin/bash) hands the
# backslashes through unescaped — ${a//\'/\'\\\'\'} yields \'\\'\' and the
# result does not re-parse. Inside the double quotes below the backslash keeps
# its literal value, so $esc expands to exactly the four characters we want.
shq() {
  local a=$1 esc="'\''"
  printf "'%s'" "${a//\'/$esc}"
}

do_resume() {
  [ "$RESUME" -eq 1 ] || return 0

  manifest_file=$(mktemp "${TMPDIR:-/tmp}/sandbox-reconnect-manifest.XXXXXX")
  probe_file=$(mktemp "${TMPDIR:-/tmp}/sandbox-reconnect-probe.XXXXXX")

  # 1. Fetch the manifest. Fetched to the mac (not evaluated there) so the
  #    decisions below can be reported, and so --dry-run can show the real
  #    terminal list without mutating anything. `cat` over ssh reads; it does
  #    not write.
  if ! ssh_run "cat \"\$HOME/$MANIFEST_DIR/manifest.json\" 2>/dev/null \
             || cat \"\$HOME/.cmux-sandbox/manifest.json\" 2>/dev/null" \
       "$manifest_file"; then
    printf 'resume: no snapshot at $HOME/%s/manifest.json on %s — skipping replay\n' \
      "$MANIFEST_DIR" "$DEST"
    report "resume: no manifest on $DEST — nothing to replay"
    rm -f "$manifest_file" "$probe_file"
    return 0
  fi

  if ! command -v jq >/dev/null 2>&1; then
    printf 'resume: jq not found on this machine — manifest left unparsed\n'
    report "resume: jq missing here; manifest not parsed"
    rm -f "$manifest_file" "$probe_file"
    return 0
  fi
  if ! jq -e 'type == "object"' "$manifest_file" >/dev/null 2>&1; then
    printf 'resume: %s is not a manifest object — skipping replay\n' "$manifest_file"
    report "resume: manifest unreadable; skipped"
    rm -f "$manifest_file" "$probe_file"
    return 0
  fi

  replayable=$(jq '[(.terminals // [])[] | select((.argv // []) | length > 0)] | length' \
    "$manifest_file" 2>/dev/null || printf '0')
  if [ "$replayable" = "0" ]; then
    printf 'resume: manifest from %s records no terminal with an argv — skipping replay\n' \
      "$(jq -r '.pod // "?"' "$manifest_file" 2>/dev/null)"
    report "resume: manifest records no replayable terminal"
    rm -f "$manifest_file" "$probe_file"
    return 0
  fi

  # 2. Ask the sandbox what to call its cmux-tui and which socket it listens
  #    on. Same discovery sessionctl.sh uses: the --mux-socket argument of a
  #    live process, else the per-uid default. Empty socket means "let
  #    cmux-tui find it", not "omit it silently".
  ssh_run 'tui=""
for c in cmux-tui "$HOME/.local/bin/cmux-tui" /home/cmux/.local/bin/cmux-tui /home/orca/.local/bin/cmux-tui; do
  case "$c" in
    */*) [ -x "$c" ] && tui="$c" ;;
    *)   command -v "$c" >/dev/null 2>&1 && tui="$c" ;;
  esac
  [ -n "$tui" ] && break
done
sock=""
for f in /proc/[0-9]*/cmdline; do
  [ -r "$f" ] || continue
  prev=""
  for a in $(tr "\0" "\n" < "$f" 2>/dev/null); do
    case "$a" in --mux-socket=*) sock="${a#--mux-socket=}"; break ;; esac
    if [ "$prev" = "--mux-socket" ] && [ -n "$a" ]; then sock="$a"; break; fi
    prev="$a"
  done
  [ -n "$sock" ] && break
done
[ -n "$sock" ] && [ -S "$sock" ] || sock=""
printf "%s\n%s\n" "$tui" "$sock"' "$probe_file" || true

  remote_tui=$(sed -n 1p "$probe_file")
  remote_sock=$(sed -n 2p "$probe_file")
  if [ -z "$remote_tui" ]; then
    printf 'resume: no cmux-tui in the sandbox (orca has none) — skipping replay\n'
    report "resume: no cmux-tui in the sandbox; nothing to replay"
    rm -f "$manifest_file" "$probe_file"
    return 0
  fi

  sock_opt=""
  [ -n "$remote_sock" ] && sock_opt="--socket $(shq "$remote_sock")"
  tui_q=$(shq "$remote_tui")

  # 3. Relaunch each recorded terminal, in the workspace the snapshot recorded.
  n=$(jq '(.terminals // []) | length' "$manifest_file")
  i=0
  while [ "$i" -lt "$n" ]; do
    ws=$(jq -r --argjson i "$i" '(.terminals[$i].workspace // "")' "$manifest_file")
    cwd=$(jq -r --argjson i "$i" '(.terminals[$i].cwd // "")' "$manifest_file")
    # Each argv element arrives JSON-encoded on its own line (jq @json) and
    # is decoded again before quoting, so an element containing spaces,
    # quotes or a newline still counts as one element.
    argv_q=""
    while IFS= read -r enc; do
      [ -n "$enc" ] || continue
      argv_q="${argv_q}$(shq "$(jq -r <<<"$enc")") "
    done < <(jq -r --argjson i "$i" '(.terminals[$i].argv // [])[] | @json' "$manifest_file")

    # An empty argv means the snapshot caught this terminal before any
    # process had started in it; there is nothing to re-run.
    if [ -z "$argv_q" ]; then
      printf 'resume: terminal %s has no recorded argv - skipped\n' "$((i + 1))"
      report "resume: terminal $((i + 1)) skipped (no argv recorded)"
      i=$((i + 1))
      continue
    fi
    i=$((i + 1))

    # A terminal with no workspace recorded (the snapshot caught the session
    # mid-rename) still gets replayed — into the first workspace that has one.
    if [ -z "$ws" ]; then
      ws=$(jq -r '[(.terminals // [])[] | select((.workspace // "") != "")][0].workspace // ""' \
        "$manifest_file")
    fi
    if [ -z "$ws" ]; then
      printf 'resume: terminal %s has no workspace to replay into — skipped\n' "$i"
      report "resume: terminal $i skipped (no workspace recorded)"
      continue
    fi

    # cd first so the relaunched terminal starts in the directory the snapshot
    # recorded; a directory that no longer exists is not fatal.
    prefix=""
    [ -n "$cwd" ] && prefix="(cd $(shq "$cwd") 2>/dev/null || true); "
    cmd="${prefix}${tui_q} ${sock_opt} workspace $(shq "$ws") run --on-exit keep -- ${argv_q% }"

    if [ "$DRY_RUN" -eq 1 ]; then
      printf 'DRY: %s\n' "$cmd"
      report "resume: would relaunch into '$ws' (cwd ${cwd:-?})"
    elif ssh_run "$cmd" /dev/null; then
      printf 'resume: relaunched into %s (cwd %s)\n' "$ws" "${cwd:-?}"
      report "resume: relaunched terminal $i into '$ws'"
    else
      printf 'warning: relaunch into %s failed: %s\n' "$ws" "$(cat "$ssh_err_file")"
      report "resume: relaunch into '$ws' FAILED"
    fi
  done

  rm -f "$manifest_file" "$probe_file"
}

# --- 4. collect carriers and control sockets -------------------------------
# A live carrier's argv holds "cmux-tui remote ssh <dest>" plus
#   --ssh-arg -o --ssh-arg ControlPath=/Users/x/.cmux/ssh/<hash>
# Healthy  = carrier process with an `ssh` child (the live tunnel).
# Zombie   = carrier with no ssh child: a dead workspace's leftover carrier,
#            which abandoned its ControlPath socket in ~/.cmux/ssh/.

car_live_entries=()   # "pid:ControlPath:destflag:childpid" for healthy carriers
car_live_cp=()        # ControlPaths owned by healthy carriers (socket GC set)
car_zombies=()        # "pid:destflag:ControlPath" for carriers with no ssh child

scan_carriers() {
  car_live_entries=()
  car_live_cp=()
  car_zombies=()
  local line pid ppid args
  local ps_pids=() ps_ppids=() ps_args=()
  local n i j cp dest_flag tok
  local ps_out local_child local_childpid
  ps_pids=(); ps_ppids=(); ps_args=()
  ps_out=$(ps -axo pid=,ppid=,args=)
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    [ -n "$line" ] || continue
    pid="${line%% *}"
    line="${line#"$pid"}"
    line="${line#"${line%%[![:space:]]*}"}"
    ppid="${line%% *}"
    args="${line#"$ppid"}"
    args="${args#"${args%%[![:space:]]*}"}"
    ps_pids+=("$pid")
    ps_ppids+=("$ppid")
    ps_args+=("$args")
  done <<< "$ps_out"
  n=${#ps_pids[@]}
  for (( i=0; i<n; i++ )); do
    case "${ps_args[i]}" in
      *"cmux-tui remote ssh"*)
        # Healthy iff an `ssh` child exists — the only real liveness proof.
        local_child=0
        for (( j=0; j<n; j++ )); do
          if [ "${ps_ppids[j]}" = "${ps_pids[i]}" ]; then
            tok="${ps_args[j]%% *}"
            tok="${tok##*/}"
            if [ "$tok" = "ssh" ]; then
              local_child=1
              local_childpid="${ps_pids[j]}"
            fi
          fi
        done
        cp=""
        case "${ps_args[i]}" in
          *ControlPath=*)
            cp="${ps_args[i]#*ControlPath=}"
            cp="${cp%% *}"
            ;;
        esac
        dest_flag=0
        case "${ps_args[i]}" in
          *"remote ssh $DEST"*) dest_flag=1 ;;
        esac
        if [ "$local_child" -eq 1 ]; then
          car_live_entries+=("${ps_pids[i]}:${cp}:${dest_flag}:${local_childpid}")
          if [ -n "$cp" ]; then
            car_live_cp+=("$cp")
          fi
        else
          car_zombies+=("${ps_pids[i]}:${dest_flag}:${cp}")
        fi
        ;;
    esac
  done
}

# How many of those carriers are healthy AND carry this destination's argv.
# Called after every scan_carriers: once up front, and again after the
# errored-workspace pass in step 5 closes one and its carrier starts dying.
# Sets the global LIVE_FOR_DEST.
count_live_for_dest() {
  local entry e
  LIVE_FOR_DEST=0
  for entry in ${car_live_entries[@]+"${car_live_entries[@]}"}; do
    e="${entry#*:}"; e="${e#*:}"        # drop pid: and cp: -> "destflag:childpid"
    if [ "${e%%:*}" = "1" ]; then
      LIVE_FOR_DEST=$((LIVE_FOR_DEST + 1))
    fi
  done
}

# Kill the zombie carriers of THIS destination — childless carriers whose
# workspace is gone. Scoped by destflag: a childless carrier for another host
# is another sandbox's, not ours to reap. Sets ZOMBIES_KILLED, and waits the
# beat they need to actually die so a following scan sees the new state.
# Called from step 6 and from the errored pass in step 5 (which can exit
# before step 6 ever runs).
reap_zombie_carriers() {
  local entry zpid z zdest
  ZOMBIES_KILLED=0
  for entry in ${car_zombies[@]+"${car_zombies[@]}"}; do
    zpid="${entry%%:*}"; z="${entry#*:}"; zdest="${z%%:*}"
    [ "$zdest" = "1" ] || continue
    ZOMBIES_KILLED=$((ZOMBIES_KILLED + 1))
    if [ "$DRY_RUN" -eq 1 ]; then
      printf 'DRY: kill -TERM %s   (zombie carrier: cmux-tui remote ssh, no ssh child)\n' "$zpid"
    else
      kill -TERM "$zpid" 2>/dev/null || true
    fi
  done
  if [ "$DRY_RUN" -eq 0 ] && [ "$ZOMBIES_KILLED" -gt 0 ]; then
    sleep 1
  fi
}

# Unlink every socket under ~/.cmux/ssh/ that no live carrier claims. Never
# unlink a socket a live carrier owns — the claimed set is car_live_cp, built
# from the live carriers' own argv by the last scan_carriers. Same split as
# above: also called from the errored pass in step 5.
gc_control_sockets() {
  local sock claimed j jn c base
  ssh_dir="$HOME/.cmux/ssh"
  [ -d "$ssh_dir" ] || return 0
  for sock in "$ssh_dir"/*; do
    [ -e "$sock" ] || continue
    claimed=0
    jn=${#car_live_cp[@]}
    for (( j=0; j<jn; j++ )); do
      c="${car_live_cp[j]}"
      if [ "$c" = "$sock" ] || [ "${c##*/}" = "${sock##*/}" ]; then
        claimed=1
        break
      fi
    done
    if [ "$claimed" -eq 0 ]; then
      base="${sock##*/}"
      if [ "$DRY_RUN" -eq 1 ]; then
        printf 'DRY: rm -f "%s"   (stale: no live carrier claims it)\n' "$sock"
        report "would unlink stale socket $base"
      else
        rm -f "$sock"
        report "unlinked stale socket $base"
      fi
    fi
  done
}

# One `cmux workspace close`. Its stderr goes to a temp file rather than
# /dev/null, because cmux's own error text is the only thing that says WHY a
# close failed — a vanished ref, a second script instance holding it, a
# workspace the app closed by hand. stdout still passes through. Sets
# CLOSE_ERR to the first line of stderr and returns the close's own status;
# both call sites read it through an `elif`, where set -e stands aside.
cmux_close() {
  local errf rc=0
  errf=$(mktemp "${TMPDIR:-/tmp}/sandbox-reconnect-close.XXXXXX")
  "$CMUX" workspace close --workspace "$1" 2>"$errf" || rc=$?
  CLOSE_ERR=$(head -1 "$errf" 2>/dev/null | cut -c1-160)
  rm -f "$errf"
  return "$rc"
}

# --- 5. reap dead workspaces for this destination ---------------------------
# `cmux workspace list` lines look like:
#   * workspace:1000050001  Commit and push to main  [selected]
#     workspace:1000050016  cmux-dev (k8s)  [ssh:connected]
#     workspace:1000050017  cmux-dev (k8s)  [ssh:error]  [selected]
#
# Each matching workspace is kept twice — ref and badge — in parallel arrays,
# bash 3.2 style (no associative arrays on the mac's /bin/bash). The badge is
# the only signal for the third health state: [ssh:error]. Liveness, by
# contrast, comes from the carrier behind the workspace and never from a
# connected badge — a phantom reports [ssh:connected] with nothing behind it.
# So the badge is believed in exactly one direction: it is trusted where it
# says "error" and ignored where it says "connected".
#
# Note the trailing-badge strip below removes EVERY [..] group. Stripping only
# the last one left "[ssh:error]" glued to the name on the selected row, and a
# selected-and-errored workspace then never matched NAME at all.

ws_listing=$("$CMUX" workspace list 2>/dev/null || true)

ws_refs=()
ws_badges=()     # same index as ws_refs: every trailing [..] group on the line
ws_closed=()     # same index as ws_refs: "" or "1" once the ref has been closed

while IFS= read -r line; do
  case "$line" in
    *"workspace:"*) ;;
    *) continue ;;
  esac
  t="${line#"${line%%[![:space:]]*}"}"
  # The selected workspace carries a `* ` marker before its ref; without
  # stripping it the "ref" is `*` and nothing under NAME ever matches.
  t="${t#\*}"; t="${t#"${t%%[![:space:]]*}"}"
  ref="${t%% *}"
  t="${t#"$ref"}"
  # `|| true`: grep exits 1 on a line with no bracket group at all, and the
  # script is `set -e`.
  badge=$(printf '%s\n' "$t" | grep -oE '\[[^]]*\]' | tr '\n' ' ' \
    | sed -E 's/ +/ /g; s/^ //; s/ $//' || true)
  # Greedy over EVERY trailing bracket group, which is what lets a selected
  # row match at all. The cost: a `--name` that itself ends in a bracket
  # group ("cmux-dev [k8s]") can never match, because its own group is
  # stripped along with the badges. Accepted — the badge groups are always
  # the last tokens on the line, and the default NAME has no brackets.
  name=$(printf '%s\n' "$t" | sed -E 's/^ +//; s/([[:space:]]*\[[^]]*\])+ *$//; s/ +$//')
  if [ "$name" = "$NAME" ]; then
    ws_refs+=("$ref")
    ws_badges+=("$badge")
    ws_closed+=("")
  fi
done <<< "$ws_listing"
ws_count=${#ws_refs[@]}

scan_carriers
count_live_for_dest
live_for_dest=$LIVE_FOR_DEST

# Which of the matching workspaces carry an error badge. Counted up front so
# the branch below can tell "healthy tunnel" from "healthy tunnel with an
# errored sibling".
errored_count=0
for (( i=0; i<ws_count; i++ )); do
  case "${ws_badges[i]}" in
    *"ssh:error"*) errored_count=$((errored_count + 1)) ;;
  esac
done

# If at least one carrier for this destination is healthy, the tunnel is up.
# A carrier's argv carries no workspace ref, and `workspace list` order is NOT
# creation order, so no listed ref can be attributed to the live carrier —
# "keep one, close the rest" can close the working tunnel and keep the
# phantom. So: close NOTHING and exit; the destination is already connected.
# Reap only when the destination has zero healthy carriers — then every
# workspace under NAME is dead in one way or another, and all of them are
# closed. The exception is an [ssh:error] workspace sitting next to a live
# carrier: its own badge says it is broken even though its carrier still
# counts, so it is closed first and the decision re-made (below).
if [ "$live_for_dest" -ge 1 ]; then
  if [ "$errored_count" -eq 0 ]; then
    report "already connected ($live_for_dest live carrier(s) for $DEST)"
    printf 'already connected: %s live carrier(s) for %s — nothing reaped, not re-attached\n' "$live_for_dest" "$DEST"
    # The most common --resume case: the tunnel outlived the pod restart, so the
    # replay happens here rather than after an attach.
    #
    # `|| true` at all four call sites: the script is `set -euo pipefail`, and
    # do_resume is a bare statement, so one bad jq inside it aborts the script
    # *after* a successful reconnect and before print_summary — the reconnect
    # would have succeeded and the summary would never print. The header promises
    # resume is non-fatal; this is what makes that true rather than aspirational.
    do_resume || true
    print_summary
    exit 0
  else
    # --- the errored pass ---------------------------------------------------
    # A pod rollout killed the in-pod remote daemon; the Mac-side workspace
    # went to [ssh:error] while its carrier's ssh child was still alive. The
    # count above called that "already connected" and exited, so the dead
    # workspace survived every re-run. Close the errored ones now.
    printf 'note: %s live carrier(s) for %s, but %s errored workspace(s) under "%s" — closing them first\n' \
      "$live_for_dest" "$DEST" "$errored_count" "$NAME"
    report "$live_for_dest live carrier(s) for $DEST with $errored_count errored workspace(s) — closing the errored one(s) first"
    for (( i=0; i<ws_count; i++ )); do
      case "${ws_badges[i]}" in
        *"ssh:error"*) ;;
        *) continue ;;
      esac
      ref="${ws_refs[i]}"
      # `elif` rather than a bare call: the script is `set -e`, and a close
      # that fails — a second script instance, or a close by hand in the app
      # between the listing above and here — would otherwise abort silently.
      # An abort here is the worst place for one: it lands between the close
      # and the reap block, so the orphaned carrier is never reaped and the
      # summary never flushes. A failed close is reported and left unmarked
      # so the pass below can retry it — but only if its carrier was already
      # dead. If the failed close's carrier is still alive it keeps counting
      # as live, the recount below finds a survivor, and the script exits
      # "still connected" before close-remaining ever runs; the retry is then
      # left to the next full run. Converges either way, which is why the
      # failure is worth reporting rather than dying on.
      if [ "$DRY_RUN" -eq 1 ]; then
        printf 'DRY: "%s" workspace close --workspace "%s"   (errored workspace: [ssh:error] badge)\n' "$CMUX" "$ref"
        report "would close $ref (errored workspace: [ssh:error] badge)"
        ws_closed[i]=1
      elif cmux_close "$ref"; then
        report "closed $ref (errored workspace: [ssh:error] badge)"
        ws_closed[i]=1
      else
        report "close $ref FAILED (errored workspace): ${CLOSE_ERR:-cmux gave no error text}"
        printf 'warning: "%s" workspace close %s failed: %s\n' \
          "$CMUX" "$ref" "${CLOSE_ERR:-cmux gave no error text}" >&2
      fi
    done

    if [ "$DRY_RUN" -eq 1 ]; then
      # Nothing was killed, so no carrier is on its way out and the live
      # count cannot fall — a re-scan would only re-report the pre-close
      # state. But the close takes away at most one carrier per errored
      # workspace, so `live_for_dest > errored_count` proves a healthy
      # carrier must survive it: the real run then closes the errored one,
      # reaps the orphan and exits "still connected", attaching nothing. The
      # dry run has to stop at the same place rather than promise a
      # close-remaining and an attach it would never make.
      #
      # `do_resume || true`, like the other three exits: under --dry-run the
      # replay only prints the DRY: lines it would run (the manifest fetch is
      # a read), so the dry run shows the same decisions the real one makes.
      if [ "$live_for_dest" -gt "$errored_count" ]; then
        printf 'note: dry run — %s live carrier(s) but only %s errored workspace(s): a healthy carrier must survive the close, so the real run would stop at "still connected" and attach nothing\n' \
          "$live_for_dest" "$errored_count"
        report "dry run: $live_for_dest live carrier(s) vs $errored_count errored workspace(s) — a healthy carrier must survive the close, so the real run would stop at 'still connected' and attach nothing"
        reap_zombie_carriers
        gc_control_sockets
        do_resume || true
        print_summary
        exit 0
      fi
      # Not proven that every live carrier belongs to an errored workspace —
      # an errored workspace whose carrier was already dead contributes to
      # errored_count and nothing else — but the close can only take away one
      # carrier per errored workspace, so it may well leave none behind. Fall
      # through and show the path the real run takes then.
      printf 'note: dry run — the errored workspace(s) above stay connected until the real run\n'
    else
      # The closed workspace's carrier dies asynchronously: its ssh child
      # exits first, leaving the carrier a zombie. Give it three short beats
      # to get there, stopping as soon as a scan finds no *more* dying
      # carriers than the previous one. The `dying -gt 0` guard matters: a
      # 0 -> 0 transition means nothing has died *yet*, not that everything
      # has died — in the incident state the limping ssh child can outlive
      # two seconds easily. Breaking on that would reap nothing and let the
      # still-live carrier below be counted as healthy: the original bug,
      # one level up.
      dying_seen=-1
      for (( attempt=1; attempt<=3; attempt++ )); do
        sleep 1
        scan_carriers
        dying=0
        for entry in ${car_zombies[@]+"${car_zombies[@]}"}; do
          z="${entry#*:}"; z="${z%%:*}"          # entry is pid:destflag:cp
          [ "$z" = "1" ] || continue
          dying=$((dying + 1))
        done
        [ "$dying" -eq "$dying_seen" ] && [ "$dying" -gt 0 ] && break
        dying_seen=$dying
      done

      # The close just orphaned a carrier. Reap it and the socket it abandoned
      # *here*: the healthy branch below exits before step 6 ever runs.
      reap_zombie_carriers
      gc_control_sockets

      scan_carriers
      count_live_for_dest
      live_for_dest=$LIVE_FOR_DEST
      if [ "$live_for_dest" -ge 1 ]; then
        # A healthy same-named workspace with a live carrier still holds the
        # destination. The errored one was the only casualty — re-attaching
        # would stack a second workspace on top of a working tunnel.
        #
        # Caveat on the count: if an errored workspace's close FAILED above,
        # its carrier still has its ssh child and is counted here as healthy.
        # One carrier too many, in the harmless direction — the tunnel it
        # holds is real either way, and the summary already says the close
        # failed. Not worth an extra attribution pass.
        report "errored workspace closed; $ZOMBIES_KILLED zombie carrier(s) reaped; $live_for_dest healthy carrier(s) for $DEST remain — not re-attached"
        printf 'still connected: %s live carrier(s) for %s after the errored workspace was closed — not re-attached\n' \
          "$live_for_dest" "$DEST"
        do_resume || true
        print_summary
        exit 0
      fi
      # Zero live carriers left: every remaining workspace under NAME is dead,
      # so fall through to the normal close-remaining-then-attach path. Step 6
      # reaps and GCs again over the fresh lists above — a no-op for the
      # carriers already dealt with here.
      printf 'note: no healthy carrier left for %s — re-attaching\n' "$DEST"
    fi
  fi
fi

for (( i=0; i<ws_count; i++ )); do
  # Skip the ref(s) the errored pass above already closed.
  if [ "${ws_closed[i]}" = "1" ]; then
    continue
  fi
  ref="${ws_refs[i]}"
  # Same set -e guard as the errored pass: a close that fails is reported,
  # not fatal. Nothing retries it here — this is the last pass — so the
  # summary is the record that the workspace is still open.
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'DRY: "%s" workspace close --workspace "%s"\n' "$CMUX" "$ref"
    report "would close $ref"
  elif cmux_close "$ref"; then
    ws_closed[i]=1
    report "closed $ref"
  else
    report "close $ref FAILED: ${CLOSE_ERR:-cmux gave no error text}"
    printf 'warning: "%s" workspace close %s failed: %s\n' \
      "$CMUX" "$ref" "${CLOSE_ERR:-cmux gave no error text}" >&2
  fi
done

# --- 6. reap stale SSH control sockets --------------------------------------
# Kill zombie carriers (no ssh child) with SIGTERM, then unlink every socket
# under ~/.cmux/ssh/ that no live carrier claims. Never unlink a socket a
# live carrier owns — the claimed set is built from live carriers' own argv.
# Zombie kills are scoped to THIS destination: a childless carrier for
# another host is another sandbox's, not ours to reap.
#
# Both halves live in functions above because step 5's errored pass can exit
# from inside the "still connected" branch, before this point is reached —
# the carrier it just orphaned must be reaped there or not at all.

reap_zombie_carriers
gc_control_sockets

# --- 7. attach ---------------------------------------------------------------

if [ "$DRY_RUN" -eq 1 ]; then
  if [ -n "$SSH_IDENTITY" ]; then
    printf 'DRY: "%s" ssh "%s" --port "%s" --name "%s" --no-focus --identity "%s"\n' \
      "$CMUX" "$DEST" "$PORT" "$NAME" "$SSH_IDENTITY"
  else
    printf 'DRY: "%s" ssh "%s" --port "%s" --name "%s" --no-focus\n' "$CMUX" "$DEST" "$PORT" "$NAME"
  fi
  do_resume || true  # prints its own DRY: lines; the manifest fetch is a read
  print_summary
  exit 0
fi

# `2>&1 || true`: a failing `cmux ssh` must not abort the script under set -e
# — its error text lives in $attach_out and belongs in the failure report,
# not in a silent exit with the summary never printed.
if [ -n "$SSH_IDENTITY" ]; then
  attach_out=$("$CMUX" ssh "$DEST" --port "$PORT" --name "$NAME" --no-focus --identity "$SSH_IDENTITY" 2>&1) || true
else
  attach_out=$("$CMUX" ssh "$DEST" --port "$PORT" --name "$NAME" --no-focus 2>&1) || true
fi
attach_ok=$(printf '%s\n' "$attach_out" | grep -Eo 'OK workspace:[0-9]+ surface:[0-9]+' | head -1) || true
if [ -z "$attach_ok" ]; then
  printf '\n%s\n' "$attach_out" >&2
  die "cmux ssh did not report 'OK workspace:...' — its full output is above"
fi
report "attached $attach_ok"

# --- 8. verify: the new carrier must exist AND have an ssh child ------------

# Retry the scan instead of one fixed sleep: the carrier takes a beat to
# appear and the beat varies. At most 5 attempts, 1s apart.
vpid=""
vchild=""
for (( attempt=1; attempt<=5; attempt++ )); do
  sleep 1
  scan_carriers
  vpid=""
  vchild=""
  jn=${#car_live_entries[@]}
  for (( i=0; i<jn; i++ )); do
    entry="${car_live_entries[i]}"
    e="${entry#*:}"; e="${e#*:}"          # drop pid: and cp:
    if [ "${e%%:*}" = "1" ]; then
      vpid="${entry%%:*}"
      vchild="${entry##*:}"
    fi
  done
  if [ -n "$vpid" ]; then
    break
  fi
done
if [ -z "$vpid" ]; then
  die "verification failed: after attach there is no carrier for $DEST with an ssh child"
fi
report "carrier $vpid has ssh child $vchild"

# --- 9. resume: replay the snapshot the pod wrote on its way out -------------

do_resume || true    # non-fatal by contract; see the note in step 5

print_summary