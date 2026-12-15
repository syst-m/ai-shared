#!/usr/bin/env bash
# Sync the laptop's user-level Claude Code config into the sandbox cluster.
#
# Regenerates k8s/claude-config.yaml from the live ~/.claude files and applies it:
#
#   claude-user-config  <-  ~/.claude/CLAUDE.md   (global preferences)
#                           ~/.claude/rules.md    (agent routing + governance layer)
#   claude-agents       <-  ~/.claude/agents/*.md (the agent library)
#   claude-skills       <-  ~/.claude/skills/**   +  .claude/skills/**  (this repo's)
#
# These are the pieces of "my Claude" that the images don't carry: the Dockerfiles
# install the CLI, and agent-config.yaml supplies settings.json / config.toml /
# mcp.json, but CLAUDE.md, rules.md, the agent definitions and the skill library live
# only in the home directory. Without them a sandbox Claude has no memory of the
# global preferences, cannot spawn any of the named subagents, and has no skills to
# invoke — so it re-derives work that a skill already encodes, at main-model cost.
#
# Three ConfigMaps rather than one because ConfigMap keys may not contain `/`: the
# agents and skills need to land in *directories* under ~/.claude (that is where
# Claude Code discovers them), while CLAUDE.md and rules.md sit directly in
# ~/.claude. Mounting one ConfigMap over all three layouts would put them in the
# wrong place.
#
# Skills are the one section with two sources — the laptop's ~/.claude/skills and
# this repo's .claude/skills — merged into a single claude-skills ConfigMap. The repo
# is authoritative on name collisions (its skills are version-controlled *for* the
# sandbox; the laptop's are personal), and the script warns on each collision.
#
# None of it is secret material — it's prose and scripts — so unlike the Secret
# scripts this one commits its output. kubectl does the YAML escaping, so a file with
# odd indentation or a trailing blank line can't corrupt the manifest.
#
#   ./k8s/sync-claude-config.sh            # regenerate + apply
#   SRC=/path/to/.claude ./k8s/sync-claude-config.sh
#   OUT=/tmp/probe.yaml ./k8s/sync-claude-config.sh --dry-run
#   ./k8s/sync-claude-config.sh --print-mount   # the skills volume/mount YAML fragment
set -euo pipefail

SRC="${SRC:-$HOME/.claude}"
NS="${NS:-ade-sandbox}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
REPO_SKILLS="${REPO_SKILLS:-$REPO/.claude/skills}"
OUT="${OUT:-$REPO/k8s/claude-config.yaml}"

[ -d "$SRC" ] || { echo "no such directory: $SRC" >&2; exit 1; }
[ -f "$SRC/CLAUDE.md" ] || { echo "missing $SRC/CLAUDE.md" >&2; exit 1; }
[ -f "$SRC/rules.md" ] || { echo "missing $SRC/rules.md" >&2; exit 1; }
compgen -G "$SRC/agents/*.md" >/dev/null || { echo "no agent specs in $SRC/agents/" >&2; exit 1; }
[ -d "$SRC/skills" ] || { echo "missing $SRC/skills" >&2; exit 1; }
[ -d "$REPO_SKILLS" ] || { echo "missing $REPO_SKILLS" >&2; exit 1; }

# `kubectl create configmap` has no --labels flag, so the part-of label the other
# ConfigMaps in this directory carry is injected into the emitted YAML instead.
# `^metadata:$` only ever matches the real metadata key — ConfigMap data values are
# block scalars indented under `data:`, so no content line sits at column 0.
label() {
  awk '/^metadata:$/{print; print "  labels:"; print "    app.kubernetes.io/part-of: ade-sandbox"; next} {print}'
}

# ---------------------------------------------------------------------------
# skills: collect (key, path) pairs from both sources into SK_KEYS/SK_PATHS.
#
# A ConfigMap key may not contain `/`, but `items[].path` *may* — so each file gets
# a flattened key (`decision-gate/SKILL.md` -> `decision-gate__SKILL.md`) and the
# mount rebuilds the real path from it. That is the same trick the StatefulSets
# already use for `mcp.json` -> `.mcp.json`, applied to a whole tree.
#
# Excluded, and why:
#   __pycache__/      interpreter-generated, not skill content
#   .gate-eval-cache.json  683 KB of generated eval cache — on its own it is 65% of
#                          the 1 MiB ConfigMap budget, and it is rebuilt on demand
#   .DS_Store         macOS
# ---------------------------------------------------------------------------
# SK_SEEN is a newline-delimited string rather than an associative array: the
# toolchain here is bash 3.2.57 (macOS ships no newer /bin/bash and there's no
# Homebrew bash), and `declare -A` is a bash 4 feature. The whole script stays
# 3.2-compatible for that reason.
SK_KEYS=()
SK_PATHS=()
SK_RELS=()
SK_SEEN=$'\n'
collect_skills() { # <dir> <key-prefix>
  local dir="$1" prefix="$2" f rel key
  [ -d "$dir" ] || return 0
  while IFS= read -r -d '' f; do
    rel="${f#"$dir"/}"
    case "$rel" in
      __pycache__/*|*/__pycache__/*) continue ;;
      .DS_Store|*/.DS_Store)         continue ;;
      .gate-eval-cache.json|*/.gate-eval-cache.json) continue ;;
    esac
    key="${prefix}${rel//\//__}"
    # Newline-anchored so a key that is a substring of another still compares exact.
    case "$SK_SEEN" in
      *"
$key
"*)
        # Repo wins over the laptop: it's the copy that's version-controlled here.
        echo "  warn: duplicate skill key '$key' — keeping the earlier source, dropping $f" >&2
        continue ;;
    esac
    SK_SEEN="$SK_SEEN$key"$'\n'
    # rel is the path *inside* the mount (skills/<name>/SKILL.md); f is the source
    # file. Both are needed: the ConfigMap items list wants rel, --from-file wants f.
    SK_KEYS+=("$key"); SK_PATHS+=("$f"); SK_RELS+=("$rel")
  done < <(find "$dir" -type f -print0 | sort -z)
}

# Repo first, so its entries win the collision test above.
collect_skills "$REPO_SKILLS" ""
collect_skills "$SRC/skills"  ""

# --print-mount: emit the exact `volumes:` entry the skills ConfigMap needs, so the
# StatefulSets (hand-written) can be checked against the ConfigMap (generated) in one
# command instead of by eye. The matching volumeMount is per-pod —
# /home/cmux/.claude/skills vs /home/orca/.claude/skills — so it isn't emitted here.
if [ "${1:-}" = "--print-mount" ]; then
  # Indented to drop straight into a StatefulSet's `volumes:` list (which sits at 4
  # spaces, making a volume entry 8 and its items 14). Emitting at the fragment's own
  # natural indent instead — 2/4/6/8 — silently produces a volume entry with no items,
  # because the `- key:` lines land as siblings of `- name:` rather than children of
  # `items:`. The indentation is the whole contract here, so it's fixed at the
  # StatefulSet's depth and the output is pasted verbatim.
  echo "# k8s/sync-claude-config.sh --print-mount  (${#SK_KEYS[@]} keys)"
  echo "# Paste under a StatefulSet's `volumes:`. The matching volumeMount is per-pod:"
  echo "#   - name: claude-skills"
  echo "#     mountPath: <home>/.claude/skills   # /home/cmux or /home/orca"
  echo "#     readOnly: true"
  echo "        - name: claude-skills"
  echo "          configMap:"
  echo "            name: claude-skills"
  echo "            items:"
  for i in "${!SK_KEYS[@]}"; do
    printf '              - key: %s\n                path: %s\n' "${SK_KEYS[$i]}" "${SK_RELS[$i]}"
  done
  exit 0
fi

skill_args=()
for i in "${!SK_KEYS[@]}"; do
  skill_args+=("--from-file=${SK_KEYS[$i]}=${SK_PATHS[$i]}")
done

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

  echo '---'

  kubectl -n "$NS" create configmap claude-skills \
    "${skill_args[@]}" -o yaml --dry-run=client | label
} > "$OUT"

agents=$(ls "$SRC"/agents/*.md | wc -l | tr -d ' ')
echo "wrote $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
echo "  claude-user-config: 2 keys"
echo "  claude-agents:      $agents keys"
echo "  claude-skills:      ${#SK_KEYS[@]} keys (repo $REPO_SKILLS + $SRC/skills)"

if [ "${1:-}" = "--dry-run" ]; then
  echo "--dry-run: not applied"
  exit 0
fi

# Server-side apply, not plain `kubectl apply`: client-side apply stores the whole
# object as JSON in the `kubectl.kubernetes.io/last-applied-configuration`
# annotation, and annotations are capped at 262144 bytes. claude-skills is ~291 KB of
# data, so a client-side apply dies with `metadata.annotations: Too long` long before
# it ever reaches the ConfigMap's real 1 MiB data limit. Server-side apply keeps
# field ownership in the API server and has no such annotation, leaving 1 MiB as the
# only ceiling. --force-conflicts adopts fields on the two ConfigMaps that were
# originally created client-side; without it SSA refuses to touch them.
kubectl apply --server-side --force-conflicts -f "$OUT"
echo "applied claude-user-config + claude-agents + claude-skills in $NS (server-side)"
echo "note: directory mounts (agents, skills) reach a running pod within ~1 min;"
echo "      subPath mounts (CLAUDE.md, rules.md) need a pod restart. See k8s/README.md."
