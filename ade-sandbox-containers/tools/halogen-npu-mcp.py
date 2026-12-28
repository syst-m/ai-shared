#!/usr/bin/env python3
"""halogen-npu MCP server — the 7 halogen-flash-server NPU tools over stdio.

WHY THIS EXISTS: the ~/.claude/skills/npu* skills have documented these tools
(mcp__halogen-npu__decide / embed / generate_image / edit_image / vary_image /
omni_chat / generate_speech) for a while, but the server behind them was never
built — agents fell back to reading the skills and hand-rolling curl calls,
spending main-model tokens on plumbing this server should own. This is that
server: stdlib-only (no `mcp` SDK, no pip), a hand-rolled JSON-RPC 2.0 stdio
transport (newline-delimited JSON on stdin/stdout), so it runs as
`python3 halogen-npu-mcp.py` on the laptop and in the sandbox containers
(python3.12) with nothing installed. stdout is reserved for JSON-RPC only —
every diagnostic goes to stderr.

The tool contracts below were verified LIVE against the gateway on
2026-12-27/28, not copied from the skill docs. Where the two disagree, this
file is right.

Deploy / update (idempotent, safe to re-run):

    tools/deploy-halogen-npu-mcp.sh            # laptop + sandbox + ConfigMap
    tools/deploy-halogen-npu-mcp.sh --dry-run  # print the plan, touch nothing

Gateway quirks this defends against:
  - /v1/systemone contract errors arrive as HTTP 422 with error type
    "server_error"; errors are classified by status + message, never by the
    `type` string alone.
  - decide serves choice|score|noul ONLY (the wider skill-doc set —
    multiple/number/date/box/boxes/text — is rejected by this gateway) and
    requires `instructions` on every question type, noul included.
  - /v1/images/edits and /variations are multipart/form-data, NOT JSON; the
    model has no mask support, and it silently answers unsupported edit sizes
    at 512x512 (normalized client-side here).
  - /v1/audio/speech returns RAW audio bytes, not a JSON envelope.
  - The gateway silently falls through unknown chat models to a Qwen backend;
    omni_chat rejects decision models and warns when the returned model
    differs from the requested one.
"""

import base64
import json
import os
import sys
import urllib.error
import urllib.request
import uuid

SERVER_NAME = "halogen-npu"
SERVER_VERSION = "1.0.0"
DEFAULT_PROTOCOL = "2024-11-05"

# --- config ---------------------------------------------------------------
# Key: first of these found wins. Never logged, never echoed. The server still
# starts without a key — every tool call then returns a clear isError instead.
API_KEY = (
    os.environ.get("ANTHROPIC_AUTH_TOKEN")
    or os.environ.get("ANTHROPIC_API_KEY")
    or ""
)
# Base URL: HALOGEN_NPU_BASE_URL overrides ANTHROPIC_BASE_URL — the laptop's
# zshrc points ANTHROPIC_BASE_URL at a local Claude Code proxy that does not
# serve /v1/systemone, so pinning the NPU gateway separately is the difference
# between a working laptop deploy and a broken one. Default is the gateway.
BASE_URL = (
    os.environ.get("HALOGEN_NPU_BASE_URL")
    or os.environ.get("ANTHROPIC_BASE_URL")
    or "https://ai.systm.icu"
).rstrip("/")

MISSING_KEY_MSG = (
    "halogen-npu gateway key not configured: set ANTHROPIC_AUTH_TOKEN or "
    "ANTHROPIC_API_KEY in the server's environment. The server starts without "
    "it, but every tool call needs it."
)

# Per-tool timeouts (seconds). Single attempt, no retries — the NPU is an
# optimization, not a dependency; on failure the caller answers directly.
TIMEOUTS = {
    "decide": 30,
    "embed": 30,
    "generate_speech": 60,
    "omni_chat": 60,
    "generate_image": 180,
    "edit_image": 180,
    "vary_image": 180,
}

# The only question types this gateway's /v1/systemone validator accepts.
DECIDE_TYPES = ("choice", "score", "noul")
DECIDE_QUESTIONS_CAP = 16  # client-side convention; the gateway doesn't enforce

EMBED_MODEL = "embeddinggemma-2"
DECIDE_MODEL = "d1-2B"
IMAGE_MODEL = "flux2-klein-4b"
OMNI_MODEL = "LFM3-Omni-2B"
OMNI_ALLOWED_MODELS = {OMNI_MODEL}
OMNI_DECISION_MODELS = ("d1-", "d3-", "decider-4b")  # rejected here, loudly

IMAGE_SIZES = [
    "auto", "256x256", "512x512", "768x512", "512x768", "768x768",
    "1024x576", "576x1024", "1024x768", "768x1024", "1024x1024",
    "640x512", "512x640", "1024x448", "448x1024", "896x512", "512x896",
    "1024x512", "512x1024", "1024x640", "640x1024",
]
# edits/variations: the model only honors these as requested; anything else is
# silently answered at 512x512, so we clamp and say so.
EDIT_SIZES = {"auto", "512x512", "1024x1024"}

SPEECH_VOICES = [
    "female", "male", "alloy", "ash", "ballad", "coral", "echo", "fable",
    "nova", "onyx", "sage", "shimmer", "verse",
]
SPEECH_INPUT_CAP = 4096  # chars, client-side
EMBED_MEDIA_CAP = 64  # media items per request, client-side

# --- HTTP -----------------------------------------------------------------


class GatewayError(Exception):
    """Gateway/network failure. `.text` is the caller-facing message."""


def _describe_error(status, body):
    """Parse the gateway error envelope {"error": {"message", ...}}.

    Deliberately does NOT branch on the error's `type` string: /v1/systemone
    delivers contract errors as HTTP 422 with type "server_error", so typing
    by `type` misclassifies. Status + message is the contract.
    """
    message = None
    try:
        j = json.loads(body)
        err = j.get("error")
        if isinstance(err, dict):
            message = err.get("message")
        elif isinstance(err, str):
            message = err
        if not message:
            message = j.get("message") or j.get("detail")
    except Exception:
        pass
    if not message:
        message = (body or b"").decode("utf-8", "replace")[:300] or "<empty body>"
    if status is None:
        return "halogen-npu gateway unreachable: %s" % message
    return "halogen-npu gateway error (HTTP %s): %s" % (status, message)


def gateway_post(path, tool, body=None, payload=None, content_type=None):
    """POST to {BASE_URL}{path}; returns (status, body_bytes, headers).

    Raises GatewayError on any non-2xx or transport failure. Single attempt.
    """
    if not API_KEY:
        raise GatewayError(MISSING_KEY_MSG)
    if body is None:
        body = json.dumps(payload).encode("utf-8")
        content_type = content_type or "application/json"
    req = urllib.request.Request(BASE_URL + path, data=body, method="POST")
    req.add_header("Authorization", "Bearer " + API_KEY)
    req.add_header("Content-Type", content_type)
    req.add_header("Accept", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUTS.get(tool, 60)) as r:
            # r.headers is an email.message.Message — keep it, its .get() is
            # case-insensitive (servers vary on header casing).
            return r.status, r.read(), r.headers
    except urllib.error.HTTPError as e:
        raise GatewayError(_describe_error(e.code, e.read()))
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise GatewayError(_describe_error(None, str(e).encode()))


def gateway_json(tool, path, payload, content_type=None):
    """POST and require a JSON object back. Raises GatewayError otherwise."""
    _, body, _ = gateway_post(path, tool, payload=payload, content_type=content_type)
    try:
        return json.loads(body)
    except Exception:
        snippet = body.decode("utf-8", "replace")[:300]
        raise GatewayError("halogen-npu gateway returned non-JSON: " + snippet)


# --- tool implementations ------------------------------------------------
# Each returns a list of MCP content blocks:
#   {"type": "text", "text": ...} or {"type": "image", "data": b64, "mimeType": ...}
# Any ToolError raised becomes an isError tool result.


class ToolError(Exception):
    """Client-side or gateway failure surfaced as MCP isError content."""


def _text(obj):
    return json.dumps(obj, ensure_ascii=False)


def _check_n(a, tool):
    """n is advertised 1-4 in every image schema; clients don't enforce
    inputSchema, so enforce it here before the gateway sees it."""
    n = a.get("n")
    if n is None:
        return None
    if isinstance(n, bool) or not isinstance(n, int) or not (1 <= n <= 4):
        raise ToolError("%s: 'n' must be an integer 1-4 (got %r)" % (tool, n))
    return n


def _image_blocks(resp, note, expected_images=1):
    """Shared generations/edits envelope -> image blocks + a short text line."""
    data = resp.get("data") if isinstance(resp.get("data"), list) else []
    blocks = [{"type": "text", "text": note}]
    got = 0
    for item in data:
        if not isinstance(item, dict):
            continue
        b64 = item.get("b64_json")
        if b64:
            got += 1
            blocks.append({"type": "image", "data": b64, "mimeType": "image/png"})
    if not got:
        # Defensive: unexpected envelope shape — surface the raw JSON.
        blocks[0]["text"] += " (no image data in response; raw JSON follows)"
        blocks.append({"type": "text", "text": _text(resp)})
    return blocks


def tool_decide(a):
    state = a.get("state")
    if state is None:
        raise ToolError("decide: 'state' is required (string or JSON object/array)")
    if not isinstance(state, str):
        if isinstance(state, (dict, list)):
            state = json.dumps(state, ensure_ascii=False)
        else:
            raise ToolError("decide: 'state' must be a string or a JSON object/array")
    questions = a.get("questions")
    if not isinstance(questions, dict) or not questions:
        raise ToolError("decide: 'questions' must be a non-empty object map "
                        "{name: {type, instructions, criteria?}}")
    if len(questions) > DECIDE_QUESTIONS_CAP:
        raise ToolError("decide: %d questions in one call; the cap is %d — "
                        "split across calls (one call = one NPU pass over state)"
                        % (len(questions), DECIDE_QUESTIONS_CAP))
    for name, q in questions.items():
        if not isinstance(q, dict):
            raise ToolError("decide: question %r must be an object "
                            "{type, instructions, criteria?}" % name)
        qtype = q.get("type")
        if qtype not in DECIDE_TYPES:
            raise ToolError("decide: question %r has type %r — this gateway only "
                            "supports choice|score|noul (the wider skill-doc set "
                            "multiple/number/date/box/boxes/text is rejected by "
                            "/v1/systemone)" % (name, qtype))
        if not isinstance(q.get("instructions"), str) or not q["instructions"].strip():
            raise ToolError("decide: question %r is missing 'instructions' — the "
                            "gateway requires them on every question type, "
                            "noul included" % name)
        criteria = q.get("criteria")
        if qtype == "choice":
            if not isinstance(criteria, dict) or not (2 <= len(criteria) <= 10):
                raise ToolError("decide: choice question %r needs criteria as an "
                                "object of 2-10 options "
                                "{option: description_or_null}" % name)
        elif qtype == "score":
            if not isinstance(criteria, list) or len(criteria) < 2:
                raise ToolError("decide: score question %r needs criteria as a "
                                "list of at least 2 level descriptions, "
                                "level 0 first (a one-level scale has nothing "
                                "to discriminate)" % name)
    media = a.get("media")
    if media is not None:
        if not isinstance(media, list):
            raise ToolError("decide: 'media' must be a list of data-URL strings")
        for m in media:
            if isinstance(m, str):
                if not m.startswith("data:"):
                    raise ToolError("decide: media entries must be data-URL "
                                    "strings ('data:...;base64,...')")
            elif isinstance(m, dict):
                # {"type": "video", ...} objects are accepted but unverified
                # against this gateway — passed through, risk documented in the
                # tool description.
                pass
            else:
                raise ToolError("decide: media entries must be data-URL strings "
                                "(or {\"type\": \"video\", ...} objects)")
    body = {
        "model": a.get("model") or DECIDE_MODEL,
        "state": state,
        "questions": questions,
    }
    if media is not None:
        body["media"] = media
    resp = gateway_json("decide", "/v1/systemone", body)
    answers = resp.get("answers")
    out = {"answers": answers}
    if resp.get("usage") is not None:
        out["usage"] = resp["usage"]
    return [{"type": "text", "text": _text(out)}]


def tool_embed(a):
    inp = a.get("input")
    if inp is None:
        raise ToolError("embed: 'input' is required (string or array)")
    images = a.get("images") or []
    audio = a.get("audio") or []
    if not isinstance(images, list) or not isinstance(audio, list):
        raise ToolError("embed: 'images' and 'audio' must be arrays")
    if len(images) + len(audio) > EMBED_MEDIA_CAP:
        raise ToolError("embed: %d media items in one request; the cap is %d"
                        % (len(images) + len(audio), EMBED_MEDIA_CAP))
    body = {"model": a.get("model") or EMBED_MODEL}
    if images or audio:
        # Multimodal parts are INLINE base64 only — the server never fetches
        # URLs. Build the content list client-side.
        texts = inp if isinstance(inp, list) else [inp]
        parts = []
        for t in texts:
            if isinstance(t, str):
                parts.append({"type": "text", "text": t})
            else:
                parts.append(t)
        for url in images:
            if not isinstance(url, str) or not url.startswith("data:"):
                raise ToolError("embed: 'images' entries must be data-URL strings")
            parts.append({"type": "image_url", "image_url": {"url": url}})
        for item in audio:
            if not isinstance(item, dict) or not item.get("data"):
                raise ToolError("embed: 'audio' entries must be "
                                "{data: <base64>, format: <e.g. wav>}")
            parts.append({"type": "input_audio",
                          "input_audio": {"data": item["data"],
                                          "format": item.get("format", "wav")}})
        body["input"] = parts
    else:
        body["input"] = inp
    if a.get("prompt_name"):
        body["prompt_name"] = a["prompt_name"]
    if a.get("dimensions") is not None:
        body["dimensions"] = a["dimensions"]
    resp = gateway_json("embed", "/v1/embeddings", body)
    data = resp.get("data")
    if not isinstance(data, list) or not data:
        raise GatewayError("embed: gateway response had no 'data' embeddings: "
                           + _text(resp)[:300])
    embeddings = [item["embedding"] for item in
                  sorted(data, key=lambda i: i.get("index", 0))]
    return [{"type": "text", "text": _text(embeddings)}]


def tool_generate_image(a):
    prompt = a.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        raise ToolError("generate_image: 'prompt' is required and must be "
                        "non-empty")
    size = a.get("size") or "auto"
    if size not in IMAGE_SIZES:
        raise ToolError("generate_image: size %r is not in the served set: %s"
                        % (size, ", ".join(IMAGE_SIZES)))
    body = {
        "model": a.get("model") or IMAGE_MODEL,
        "prompt": prompt,
        "size": size,
        # response_format is forced: MCP image blocks need base64, not a URL.
        "response_format": "b64_json",
    }
    n = _check_n(a, "generate_image")
    if n is not None:
        body["n"] = n
    if a.get("seed") is not None:
        body["seed"] = a["seed"]
    resp = gateway_json("generate_image", "/v1/images/generations", body)
    note = "generated %s image(s) via %s (size %s, quality %s, format %s)" % (
        len(resp.get("data") or []), body["model"], resp.get("size", size),
        resp.get("quality", "?"), resp.get("output_format", "png"))
    return _image_blocks(resp, note)


def _decode_image_arg(value, label):
    """Accept a data-URL or bare-base64 string; return raw PNG bytes."""
    if not isinstance(value, str) or not value.strip():
        raise ToolError("%s: required" % label)
    if value.startswith("data:"):
        head, sep, b64 = value.partition(",")
        if not sep:
            raise ToolError("%s: data URL has no ',' separator before the "
                            "base64 payload" % label)
    else:
        b64 = value
    try:
        return base64.b64decode(b64, validate=False)
    except Exception:
        raise ToolError("%s: not valid base64 (pass a data URL or bare "
                        "base64 PNG)" % label)


def _multipart_body(fields, files):
    """Hand-built multipart/form-data (stdlib has none). Returns (body, ctype)."""
    boundary = uuid.uuid4().hex
    buf = bytearray()
    for name, value in fields:
        buf += ("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n"
                % (boundary, name)).encode()
        buf += str(value).encode() + b"\r\n"
    for name, filename, content in files:
        buf += ("--%s\r\nContent-Disposition: form-data; name=\"%s\"; "
                "filename=\"%s\"\r\nContent-Type: image/png\r\n\r\n"
                % (boundary, name, filename)).encode()
        buf += content + b"\r\n"
    buf += ("--%s--\r\n" % boundary).encode()
    return bytes(buf), "multipart/form-data; boundary=%s" % boundary


def _edit_size(a, note_prefix):
    """Clamp edit sizes the model silently answers at 512x512. -> (size, note)"""
    size = a.get("size")
    if not size:
        return None, ""
    if size in EDIT_SIZES:
        return size, ""
    return "512x512", ("%s: requested size %r is not honored by the edit model; "
                       "clamped to 512x512" % (note_prefix, size))


def tool_edit_image(a):
    prompt = a.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        raise ToolError("edit_image: 'prompt' is required (the edit "
                        "instruction)")
    png = _decode_image_arg(a.get("image"), "edit_image: 'image'")
    size, note = _edit_size(a, "edit_image")
    fields = [("model", a.get("model") or IMAGE_MODEL), ("prompt", prompt)]
    if size:
        fields.append(("size", size))
    if a.get("seed") is not None:
        fields.append(("seed", a["seed"]))
    n = _check_n(a, "edit_image")
    if n is not None:
        fields.append(("n", n))
    body, ctype = _multipart_body(fields, [("image", "image.png", png)])
    resp = gateway_json("edit_image", "/v1/images/edits", body=body,
                        content_type=ctype)
    text = "edited via %s (size %s, quality %s)" % (
        fields[0][1], resp.get("size", size or "?"), resp.get("quality", "?"))
    if note:
        text = note + " — " + text
    return _image_blocks(resp, text)


def tool_vary_image(a):
    # No prompt field: variations are a promptless re-draw. Same size policy.
    png = _decode_image_arg(a.get("image"), "vary_image: 'image'")
    size, note = _edit_size(a, "vary_image")
    fields = [("model", a.get("model") or IMAGE_MODEL)]
    if size:
        fields.append(("size", size))
    if a.get("seed") is not None:
        fields.append(("seed", a["seed"]))
    n = _check_n(a, "vary_image")
    if n is not None:
        fields.append(("n", n))
    body, ctype = _multipart_body(fields, [("image", "image.png", png)])
    _, raw, _ = gateway_post("/v1/images/variations", "vary_image", body=body,
                             content_type=ctype)
    try:
        resp = json.loads(raw)
    except Exception:
        raise GatewayError("vary_image: gateway returned non-JSON: "
                           + raw.decode("utf-8", "replace")[:300])
    data = resp.get("data") if isinstance(resp.get("data"), list) else []
    got = [i for i in data if isinstance(i, dict) and i.get("b64_json")]
    if not got:
        # Response shape for /variations was inferred from the edits family
        # (not observed live) — degrade to raw JSON rather than guess.
        return [{"type": "text", "text":
                 "vary_image: response did not include image data; raw JSON "
                 "follows. " + _text(resp)}]
    text = ("varied via %s (%d image(s), size %s%s)"
            % (fields[0][1], len(got), resp.get("size", size or "?"),
               " — " + note if note else ""))
    return _image_blocks(resp, text)


def tool_omni_chat(a):
    messages = a.get("messages")
    prompt = a.get("prompt")
    if not messages and not (isinstance(prompt, str) and prompt.strip()):
        raise ToolError("omni_chat: provide 'messages' ([{role, content}]) or "
                        "'prompt' (string, becomes a user message)")
    if not messages:  # None OR [] — an empty list with a prompt is valid
        messages = [{"role": "user", "content": prompt}]
    if not isinstance(messages, list) or not messages:
        raise ToolError("omni_chat: 'messages' must be a non-empty array of "
                        "{role, content}")
    model = a.get("model") or OMNI_MODEL
    low = str(model).lower()
    if any(low.startswith(p) or low == p for p in OMNI_DECISION_MODELS):
        raise ToolError("omni_chat: %r is a decision model — this endpoint "
                        "serves %s only; use the decide tool for choice/"
                        "score/noul" % (model, OMNI_MODEL))
    images = a.get("images") or []
    audio = a.get("audio") or []
    if images or audio:
        # Attach multimodal parts to the last message, OpenAI content shape.
        # Audio is sent as input_audio parts; tolerance for gateway variation
        # is in the response handling, not here.
        msgs = [dict(m) for m in messages]
        last = msgs[-1]
        parts = ([{"type": "text", "text": last["content"]}]
                 if isinstance(last.get("content"), str) else list(last.get("content") or []))
        for url in images:
            parts.append({"type": "image_url", "image_url": {"url": url}})
        for item in audio:
            parts.append({"type": "input_audio",
                          "input_audio": {"data": item.get("data", ""),
                                          "format": item.get("format", "wav")}})
        last["content"] = parts
        messages = msgs
    body = {"model": model, "messages": messages}
    if a.get("audio_out"):
        body["modalities"] = ["text", "audio"]
        body["audio"] = {"voice": a.get("voice") or "alloy", "format": "wav"}
    else:
        body["modalities"] = ["text"]
    if a.get("max_tokens") is not None:
        body["max_tokens"] = a["max_tokens"]
    resp = gateway_json("omni_chat", "/v1/chat/completions", body)
    choices = resp.get("choices") or []
    msg = (choices[0].get("message") if choices else {}) or {}
    blocks = []
    warnings = []
    if model not in OMNI_ALLOWED_MODELS:
        warnings.append("note: requested model %r is not in the verified "
                        "allowlist {%s} — the gateway may silently fall "
                        "through unknown models to another backend"
                        % (model, ", ".join(sorted(OMNI_ALLOWED_MODELS))))
    returned = resp.get("model")
    if returned and returned != model:
        warnings.append("warning: gateway returned model %r for requested %r"
                        % (returned, model))
    content = msg.get("content")
    if isinstance(content, list):
        # tolerate parts-shaped text content
        content = "".join(p.get("text", "") for p in content
                          if isinstance(p, dict))
    if content:
        blocks.append({"type": "text", "text":
                       ("\n".join(warnings) + "\n" if warnings else "")
                       + str(content)})
    speech = msg.get("audio")
    if isinstance(speech, dict) and speech.get("data"):
        blocks.append({"type": "text", "text": _text({
            "transcript": speech.get("transcript"),
            "audio_b64": speech["data"],
            "content_type": "audio/wav",
        })})
    if not blocks:
        blocks = [{"type": "text", "text": "omni_chat: empty response. "
                   + _text(resp)[:500]}]
    if warnings and blocks[0]["type"] == "text" and not blocks[0]["text"].startswith(
            "note:") and not blocks[0]["text"].startswith("warning:"):
        blocks.insert(0, {"type": "text", "text": "\n".join(warnings)})
    return blocks


def tool_generate_speech(a):
    text = a.get("input")
    if not isinstance(text, str) or not text.strip():
        raise ToolError("generate_speech: 'input' is required (text to speak)")
    if len(text) > SPEECH_INPUT_CAP:
        raise ToolError("generate_speech: 'input' is %d chars; the cap is %d "
                        "— split the text and speak it in parts"
                        % (len(text), SPEECH_INPUT_CAP))
    voice = a.get("voice") or "alloy"  # gateway requires one; client supplies
    if voice not in SPEECH_VOICES:
        raise ToolError("generate_speech: voice %r is not supported. The "
                        "gateway accepts: %s (LFM3 vendor names like ryan/"
                        "aiden are NOT accepted)" % (voice, ", ".join(SPEECH_VOICES)))
    fmt = a.get("response_format") or "wav"
    if fmt not in ("wav", "pcm"):
        raise ToolError("generate_speech: response_format must be 'wav' or "
                        "'pcm'")
    body = {
        "model": a.get("model") or OMNI_MODEL,
        "input": text,
        "voice": voice,
        "response_format": fmt,
    }
    if a.get("seed") is not None:
        body["seed"] = a["seed"]
    # RAW audio bytes come back, not JSON — encode to base64 JSON for MCP.
    _, raw, headers = gateway_post("/v1/audio/speech", "generate_speech",
                                   payload=body)
    ctype = headers.get("Content-Type", "audio/" + fmt)
    if "application/json" in ctype:
        # A 200 with a JSON *object* here is an error envelope in disguise.
        # A JSON array (or anything else) is not an envelope — only a dict
        # gets the error treatment; j.get on a list would raise inside the
        # swallowed except and base64 the JSON out as "audio".
        try:
            j = json.loads(raw)
        except Exception:
            j = None
        if isinstance(j, dict):
            raise GatewayError(
                _describe_error(200, raw) if j.get("error")
                else "unexpected JSON for audio: " + _text(j)[:300])
    try:
        sample_rate = int(headers.get("x-sample-rate") or 24000)
    except (TypeError, ValueError):
        sample_rate = 24000
    return [{"type": "text", "text": _text({
        "content_type": ctype.split(";")[0].strip(),
        "content_length": len(raw),
        "sample_rate": sample_rate,
        "b64_json": base64.b64encode(raw).decode("ascii"),
    })}]


TOOLS_IMPL = {
    "decide": tool_decide,
    "embed": tool_embed,
    "generate_image": tool_generate_image,
    "edit_image": tool_edit_image,
    "vary_image": tool_vary_image,
    "omni_chat": tool_omni_chat,
    "generate_speech": tool_generate_speech,
}

# --- tool declarations -----------------------------------------------------

TOOLS = [
    {
        "name": "decide",
        "description": (
            "Zero-main-token classification, scoring, or yes/no judgment via "
            "d1-2B (halogen-flash-server NPU). Use whenever a question has a "
            "fixed, small answer set — triage/routing/categorization against "
            "2-10 known options, an 'is this X?' yes/no gate, rating quality/"
            "severity on a 0-N scale — instead of spending main-model tokens "
            "reasoning over it. Batch up to 16 questions into one pass over "
            "'state'; extra questions in the same call are free, one call per "
            "item for many items. THIS GATEWAY SERVES choice|score|noul ONLY "
            "(multiple/number/date/box/boxes/text are rejected) and EVERY "
            "question requires 'instructions', noul included. Read "
            "'confidence' with choice/score: ~0.5 across two options means "
            "genuinely ambiguous — flag it, don't pass it through. Not for "
            "generation, open-ended analysis, or unknown option sets. If the "
            "endpoint errors, answer directly and say so — no retry loops."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "state": {
                    "description": "The text (or JSON object/array) being "
                                   "judged. Objects/arrays are serialized.",
                },
                "questions": {
                    "type": "object",
                    "description": "1-16 questions: {name: {type, "
                                   "instructions, criteria?}}. type is one of "
                                   "choice|score|noul ONLY; instructions is "
                                   "required on every question; choice "
                                   "criteria = {option: description|null} "
                                   "(2-10 options); score criteria = ordered "
                                   "list of level descriptions, level 0 first.",
                },
                "media": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Optional list of data-URL strings "
                                   "('data:image/png;base64,...') so the "
                                   "model can judge a picture. "
                                   "{\"type\": \"video\", ...} objects are "
                                   "accepted but UNVERIFIED against this "
                                   "gateway — expect possible 422s.",
                },
                "model": {
                    "type": "string",
                    "description": "Override the decision model "
                                   "(default: d1-2B).",
                },
            },
            "required": ["state", "questions"],
        },
    },
    {
        "name": "embed",
        "description": (
            "Zero-main-token semantic vectors via embeddinggemma-2 (768-dim): "
            "semantic search, similarity, deduplication, matching — 'find "
            "things similar to X', 'is this a duplicate', searching a large "
            "file set without reading all of it — anywhere reading files into "
            "context to judge relevance would cost main-model tokens. Text, "
            "images, and audio share one embedding space. Not for keyword/"
            "grep search (use Grep) or reading one known file (use Read). "
            "Media is INLINE base64 only — pass data URLs in 'images' / "
            "'audio'; the server never fetches URLs. Caps: <=64 media items "
            "per request, text <=8192 tokens, audio <=30s. 'dimensions' 32-768 "
            "(gateway-enforced); 'prompt_name' query|document for asymmetric "
            "matching."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "input": {
                    "description": "String or array of strings to embed.",
                },
                "model": {"type": "string",
                          "description": "Default: embeddinggemma-2."},
                "prompt_name": {"type": "string", "enum": ["query", "document"],
                                "description": "Asymmetric retrieval role."},
                "dimensions": {"type": "integer",
                               "description": "32-768 (gateway-enforced)."},
                "images": {
                    "type": "array", "items": {"type": "string"},
                    "description": "Data-URL strings (inline base64 only).",
                },
                "audio": {
                    "type": "array",
                    "items": {"type": "object", "properties": {
                        "data": {"type": "string", "description": "base64"},
                        "format": {"type": "string"},
                    }},
                    "description": "Audio clips, <=30s each.",
                },
            },
            "required": ["input"],
        },
    },
    {
        "name": "generate_image",
        "description": (
            "Draw a brand-new image from a text description via "
            "flux2-klein-4b on the NPU — an icon, illustration, placeholder, "
            "mockup, poster, concept art, any image asset that doesn't exist "
            "yet. Zero main-model tokens; the NPU draws in four steps "
            "regardless of size, so generation is fast. Not for changing an "
            "image you already have (use edit_image / vary_image). Returns "
            "PNG image blocks. 'size' must be one of the served set "
            "(default 'auto'); 'n' 1-4; 'seed' for reproducibility."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "prompt": {"type": "string", "description": "Non-empty text "
                                                             "description."},
                "model": {"type": "string",
                          "description": "Default: flux2-klein-4b."},
                "size": {"type": "string", "enum": IMAGE_SIZES,
                         "description": "Served sizes only (default auto)."},
                "n": {"type": "integer", "minimum": 1, "maximum": 4,
                      "description": "Images per call (1-4)."},
                "seed": {"type": "integer",
                         "description": "Seed for reproducible output."},
            },
            "required": ["prompt"],
        },
    },
    {
        "name": "edit_image",
        "description": (
            "Change an image that already exists with an instruction — "
            "'make the sky darker', 'remove the border', 'turn this photo "
            "into a sketch' — keeping the composition you liked instead of "
            "regenerating from scratch. flux2-klein-4b edits on the NPU, zero "
            "main-model tokens. 'image' is a data URL or bare-base64 PNG. "
            "SIZE POLICY: only auto|512x512|1024x1024 are honored — the model "
            "silently answers other sizes at 512x512, so this tool clamps and "
            "says so. No mask support (the model doesn't take one). For a "
            "promptless re-draw use vary_image; for a new image from nothing "
            "use generate_image."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "prompt": {"type": "string",
                           "description": "The edit instruction."},
                "image": {"type": "string",
                          "description": "Data URL or bare-base64 PNG."},
                "model": {"type": "string",
                          "description": "Default: flux2-klein-4b."},
                "size": {"type": "string",
                         "description": "auto|512x512|1024x1024 honored; "
                                        "anything else clamps to 512x512."},
                "seed": {"type": "integer"},
                "n": {"type": "integer", "minimum": 1, "maximum": 4},
            },
            "required": ["prompt", "image"],
        },
    },
    {
        "name": "vary_image",
        "description": (
            "Promptless re-draw of an existing image — 'give me three more "
            "like this', exploring variations of an asset — keeping the feel "
            "while changing the details. flux2-klein-4b variations on the "
            "NPU, zero main-model tokens. Same fields as edit_image minus "
            "prompt, same size policy (only auto|512x512|1024x1024 honored, "
            "others clamp to 512x512). If the gateway's response shape "
            "differs from expected, the raw JSON comes back as text with a "
            "note rather than a guess."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "image": {"type": "string",
                          "description": "Data URL or bare-base64 PNG."},
                "model": {"type": "string",
                          "description": "Default: flux2-klein-4b."},
                "size": {"type": "string",
                         "description": "auto|512x512|1024x1024 honored; "
                                        "anything else clamps to 512x512."},
                "seed": {"type": "integer"},
                "n": {"type": "integer", "minimum": 1, "maximum": 4},
            },
            "required": ["image"],
        },
    },
    {
        "name": "omni_chat",
        "description": (
            "Multimodal chat via LFM3-Omni-2B on the NPU: a prose answer "
            "about a picture/video/audio clip, a multimodal conversation, or "
            "a spoken reply (audio_out=true -> WAV, base64). Zero main-model "
            "tokens for the chat itself. ONLY LFM3-Omni-2B is served here — "
            "the gateway silently falls through unknown models to a Qwen "
            "backend, so a model override is flagged in the response when the "
            "returned model differs, and decision models (d1-2B etc.) are "
            "rejected outright. Use decide for fixed-answer-set judgments, "
            "embed for similarity search, generate_speech for pure "
            "text-to-speech; this is for open-ended multimodal conversation."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "messages": {
                    "type": "array",
                    "items": {"type": "object", "properties": {
                        "role": {"type": "string"},
                        "content": {},
                    }},
                    "description": "Conversation history [{role, content}]. "
                                   "Or use 'prompt' instead.",
                },
                "prompt": {"type": "string",
                           "description": "Single user message (becomes a "
                                          "user-role message)."},
                "images": {"type": "array", "items": {"type": "string"},
                           "description": "Data-URL strings attached to the "
                                          "last message."},
                "audio": {"type": "array",
                          "items": {"type": "object", "properties": {
                              "data": {"type": "string"},
                              "format": {"type": "string"}}},
                          "description": "Inline base64 audio clips attached "
                                         "to the last message."},
                "audio_out": {"type": "boolean",
                              "description": "Spoken reply (WAV, base64)."},
                "voice": {"type": "string",
                          "description": "Voice for audio_out (default alloy)."},
                "max_tokens": {"type": "integer"},
                "model": {"type": "string",
                          "description": "Default (and only verified) model: "
                                         "LFM3-Omni-2B. Override allowed with "
                                         "a warning; decision models rejected."},
            },
        },
    },
    {
        "name": "generate_speech",
        "description": (
            "Turn a line of text into spoken audio via LFM3-Omni-2B TTS — "
            "zero main-model tokens. Returns base64 audio as JSON "
            "{content_type, content_length, sample_rate: 24000, b64_json} — "
            "decode and play/write it. 'input' is capped at 4096 chars. "
            "'voice' must be one of: female, male, alloy, ash, ballad, coral, "
            "echo, fable, nova, onyx, sage, shimmer, verse (LFM3 vendor names "
            "like ryan/aiden are NOT accepted — validated client-side). "
            "response_format wav|pcm (default wav). For a conversational "
            "reply about a picture/clip, use omni_chat with audio_out instead."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "input": {"type": "string",
                          "description": "Text to speak, <=4096 chars."},
                "model": {"type": "string",
                          "description": "Default: LFM3-Omni-2B."},
                "voice": {"type": "string", "enum": SPEECH_VOICES,
                          "description": "Default: alloy."},
                "response_format": {"type": "string", "enum": ["wav", "pcm"],
                                    "description": "Default: wav."},
                "seed": {"type": "integer"},
            },
            "required": ["input"],
        },
    },
]

# --- JSON-RPC 2.0 stdio transport ------------------------------------------


def _result(rid, result):
    return {"jsonrpc": "2.0", "id": rid, "result": result}


def _error(rid, code, message):
    return {"jsonrpc": "2.0", "id": rid, "error": {"code": code,
                                                   "message": message}}


def _tool_result(name, arguments):
    """Dispatch one tools/call; tool failures come back as isError content,
    never as JSON-RPC errors (they're results, not protocol failures)."""
    fn = TOOLS_IMPL.get(name)
    if fn is None:
        return None  # caller emits -32602
    try:
        blocks = fn(arguments if isinstance(arguments, dict) else {})
        return _result(None, {"content": blocks})  # id filled by caller
    except ToolError as e:
        return _result(None, {"isError": True,
                              "content": [{"type": "text", "text": str(e)}]})
    except GatewayError as e:
        return _result(None, {"isError": True,
                              "content": [{"type": "text", "text": str(e)}]})
    except Exception as e:  # never take the server down on one bad call
        return _result(None, {"isError": True,
                              "content": [{"type": "text",
                                           "text": "internal error: %r" % e}]})


def handle(msg):
    """One inbound JSON-RPC message -> response dict, or None (notifications).

    Never raises: hostile input (method as a number, nested garbage) is
    answered with a JSON-RPC error, and the transport loop stays alive.
    """
    if not isinstance(msg, dict):
        return _error(None, -32600, "invalid Request")
    rid = msg.get("id")
    has_valid_id = (isinstance(rid, (str, int)) and not isinstance(rid, bool))
    method = msg.get("method")
    if not isinstance(method, str):
        # "method" missing or wrong type — only answerable if there's an id
        # to answer to.
        if has_valid_id:
            return _error(rid, -32600, "invalid Request: 'method' must be a string")
        return None
    is_request = "id" in msg and has_valid_id

    if method == "initialize":
        # Always answer with the version we actually implement — never echo a
        # newer client request we don't support (structured output, pagination,
        # _meta would be lies). Clients negotiate down from our answer.
        return _result(rid, {
            "protocolVersion": DEFAULT_PROTOCOL,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
        })
    if method.startswith("notifications/"):
        return None  # initialized and friends: no response, ever
    if not is_request:
        # JSON-RPC: a server MUST NOT reply to notifications — id-less
        # requests get silence, not an id:null frame the client can't match.
        return None
    if method == "ping":
        return _result(rid, {})
    if method == "tools/list":
        return _result(rid, {"tools": TOOLS})
    if method == "tools/call":
        params = msg.get("params") or {}
        name = params.get("name")
        resp = _tool_result(name, params.get("arguments"))
        if resp is None:
            return _error(rid, -32602,
                          "unknown tool %r; served: %s"
                          % (name, ", ".join(sorted(TOOLS_IMPL))))
        resp["id"] = rid
        return resp
    if is_request:
        return _error(rid, -32601, "method %r not found" % method)
    return None


def main():
    if not API_KEY:
        print("halogen-npu: no gateway key (ANTHROPIC_AUTH_TOKEN/"
              "ANTHROPIC_API_KEY) — server starts, tool calls will error",
              file=sys.stderr)
    print("halogen-npu MCP server %s on stdio (base %s)"
          % (SERVER_VERSION, BASE_URL), file=sys.stderr)
    out = sys.stdout
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        # One bad frame must never kill the session: parse, dispatch, and
        # write are each fenced, and the loop always reaches the next line.
        rid = None
        resp = None
        try:
            msg = json.loads(line)
        except Exception as e:
            resp = _error(None, -32700, "parse error: %s" % e)
        else:
            try:
                if isinstance(msg, dict):
                    rid = msg.get("id")
                resp = handle(msg)
            except Exception as e:
                # handle() is written not to raise; this fence is the last
                # resort so an unexpected bug still answers -32603 instead
                # of killing the transport.
                resp = _error(rid if isinstance(rid, (str, int))
                              and not isinstance(rid, bool) else None,
                              -32603, "internal error: %r" % e)
        try:
            if resp is not None:
                out.write(json.dumps(resp, ensure_ascii=False) + "\n")
                out.flush()
        except Exception as e:
            # e.g. a hostile PYTHONIOENCODING making json.dumps output
            # unencodable — log it, lose one response, stay alive.
            print("halogen-npu: failed to write response: %r" % e,
                  file=sys.stderr)


if __name__ == "__main__":
    try:
        main()
    except (BrokenPipeError, KeyboardInterrupt):
        pass
    sys.exit(0)