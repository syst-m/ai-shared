#!/usr/bin/env bash
# Check that .claude/skills/** still matches the copy embedded in k8s/claude-config.yaml.
#
# sync-claude-config.sh is a generator, not a live mount: it bakes every skill file into
# the `claude-skills` ConfigMap as literal data values. Edit a SKILL.md and do not re-run
# it, and the manifest — the only thing the pods mount — still carries the old text. The
# commit is clean, the diff looks right, and the pod is wrong. That already happened on
# this branch: 64251bc edited .claude/skills/ade-sandbox-deploy/SKILL.md without
# re-running the sync, and the embedded copy stayed stale until b82a2d3 caught up. A
# generator with no drift check drifts silently, so this is the check.
#
# Why not just re-run the generator and diff the output? Because sync-claude-config.sh
# hard-requires $SRC: ~/.claude must hold CLAUDE.md, rules.md, agents/*.md and skills/,
# and it dies without them. That is true on the laptop and false on a CI runner, where
# only this repo is checked out and the global ~/.claude is not committed anywhere. So
# the check must answer the question repo-only: does the half of the manifest that comes
# from *this* repo still agree with this repo?
#
# Hence a byte comparison rather than a semantic one. The generator flattens each path
# with `${rel//\//__}` (`decision-gate/SKILL.md` -> `decision-gate__SKILL.md`) and feeds
# it to `kubectl create configmap --from-file=`, so the ConfigMap value is the file's
# exact content — kubectl does no rewriting of a `--from-file` value. Verified: extracting
# `.data['ade-sandbox-deploy__SKILL.md']` from the live ConfigMap yields the same md5 as
# the file on disk. Two files therefore agree iff their bytes agree; no normalization, no
# tolerance for trailing whitespace, which is the whole point of the check.
#
# Scope: only this repo's `.claude/skills/**`. The manifest also carries the laptop's
# `~/.claude/skills/**` in the same ConfigMap, and those keys have no counterpart here —
# extra keys in the ConfigMap are ignored, not reported. The exclusions mirror the
# generator's own (`__pycache__/`, `.DS_Store`, `.gate-eval-cache.json`) so the two walks
# agree on what counts as a skill file.
#
#   ./k8s/check-claude-config-sync.sh
#   SKILLS=/tmp/x .claude/skills MANIFEST=/tmp/x.yaml ./k8s/check-claude-config-sync.sh
#
# Exit 0 = every repo skill file matches. Exit 1 = drift or a missing key (the pod cannot
# mount it at all). Exit 2 = the check itself could not run. Run it from CI
# (.github/workflows/claude-config-sync.yml) or by hand after any edit under .claude/.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Same derivation as sync-claude-config.sh: this script lives in k8s/, so the repo root
# is its parent. Works from any cwd, and CI can call it by path.
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
SKILLS="${SKILLS:-$REPO/.claude/skills}"
MANIFEST="${MANIFEST:-$SCRIPT_DIR/claude-config.yaml}"
CONFIGMAP="${CONFIGMAP:-claude-skills}"

SKILLS="$SKILLS" MANIFEST="$MANIFEST" CONFIGMAP="$CONFIGMAP" python3 - <<'PY'
import hashlib
import os
import sys

try:
    import yaml
except ImportError:
    sys.stderr.write(
        "check-claude-config-sync: PyYAML is required to read the generated manifest.\n"
        "  python3 -m pip install pyyaml\n"
    )
    sys.exit(2)

skills_root = os.environ["SKILLS"]
manifest = os.environ["MANIFEST"]
configmap_name = os.environ["CONFIGMAP"]

# Mirrors the generator's skip list; a file the generator never collected would otherwise
# be demanded here and reported as a missing key forever.
EXCLUDE_DIRS = {"__pycache__"}
EXCLUDE_FILES = {".DS_Store", ".gate-eval-cache.json"}

for path in (skills_root, manifest):
    if not os.path.exists(path):
        sys.stderr.write("check-claude-config-sync: no such file or directory: %s\n" % path)
        sys.exit(2)

with open(manifest, encoding="utf-8") as fh:
    # Three `---`-separated documents (claude-user-config, claude-agents, claude-skills),
    # so load them all and pick by name. Position is not a contract: the generator writes
    # them in order today, but a hand-added doc would silently move claude-skills.
    docs = [doc for doc in yaml.safe_load_all(fh) if isinstance(doc, dict)]

target = next(
    (
        doc
        for doc in docs
        if isinstance(doc.get("metadata"), dict) and doc["metadata"].get("name") == configmap_name
    ),
    None,
)
if target is None:
    sys.stderr.write(
        "check-claude-config-sync: no ConfigMap named %r in %s (found: %s)\n"
        % (configmap_name, manifest, ", ".join(str((d.get("metadata") or {}).get("name")) for d in docs))
    )
    sys.exit(2)

data = target.get("data") or {}
if not isinstance(data, dict):
    sys.stderr.write("check-claude-config-sync: %s .data is not a mapping\n" % configmap_name)
    sys.exit(2)

drifted, missing = [], []
checked = 0

for dirpath, dirnames, filenames in os.walk(skills_root):
    dirnames[:] = sorted(d for d in dirnames if d not in EXCLUDE_DIRS)
    for name in sorted(filenames):
        if name in EXCLUDE_FILES:
            continue
        full = os.path.join(dirpath, name)
        rel = os.path.relpath(full, skills_root)
        key = rel.replace(os.sep, "__")
        with open(full, "rb") as fh:
            raw = fh.read()
        file_md5 = hashlib.md5(raw).hexdigest()
        checked += 1

        embedded = data.get(key)
        if embedded is None:
            # Distinct failure: the key itself is absent, so the ConfigMap has nothing to
            # project at that path and the pod cannot mount the file at all. Not the same
            # thing as a stale value, which mounts fine and is simply wrong.
            missing.append((key, file_md5))
        elif hashlib.md5(embedded.encode("utf-8")).hexdigest() != file_md5:
            drifted.append((key, file_md5, hashlib.md5(embedded.encode("utf-8")).hexdigest()))

if not drifted and not missing:
    print("OK: %d skill files match %s" % (checked, manifest))
    sys.exit(0)

for key, file_md5, embedded_md5 in drifted:
    print("DRIFT   %s\n        file=%s  embedded=%s" % (key, file_md5, embedded_md5))
for key, file_md5 in missing:
    print("MISSING %s  (no such key in %s)\n        file=%s" % (key, configmap_name, file_md5))

sys.stdout.write(
    "FAIL: checked %d, drifted %d, missing %d — re-run "
    "k8s/sync-claude-config.sh and commit the regenerated manifest\n"
    % (checked, len(drifted), len(missing))
)
sys.exit(1)
PY