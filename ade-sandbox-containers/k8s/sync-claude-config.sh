#!/usr/bin/env bash
# Sync the laptop's user-level Claude Code config into the sandbox cluster.
#
# Regenerates k8s/claude-config.yaml from the live ~/.claude files and applies it:
#
#   claude-user-config  <-  ~/.claude/CLAUDE.md   (global preferences)
#                           ~/.claude/rules.md    (agent routing + governance layer)
#   claude-agents       <-  ~/.claude/agents/*.md (the agent library)
#
# These are the two pieces of "my Claude" that the images don't carry: the Dockerfiles
# install the CLI, and agent-config.yaml supplies settings.json / config.toml /
# mcp.json, but CLAUDE.md, rules.md and the agent definitions live only in the home
# directory. Without them a sandbox Claude has no memory of the global preferences and
# cannot spawn any of the named subagents.
#
# Two ConfigMaps rather than one because ConfigMap keys may not contain `/`: the agents
# need to land in a ~/.claude/agents/ *directory* (that is where Claude Code discovers
# them), while CLAUDE.md and rules.md sit directly in ~/.claude. Mounting one ConfigMap
# over both layouts would put the agents in the wrong place.
#
# Neither file is secret material — they're prose — so unlike the Secret scripts this
# one commits its output. kubectl does the YAML escaping, so a file with odd
# indentation or a trailing blank line can't corrupt the manifest.
#
#   ./k8s/sync-claude-config.sh            # regenerate + apply
#   SRC=/path/to/.claude ./k8s/sync-claude-config.sh
#   OUT=/tmp/probe.yaml ./k8s/sync-claude-config.sh --dry-run
set -euo pipefail

SRC="${SRC:-$HOME/.claude}"
NS="${NS:-ade-sandbox}"
OUT="${OUT:-$(cd "$(dirname "$0")" && pwd)/claude-config.yaml}"

[ -d "$SRC" ] || { echo "no such directory: $SRC" >&2; exit 1; }
[ -f "$SRC/CLAUDE.md" ] || { echo "missing $SRC/CLAUDE.md" >&2; exit 1; }
[ -f "$SRC/rules.md" ] || { echo "missing $SRC/rules.md" >&2; exit 1; }
compgen -G "$SRC/agents/*.md" >/dev/null || { echo "no agent specs in $SRC/agents/" >&2; exit 1; }

# `kubectl create configmap` has no --labels flag, so the part-of label the other
# ConfigMaps in this directory carry is injected into the emitted YAML instead.
# `^metadata:$` only ever matches the real metadata key — ConfigMap data values are
# block scalars indented under `data:`, so no content line sits at column 0.
label() {
  awk '/^metadata:$/{print; print "  labels:"; print "    app.kubernetes.io/part-of: ade-sandbox"; next} {print}'
}

{
  kubectl -n "$NS" create configmap claude-user-config \
    --from-file="CLAUDE.md=$SRC/CLAUDE.md" \
    --from-file="rules.md=$SRC/rules.md" \
    -o yaml --dry-run=client | label

  echo '---'

  # One key per agent file, named exactly after the file: architect.md, debugger.md, ...
  agent_args=()
  for f in "$SRC"/agents/*.md; do
    agent_args+=("--from-file=$(basename "$f")=$f")
  done
  kubectl -n "$NS" create configmap claude-agents \
    "${agent_args[@]}" -o yaml --dry-run=client | label
} > "$OUT"

agents=$(ls "$SRC"/agents/*.md | wc -l | tr -d ' ')
echo "wrote $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes; claude-user-config: 2 keys, claude-agents: $agents keys)"

if [ "${1:-}" = "--dry-run" ]; then
  echo "--dry-run: not applied"
  exit 0
fi

kubectl apply -f "$OUT"
echo "applied claude-user-config + claude-agents in $NS"
echo "note: pods pick the new content up on their next start (see k8s/README.md)."
