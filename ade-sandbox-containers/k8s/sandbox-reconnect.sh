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
# So the script does, in order: resolve the cmux binary; confirm the pod and
# the port; verify key auth over the exact path cmux uses (a plain BatchMode
# ssh, NOT `kubectl exec` — sshd builds a session env from a whitelist +
# SetEnv, so exec proves nothing about what an SSH-launched shell sees);
# reap dead same-name workspaces judged by their carrier process, never by
# the badge — and close nothing at all when the destination already sits
# behind a healthy carrier; kill zombie carriers and GC the sockets they
# abandoned; attach; and verify the new carrier has an ssh child. Idempotent
# — safe to re-run — and --dry-run prints every decision without mutating
# anything.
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

# --- 5. reap dead workspaces for this destination ---------------------------
# `cmux workspace list` lines look like:
#   * workspace:1000050001  Commit and push to main  [selected]
#     workspace:1000050016  cmux-dev (k8s)  [ssh:connected]
# Liveness comes from the carrier behind the workspace, NOT from the badge —
# a phantom reports [ssh:connected] with nothing behind it.

ws_listing=$("$CMUX" workspace list 2>/dev/null || true)

ws_refs=()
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
  name=$(printf '%s\n' "$t" | sed -E 's/^ +//; s/ *\[[^]]*\] *$//; s/ +$//')
  if [ "$name" = "$NAME" ]; then
    ws_refs+=("$ref")
  fi
done <<< "$ws_listing"
ws_count=${#ws_refs[@]}

scan_carriers
live_for_dest=0
for entry in ${car_live_entries[@]+"${car_live_entries[@]}"}; do
  e="${entry#*:}"; e="${e#*:}"        # drop pid: and cp: -> "destflag:childpid"
  if [ "${e%%:*}" = "1" ]; then
    live_for_dest=$((live_for_dest + 1))
  fi
done

# If at least one carrier for this destination is healthy, the tunnel is up.
# A carrier's argv carries no workspace ref, and `workspace list` order is NOT
# creation order, so no listed ref can be attributed to the live carrier —
# "keep one, close the rest" can close the working tunnel and keep the
# phantom. So: close NOTHING and exit; the destination is already connected.
# Reap only when the destination has zero healthy carriers — then every
# workspace under NAME is a phantom, and all of them are closed.
if [ "$live_for_dest" -ge 1 ]; then
  report "already connected ($live_for_dest live carrier(s) for $DEST)"
  printf 'already connected: %s live carrier(s) for %s — nothing reaped, not re-attached\n' "$live_for_dest" "$DEST"
  # The most common --resume case: the tunnel outlived the pod restart, so the
  # replay happens here rather than after an attach.
  #
  # `|| true` at all three call sites: the script is `set -euo pipefail`, and
  # do_resume is a bare statement, so one bad jq inside it aborts the script
  # *after* a successful reconnect and before print_summary — the reconnect
  # would have succeeded and the summary would never print. The header promises
  # resume is non-fatal; this is what makes that true rather than aspirational.
  do_resume || true
  print_summary
  exit 0
fi

for (( i=0; i<ws_count; i++ )); do
  ref="${ws_refs[i]}"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'DRY: "%s" workspace close --workspace "%s"\n' "$CMUX" "$ref"
    report "would close $ref"
  else
    "$CMUX" workspace close --workspace "$ref"
    report "closed $ref"
  fi
done

# --- 6. reap stale SSH control sockets --------------------------------------
# Kill zombie carriers (no ssh child) with SIGTERM, then unlink every socket
# under ~/.cmux/ssh/ that no live carrier claims. Never unlink a socket a
# live carrier owns — the claimed set is built from live carriers' own argv.
# Zombie kills are scoped to THIS destination: a childless carrier for
# another host is another sandbox's, not ours to reap.

zombies=0
for entry in ${car_zombies[@]+"${car_zombies[@]}"}; do
  zpid="${entry%%:*}"; e="${entry#*:}"; zdest="${e%%:*}"
  [ "$zdest" = "1" ] || continue
  zombies=$((zombies + 1))
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'DRY: kill -TERM %s   (zombie carrier: cmux-tui remote ssh, no ssh child)\n' "$zpid"
  else
    kill -TERM "$zpid" 2>/dev/null || true
  fi
done
if [ "$DRY_RUN" -eq 0 ] && [ "$zombies" -gt 0 ]; then
  sleep 1
fi

ssh_dir="$HOME/.cmux/ssh"
if [ -d "$ssh_dir" ]; then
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
fi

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