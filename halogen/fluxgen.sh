#!/usr/bin/env bash
#
# fluxgen.sh — generate, edit, or vary images with the halogen-flash-server NPU
# image model (flux2-klein-4b), from a plain prompt string.
#
#   ./fluxgen.sh "a red fox in snow"                      # generate 512x512
#   ./fluxgen.sh -s 1024x1024 "a red fox in snow"         # generate 1024x1024 (~10s)
#   ./fluxgen.sh -n 3 -S 7 "a red fox in snow"            # 3 images, seeded
#   ./fluxgen.sh -e ~/Downloads/cat.png "make it a sketch" # edit an existing image
#   ./fluxgen.sh -v ~/Downloads/cat.png                    # variations, no prompt
#   ./fluxgen.sh -o /tmp/fox.png "a red fox in snow"      # explicit output path
#
# Images land in ~/Downloads as <YYYYmmdd-HHMMSS>-<prompt-slug>[-i].png unless -o
# says otherwise. Only curl and python3 are needed; the API contract lives in
# ~/.claude/mcps/halogen-npu/server.py, which documents every field.
#
# Env overrides: HALOGEN_BASE_URL, HALOGEN_IMAGE_MODEL.

set -euo pipefail

BASE_URL="${HALOGEN_BASE_URL:-http://10.10.111.3:1243/v1}"
MODEL="${HALOGEN_IMAGE_MODEL:-flux2-klein-4b}"
OUT_DIR="${HOME}/Downloads"
SIZE="512x512"
COUNT=1
SEED=""
MODE="generate"
IMAGE=""
PROMPT=""
OUT=""
TIMEOUT=120

die() { printf 'fluxgen: %s\n' "$1" >&2; exit 1; }

usage() {
  sed -n '3,22p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--prompt)  PROMPT="${2:-}"; shift 2 ;;
    -s|--size)    SIZE="${2:-}";   shift 2 ;;
    -n|--n)       COUNT="${2:-}";  shift 2 ;;
    -S|--seed)    SEED="${2:-}";   shift 2 ;;
    -m|--model)   MODEL="${2:-}";  shift 2 ;;
    -e|--edit)    MODE="edit";  IMAGE="${2:-}"; shift 2 ;;
    -v|--vary)    MODE="vary";  IMAGE="${2:-}"; shift 2 ;;
    -o|--out)     OUT="${2:-}";    shift 2 ;;
    -d|--dir)     OUT_DIR="${2:-}"; shift 2 ;;
    -t|--timeout) TIMEOUT="${2:-}"; shift 2 ;;
    -h|--help)    usage ;;
    -*)           die "unknown flag: $1 (try --help)" ;;
    *)            PROMPT="$1"; shift ;;
  esac
done

[[ -n "$PROMPT" || "$MODE" == "vary" ]] || die "a prompt is required (or use --edit/--vary)"
[[ "$MODE" == "generate" || -n "$IMAGE" ]] || die "--$MODE needs an image file"
[[ "$MODE" == "generate" || -f "$IMAGE" ]] || die "no such image file: $IMAGE"
[[ "$MODE" == "vary" || -n "$PROMPT" ]] || die "$MODE needs a prompt"

# --- call the API, writing the response to a file (a 1024x1024 body is too big for argv) ---
tmp="$(mktemp -t fluxgen)"
trap 'rm -f "$tmp"' EXIT

case "$MODE" in
  generate)
    # Build the JSON body with python so quoting/escaping can't go wrong.
    body="$(python3 -c '
import json, sys
payload = {"model": sys.argv[1], "prompt": sys.argv[2], "size": sys.argv[3], "n": int(sys.argv[4])}
if sys.argv[5]:
    payload["seed"] = int(sys.argv[5])
print(json.dumps(payload))' "$MODEL" "$PROMPT" "$SIZE" "$COUNT" "$SEED")"
    url="$BASE_URL/images/generations"
    code="$(curl -sS --max-time "$TIMEOUT" -o "$tmp" -w '%{http_code}' \
             -H 'Content-Type: application/json' -d "$body" "$url")"
    ;;

  edit|vary)
    # Both take OpenAI's multipart shape. Edits need a prompt; variations ignore it.
    args=(-F "model=$MODEL" -F "n=$COUNT" -F "response_format=b64_json" -F "image=@$IMAGE")
    [[ "$MODE" == "edit" ]] && args+=(-F "prompt=$PROMPT" -F "size=$SIZE")
    [[ -n "$SEED" ]] && args+=(-F "seed=$SEED")
    url="$BASE_URL/images/${MODE}s"   # edits | variations
    code="$(curl -sS --max-time "$TIMEOUT" -o "$tmp" -w '%{http_code}' "${args[@]}" "$url")"
    ;;
esac

[[ "$code" == 2* ]] || die "$url returned HTTP $code: $(head -c 400 "$tmp")"

# --- name the outputs: <timestamp>-<slug>[-i].png ---
if [[ -n "$OUT" ]]; then
  prefix="$OUT"
else
  mkdir -p "$OUT_DIR"
  slug="$(printf '%s' "${PROMPT:-variation}" | tr '[:upper:]' '[:lower:]' \
          | tr -cs '[:alnum:]' '-' | sed -E 's/^-+//; s/-+$//' | cut -c1-40)"
  prefix="$OUT_DIR/$(date +%Y%m%d-%H%M%S)-${slug:-image}"
fi

# --- decode every b64_json in the response (n>1 writes -1, -2, ...) ---
python3 -c '
import base64, json, sys
path, prefix = sys.argv[1], sys.argv[2]
data = json.load(open(path)).get("data", [])
if not data:
    sys.exit("fluxgen: response contained no images")
for i, item in enumerate(data):
    if "b64_json" in item:
        out = prefix if len(data) == 1 else f"{prefix}-{i + 1}"
        if not out.lower().endswith(".png"):
            out += ".png"
        with open(out, "wb") as fh:
            fh.write(base64.b64decode(item["b64_json"]))
        print(out)
    elif "url" in item:
        print(item["url"])
' "$tmp" "$prefix"
