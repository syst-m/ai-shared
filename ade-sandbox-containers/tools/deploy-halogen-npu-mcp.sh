#!/bin/sh
# Deploy the halogen-npu MCP server everywhere it should live. Idempotent —
# safe to re-run after every edit to halogen-npu-mcp.py.
#
#   tools/deploy-halogen-npu-mcp.sh            # do it
#   tools/deploy-halogen-npu-mcp.sh --dry-run  # print the plan, mutate nothing
#
# Three targets, because the skills reference mcp__halogen-npu__* and every
# environment an agent runs in needs the server to actually exist:
#
#   1. laptop    ~/.local/bin/halogen-npu-mcp.py + a halogen-npu entry in
#                ~/.mcp.json (timestamped .bak first, per repo convention).
#                python3 is resolved with `command -v` and the ABSOLUTE path
#                goes into the config entry — MCP launchers get a minimal PATH.
#   2. sandbox   piped over ssh into /home/cmux/.local/bin, then registered
#                for new claude sessions with `claude mcp add -s user`.
#   3. ConfigMap the ade-agent-files mcp.json key in namespace ade-sandbox is
#                spliced (kubectl get -> python3 -> kubectl replace) to match
#                k8s/agent-config.yaml — surgical, never a blanket apply, so
#                live edits to the other keys survive. NOTE: the mount is a
#                subPath, so RUNNING pods pick this up only at their next
#                restart; new pods get it immediately.
#
# Every step is fail-soft: a failure prints a clear WARN and the script
# continues to the next step, exiting non-zero at the end if anything failed.
# No key material is read or printed anywhere in this script.
set -u

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/halogen-npu-mcp.py"
REPO_DIR="$(cd "$HERE/.." && pwd)"
K8S_YAML="$REPO_DIR/k8s/agent-config.yaml"

LAPTOP_DEST="$HOME/.local/bin/halogen-npu-mcp.py"
MCP_JSON="$HOME/.mcp.json"

# Gateway URL pinned into the laptop's MCP entry as HALOGEN_NPU_BASE_URL.
# Explicit beats inherited: the laptop's shell may point ANTHROPIC_BASE_URL at
# a local Claude Code proxy that doesn't serve /v1/systemone. Override for a
# non-default gateway with HALOGEN_NPU_BASE_URL=... in the environment.
NPU_GATEWAY="${HALOGEN_NPU_BASE_URL:-https://ai.systm.icu}"

SANDBOX_SSH="${HALOGEN_NPU_SSH:-cmux@10.10.111.139}"
SANDBOX_PORT="${HALOGEN_NPU_SSH_PORT:-2222}"
SANDBOX_BIN="/home/cmux/.local/bin/halogen-npu-mcp.py"

NS="${HALOGEN_NPU_NS:-ade-sandbox}"
CM="${HALOGEN_NPU_CM:-ade-agent-files}"

# Newline-separated so multi-word failure messages survive to the summary
# without word-splitting (a `for f in $FAILURES` loop would shred them).
FAILURES=""
fail() {
  echo "WARN: $1" >&2
  FAILURES="$FAILURES
$1"
}

[ -f "$SRC" ] || { echo "ERROR: $SRC not found" >&2; exit 1; }
# Resolve python3 THROUGH any shim (pyenv's `command -v` points at a shim
# whose active version can vanish on upgrade/removal, breaking every MCP
# launch cryptically). sys.executable is the real interpreter; fall back to
# the shim if the probe fails.
PY="$(python3 -c 'import sys; print(sys.executable)' 2>/dev/null || true)"
if [ -z "$PY" ] || [ ! -x "$PY" ]; then
  PY="$(command -v python3 || true)"
fi
[ -n "$PY" ] || { echo "ERROR: python3 not found on PATH" >&2; exit 1; }

echo "halogen-npu deploy ($([ "$DRY_RUN" = 1 ] && echo 'DRY RUN — nothing will change' || echo 'live'))"
echo "  server:  $SRC"
echo "  python3: $PY"
echo

# --- 1. laptop ------------------------------------------------------------
echo "== 1. laptop: $LAPTOP_DEST + $MCP_JSON =="
if [ "$DRY_RUN" = 1 ]; then
  echo "[dry-run] would: mkdir -p $(dirname "$LAPTOP_DEST")"
  echo "[dry-run] would: cp $SRC $LAPTOP_DEST"
  echo "[dry-run] would: back up $MCP_JSON to $MCP_JSON.bak.<timestamp> (if it exists)"
  echo "[dry-run] would: merge mcpServers.halogen-npu = {command: \"$PY\", args: [\"$LAPTOP_DEST\"], env: {HALOGEN_NPU_BASE_URL: \"$NPU_GATEWAY\"}} into $MCP_JSON (python3 read-modify-write, other keys of the entry preserved)"
else
  if mkdir -p "$(dirname "$LAPTOP_DEST")" 2>/dev/null && cp "$SRC" "$LAPTOP_DEST" 2>/dev/null; then
    echo "   copied server to $LAPTOP_DEST"
  else
    fail "laptop: could not copy server to $LAPTOP_DEST"
  fi
  if [ -f "$MCP_JSON" ]; then
    BAK="$MCP_JSON.bak.$(date +%Y%m%d-%H%M%S)"
    cp "$MCP_JSON" "$BAK" || fail "laptop: backup of $MCP_JSON"
    "$PY" - "$MCP_JSON" "$PY" "$LAPTOP_DEST" "$NPU_GATEWAY" <<'PYEOF' || fail "laptop: mcp.json surgery"
import json, sys
path, py, dest, gateway = sys.argv[1:5]
with open(path) as f:
    data = json.load(f)
servers = data.setdefault("mcpServers", {})
# Merge, don't replace: refresh command/args/env onto any existing entry so
# re-runs keep the gateway pin, while unknown extra keys AND hand-added env
# keys survive (env is merged one level deeper, not swapped wholesale).
old = servers.get("halogen-npu")
old = old if isinstance(old, dict) else {}
entry = {"command": py, "args": [dest],
         "env": {"HALOGEN_NPU_BASE_URL": gateway}}
if isinstance(old.get("env"), dict):
    entry["env"] = {**old["env"], **entry["env"]}
servers["halogen-npu"] = {**old, **entry}
with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
print("   mcp.json: halogen-npu entry refreshed with env pin (other servers preserved)")
PYEOF
  else
    echo "   no $MCP_JSON — skipped (create one with an mcpServers key to get the entry)"
  fi
fi
echo

# --- 2. sandbox -----------------------------------------------------------
echo "== 2. sandbox: $SANDBOX_SSH:$SANDBOX_BIN =="
SSH="ssh -p $SANDBOX_PORT -o BatchMode=yes -o ConnectTimeout=10 $SANDBOX_SSH"
if [ "$DRY_RUN" = 1 ]; then
  echo "[dry-run] would: $SSH 'mkdir -p /home/cmux/.local/bin'"
  echo "[dry-run] would: $SSH 'cat > $SANDBOX_BIN' < $SRC"
  echo "[dry-run] would: check '$SSH claude mcp list' for halogen-npu;"
  echo "[dry-run]          if absent, $SSH 'claude mcp add halogen-npu -s user -- python3 $SANDBOX_BIN'"
else
  if $SSH 'mkdir -p /home/cmux/.local/bin' 2>/dev/null; then
    if $SSH "cat > $SANDBOX_BIN" < "$SRC" 2>/dev/null; then
      echo "   server copied to $SANDBOX_BIN"
    else
      fail "sandbox: could not write $SANDBOX_BIN (ssh/scp failed)"
    fi
  else
    fail "sandbox: ssh to $SANDBOX_SSH:$SANDBOX_PORT failed (unreachable or key not offered) — skipping sandbox steps"
  fi
  # Register for NEW claude sessions. `claude mcp add` errors if the name
  # already exists — that's success for an idempotent script, so check the
  # list first and treat an add failure as success only if it shows up.
  if $SSH 'claude mcp list 2>/dev/null' 2>/dev/null | grep -q 'halogen-npu'; then
    echo "   claude mcp: halogen-npu already registered — nothing to do"
  elif ! $SSH "claude mcp add halogen-npu -s user -- python3 $SANDBOX_BIN" 2>/dev/null; then
    if $SSH 'claude mcp list 2>/dev/null' 2>/dev/null | grep -q 'halogen-npu'; then
      echo "   claude mcp add reported failure but halogen-npu is listed — treating as success"
    else
      fail "sandbox: claude mcp add halogen-npu failed (and not in claude mcp list)"
    fi
  else
    echo "   claude mcp: registered halogen-npu for new sessions"
  fi
fi
echo

# --- 3. ConfigMap ---------------------------------------------------------
echo "== 3. ConfigMap: $NS/$CM mcp.json (splice, not apply) =="
if [ "$DRY_RUN" = 1 ]; then
  echo "[dry-run] would: kubectl -n $NS get configmap $CM -o json"
  echo "[dry-run] would: splice data[\"mcp.json\"] with the value from $K8S_YAML (python3)"
  echo "[dry-run] would: kubectl -n $NS replace -f <spliced json>"
  echo "[dry-run] NOTE: the ConfigMap is mounted via subPath — running pods pick"
  echo "[dry-run] this up only at their next restart; new pods get it immediately."
else
  if ! command -v kubectl >/dev/null 2>&1; then
    fail "ConfigMap: kubectl not on PATH"
  else
    TMP="$(mktemp)"
    TMP2="$(mktemp)"
    if kubectl -n "$NS" get configmap "$CM" -o json > "$TMP" 2>/dev/null; then
      "$PY" - "$TMP" "$TMP2" "$K8S_YAML" <<'PYEOF'
import json, sys
live_path, out_path, yaml_path = sys.argv[1], sys.argv[2], sys.argv[3]
# Pull the mcp.json block-scalar out of the repo yaml (the source of truth).
lines = open(yaml_path).read().splitlines()
block, indent = [], None
inside = False
for line in lines:
    if not inside:
        if line.strip() == "mcp.json: |":
            inside = True
        continue
    if not line.strip():
        block.append("")
        continue
    cur = len(line) - len(line.lstrip())
    if indent is None:
        indent = cur
    if cur < indent:
        break
    block.append(line[indent:])
while block and not block[-1].strip():
    block.pop()
desired = json.loads("\n".join(block))  # raises if the repo yaml key is broken
with open(live_path) as f:
    live = json.load(f)
live.setdefault("data", {})["mcp.json"] = json.dumps(desired, indent=2) + "\n"
with open(out_path, "w") as f:
    json.dump(live, f, indent=2)
print("   spliced mcp.json (all keys except mcp.json carried over from the live object)")
PYEOF
      if [ $? -eq 0 ] && kubectl -n "$NS" replace -f "$TMP2" >/dev/null; then
        echo "   ConfigMap updated"
        echo "   NOTE: subPath mount — running pods see this only after a restart;"
        echo "         new pods get it immediately."
      else
        fail "ConfigMap: kubectl replace failed (or splice failed) — $NS/$CM unchanged"
      fi
    else
      fail "ConfigMap: kubectl get $NS/$CM failed (cluster unreachable?) — unchanged"
    fi
    rm -f "$TMP" "$TMP2"
  fi
fi
echo

# --- summary ---------------------------------------------------------------
if [ -n "$FAILURES" ]; then
  echo "DONE WITH WARNINGS (re-run is safe):" >&2
  printf '%s\n' "$FAILURES" | while IFS= read -r f; do
    [ -n "$f" ] && echo "  - $f" >&2
  done
  exit 1
fi
[ "$DRY_RUN" = 1 ] && echo "dry run complete — no changes made" || echo "all steps OK"