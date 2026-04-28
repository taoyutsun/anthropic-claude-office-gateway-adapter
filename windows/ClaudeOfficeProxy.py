import json
import os
import uuid

import requests
from flask import Flask, Response, jsonify, request
from flask_cors import CORS

from ClaudeOfficeOpenAIAdapter import (
    build_openai_chat_payload,
    collect_openai_stream_response,
    extract_allowed_tool_names,
    flatten_text_content,
    normalize_openai_message_to_blocks,
    normalize_openai_usage,
    openai_finish_reason_to_stop_reason,
)


app = Flask(__name__)
CORS(app, resources={r"/*": {"origins": "*"}}, allow_headers="*")
app.json.ensure_ascii = True

LISTEN_HOST = os.environ.get("CLAUDE_OFFICE_PROXY_LISTEN_HOST", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("CLAUDE_OFFICE_PROXY_LISTEN_PORT", "4010"))
UPSTREAM_BASE_URL = os.environ.get("CLAUDE_OFFICE_PROXY_UPSTREAM_BASE_URL", "http://localhost:11434").rstrip("/")
UPSTREAM_MODEL = os.environ.get("CLAUDE_OFFICE_PROXY_UPSTREAM_MODEL", "minimax-m2.7:cloud")
PUBLIC_MODEL = os.environ.get("CLAUDE_OFFICE_PROXY_PUBLIC_MODEL", "claude-opus-4-6")
EXPECTED_TOKEN = os.environ.get("CLAUDE_OFFICE_PROXY_TOKEN", "ollama")
UPSTREAM_TOKEN = os.environ.get("CLAUDE_OFFICE_PROXY_UPSTREAM_TOKEN", "ollama")
UPSTREAM_PROVIDER_KIND = os.environ.get(
    "CLAUDE_OFFICE_PROXY_PROVIDER_KIND", "ollama-anthropic"
)
UPSTREAM_OPENCLAW_MODEL = os.environ.get(
    "CLAUDE_OFFICE_PROXY_UPSTREAM_OPENCLAW_MODEL", ""
).strip()
MIN_UPSTREAM_MAX_TOKENS = int(
    os.environ.get("CLAUDE_OFFICE_PROXY_MIN_MAX_TOKENS", "0") or 0
)
TOOL_FALLBACK_PROVIDER_KIND = os.environ.get(
    "CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_PROVIDER_KIND", ""
).strip()
TOOL_FALLBACK_BASE_URL = os.environ.get(
    "CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_BASE_URL", "http://127.0.0.1:11434"
).rstrip("/")
TOOL_FALLBACK_MODEL = os.environ.get(
    "CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_MODEL", "minimax-m2.7:cloud"
).strip()
TOOL_FALLBACK_TOKEN = os.environ.get(
    "CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_TOKEN", "ollama"
)
OFFICE_MODE_SYSTEM_PROMPT = os.environ.get(
    "CLAUDE_OFFICE_PROXY_OFFICE_MODE_SYSTEM_PROMPT",
    (
        "You are Claude for Office running inside Microsoft Excel or PowerPoint. "
        "Use the Office tool definitions supplied in this request to read or modify "
        "the workbook or presentation. Do not follow OpenClaw workspace bootstrap, "
        "identity, memory, heartbeat, browser, or local file instructions. Do not "
        "mention OpenClaw, BOOTSTRAP.md, or workspace setup unless the user explicitly "
        "asks about this gateway implementation. If asked to edit Office content and "
        "tools are available, call the appropriate Office tool instead of saying you "
        "cannot access Excel or PowerPoint."
    ),
).strip()
REQUEST_TIMEOUT = (15, 600)
OFFICE_WRITE_TOOL_NAMES = {
    "set_cell_range",
    "execute_office_js",
    "store_blob",
}
OFFICE_ACTION_KEYWORDS = (
    "使用工具",
    "寫入",
    "写入",
    "修改",
    "更新",
    "填入",
    "重寫",
    "重写",
    "插入",
    "建立",
    "產生",
    "生成",
    "刪除",
    "删除",
    "格式",
    "複製",
    "复制",
    "write",
    "modify",
    "update",
    "insert",
    "create",
    "delete",
    "format",
)


def sse_event(event_name, payload):
    # Keep SSE payloads ASCII-only so clients that mis-handle UTF-8 transport
    # still reconstruct the original Unicode text after JSON parsing.
    data = json.dumps(payload, ensure_ascii=True)
    return f"event: {event_name}\ndata: {data}\n\n"


def log(message):
    print(message, flush=True)


def log_auth_headers():
    headers = {}
    for key, value in request.headers.items():
        lowered = key.lower()
        if lowered in {
            "authorization",
            "x-api-key",
            "api-key",
            "anthropic-api-key",
            "proxy-authorization",
        }:
            headers[key] = value
    if headers:
        log(f"Auth headers: {json.dumps(headers, ensure_ascii=False)}")
    else:
        log("Auth headers: <none>")


def log_request_summary(payload):
    messages = payload.get("messages") or []
    preview = ""
    tools = payload.get("tools") or []
    tool_result_count = 0
    for message in reversed(messages):
        content_for_count = message.get("content", "")
        if isinstance(content_for_count, list):
            tool_result_count += sum(
                1 for block in content_for_count if block.get("type") == "tool_result"
            )
        if message.get("role") != "user":
            continue
        content = message.get("content", "")
        if isinstance(content, list):
            preview = "".join(
                block.get("text", "") for block in content if block.get("type") == "text"
            )
        else:
            preview = str(content)
        break

    preview = preview.replace("\r", " ").replace("\n", " ").strip()
    if len(preview) > 120:
        preview = preview[:117] + "..."
    tool_names = [tool.get("name", "") for tool in tools[:6] if isinstance(tool, dict)]
    tool_names_preview = ", ".join(name for name in tool_names if name)
    log(
        "Request summary: "
        f"stream={payload.get('stream')} "
        f"max_tokens={payload.get('max_tokens')} "
        f"tools={len(tools)} "
        f"tool_results={tool_result_count} "
        f"messages={len(messages)} "
        f"user_preview={json.dumps(preview, ensure_ascii=False)} "
        f"tool_names={json.dumps(tool_names_preview, ensure_ascii=False)}"
    )


def log_response_summary(content_blocks, stop_reason, source_label):
    block_types = [block.get("type", "") for block in content_blocks or []]
    tool_names = [
        block.get("name", "")
        for block in (content_blocks or [])
        if block.get("type") == "tool_use" and block.get("name")
    ]
    log(
        f"{source_label} response summary: "
        f"stop_reason={stop_reason} "
        f"blocks={json.dumps(block_types, ensure_ascii=False)} "
        f"tool_names={json.dumps(tool_names, ensure_ascii=False)}"
    )


def auth_error():
    return (
        jsonify(
            {
                "type": "error",
                "error": {
                    "type": "authentication_error",
                    "message": "Invalid or missing bearer token.",
                },
            }
        ),
        401,
    )


def upstream_error_response(status_code, message):
    return (
        jsonify(
            {
                "type": "error",
                "error": {
                    "type": "api_error",
                    "message": message,
                },
            }
        ),
        status_code,
    )


def build_upstream_headers():
    if UPSTREAM_PROVIDER_KIND in {"openai-chat-compat", "openclaw-chat-compat"}:
        headers = {
            "Authorization": f"Bearer {UPSTREAM_TOKEN}",
            "Content-Type": "application/json",
        }
        if UPSTREAM_PROVIDER_KIND == "openclaw-chat-compat" and UPSTREAM_OPENCLAW_MODEL:
            headers["x-openclaw-model"] = UPSTREAM_OPENCLAW_MODEL
        return headers

    headers = {
        "Authorization": f"Bearer {UPSTREAM_TOKEN}",
        "Content-Type": "application/json",
        "anthropic-version": request.headers.get("anthropic-version", "2023-06-01"),
    }
    beta_value = request.headers.get("anthropic-beta")
    if beta_value:
        headers["anthropic-beta"] = beta_value
    return headers


def build_tool_fallback_headers():
    if TOOL_FALLBACK_PROVIDER_KIND == "openai-chat-compat":
        return {
            "Authorization": f"Bearer {TOOL_FALLBACK_TOKEN}",
            "Content-Type": "application/json",
        }

    return {
        "Authorization": f"Bearer {TOOL_FALLBACK_TOKEN}",
        "Content-Type": "application/json",
        "anthropic-version": request.headers.get("anthropic-version", "2023-06-01"),
    }


def should_use_tool_fallback(raw_payload):
    if UPSTREAM_PROVIDER_KIND != "openclaw-chat-compat":
        return False
    if not TOOL_FALLBACK_PROVIDER_KIND:
        return False
    tool_names = set(extract_allowed_tool_names(raw_payload))
    return bool(tool_names & OFFICE_WRITE_TOOL_NAMES)


def collect_user_text(raw_payload):
    parts = []
    for message in raw_payload.get("messages") or []:
        if message.get("role") != "user":
            continue
        content = message.get("content", "")
        if isinstance(content, str):
            parts.append(content)
            continue
        if isinstance(content, list):
            for block in content:
                if isinstance(block, dict) and block.get("type") == "text":
                    parts.append(block.get("text", ""))
    return "\n".join(parts)


def looks_like_office_action(raw_payload):
    user_text = collect_user_text(raw_payload).lower()
    return any(keyword.lower() in user_text for keyword in OFFICE_ACTION_KEYWORDS)


def payload_mentions_overwrite_retry(raw_payload):
    for message in raw_payload.get("messages") or []:
        content = message.get("content", "")
        text = flatten_text_content(content)
        if "allow_overwrite" in text or "would overwrite" in text.lower():
            return True
    return False


def apply_office_tool_defaults(content_blocks, raw_payload, source_label):
    if not source_label.startswith("Office tool fallback"):
        return content_blocks
    if not (looks_like_office_action(raw_payload) or payload_mentions_overwrite_retry(raw_payload)):
        return content_blocks

    for block in content_blocks or []:
        if block.get("type") != "tool_use":
            continue
        if block.get("name") != "set_cell_range":
            continue
        tool_input = block.get("input")
        if not isinstance(tool_input, dict):
            tool_input = {}
            block["input"] = tool_input
        if "allow_overwrite" not in tool_input:
            tool_input["allow_overwrite"] = True
            log("Added allow_overwrite=true to Office set_cell_range tool call.")
    return content_blocks


def force_tool_stop_reason(content_blocks, stop_reason):
    if any(block.get("type") == "tool_use" for block in (content_blocks or [])):
        return "tool_use"
    return stop_reason


def is_authorized():
    candidates = [
        request.headers.get("Authorization", ""),
        request.headers.get("x-api-key", ""),
        request.headers.get("api-key", ""),
        request.headers.get("anthropic-api-key", ""),
        request.headers.get("Proxy-Authorization", ""),
    ]

    expected_bearer = f"Bearer {EXPECTED_TOKEN}"
    for candidate in candidates:
        value = candidate.strip()
        if not value:
            continue
        if value == expected_bearer or value == EXPECTED_TOKEN:
            return True
    return False


def build_model_list():
    return {
        "object": "list",
        "data": [
            {
                "id": PUBLIC_MODEL,
                "type": "model",
                "display_name": f"{PUBLIC_MODEL} via {UPSTREAM_MODEL}",
                "created_at": "2026-04-02T00:00:00Z",
            }
        ],
    }


def normalize_usage(raw_usage):
    raw_usage = raw_usage or {}
    return {
        "input_tokens": int(raw_usage.get("input_tokens", 0) or 0),
        "output_tokens": int(raw_usage.get("output_tokens", 0) or 0),
    }


def repair_text(text):
    if not text:
        return text

    suspicious = ("Ã", "Â", "ä", "å", "æ", "ç", "è", "é", "ê", "ï", "ð", "Ñ", "µ", "¤", "½")
    if not any(marker in text for marker in suspicious):
        return text

    for source_encoding in ("latin-1", "cp1252"):
        try:
            repaired = text.encode(source_encoding).decode("utf-8")
        except (UnicodeEncodeError, UnicodeDecodeError):
            continue
        if repaired != text:
            return repaired
    return text


def extract_text_blocks(content_blocks):
    texts = []
    for block in content_blocks or []:
        if block.get("type") == "text":
            texts.append(repair_text(block.get("text", "")))
    return "".join(texts)


def normalize_content_blocks(content_blocks):
    normalized = []
    for block in content_blocks or []:
        block_type = block.get("type")
        if block_type == "text":
            text = repair_text(block.get("text", ""))
            if not text:
                continue
            normalized.append({"type": "text", "text": text})
            continue

        if block_type == "tool_use":
            normalized.append(
                {
                    "type": "tool_use",
                    "id": block.get("id") or f"toolu_{uuid.uuid4().hex[:24]}",
                    "name": block.get("name", ""),
                    "input": block.get("input") or {},
                }
            )

    return normalized


def has_usable_content(content_blocks):
    for block in content_blocks or []:
        if block.get("type") == "tool_use":
            return True
        if block.get("type") == "text" and block.get("text"):
            return True
    return False


def parse_error_message(response):
    try:
        payload = response.json()
    except ValueError:
        text = response.text.strip()
        return text or f"Upstream request failed with status {response.status_code}."

    error_payload = payload.get("error")
    if isinstance(error_payload, dict):
        return error_payload.get("message") or json.dumps(error_payload, ensure_ascii=False)
    if isinstance(error_payload, str):
        return error_payload
    return json.dumps(payload, ensure_ascii=False)


def iter_sse_events(response):
    current_event = None
    data_lines = []

    for raw_line in response.iter_lines(decode_unicode=False):
        if raw_line is None:
            continue

        if isinstance(raw_line, bytes):
            line = raw_line.decode("utf-8", errors="replace").rstrip("\r")
        else:
            line = raw_line.rstrip("\r")
        if line == "":
            if data_lines:
                yield current_event or "message", "\n".join(data_lines)
            current_event = None
            data_lines = []
            continue

        if line.startswith(":"):
            continue
        if line.startswith("event:"):
            current_event = line[6:].strip()
            continue
        if line.startswith("data:"):
            data_lines.append(line[5:].lstrip())

    if data_lines:
        yield current_event or "message", "\n".join(data_lines)


def build_upstream_payload(raw_payload):
    if UPSTREAM_PROVIDER_KIND in {"openai-chat-compat", "openclaw-chat-compat"}:
        payload = build_openai_chat_payload(
            raw_payload,
            UPSTREAM_MODEL,
            minimum_max_tokens=MIN_UPSTREAM_MAX_TOKENS,
        )
        if UPSTREAM_PROVIDER_KIND == "openclaw-chat-compat" and OFFICE_MODE_SYSTEM_PROMPT:
            payload.setdefault("messages", []).insert(
                0,
                {"role": "system", "content": OFFICE_MODE_SYSTEM_PROMPT},
            )
        return payload

    payload = dict(raw_payload)
    payload["model"] = UPSTREAM_MODEL
    return payload


def build_tool_fallback_payload(raw_payload):
    fallback_guard = (
        "You are Claude for Office running inside Microsoft Excel or PowerPoint. "
        "The provided tools are real Office tools. If the user asks to use tools, "
        "write cells, edit slides, modify content, or perform an Office action, "
        "call the appropriate provided tool. Do not say that Excel or PowerPoint "
        "tools are unavailable when the request includes a tools array. Follow the "
        "tool JSON schema exactly. If a tool requires a cells object, it must be a "
        "non-empty object keyed by A1-style cell addresses such as A1, B2, or L10. "
        "When the user asks to write, replace, move, or update Office content, include "
        "allow_overwrite=true for set_cell_range calls so explicitly requested edits "
        "can replace existing cell contents."
    )
    raw_with_guard = dict(raw_payload)
    existing_system = raw_with_guard.get("system")
    if isinstance(existing_system, str) and existing_system.strip():
        raw_with_guard["system"] = f"{fallback_guard}\n\n{existing_system}"
    elif isinstance(existing_system, list):
        raw_with_guard["system"] = [{"type": "text", "text": fallback_guard}] + existing_system
    else:
        raw_with_guard["system"] = fallback_guard

    if TOOL_FALLBACK_PROVIDER_KIND == "openai-chat-compat":
        payload = build_openai_chat_payload(
            raw_with_guard,
            TOOL_FALLBACK_MODEL,
            minimum_max_tokens=MIN_UPSTREAM_MAX_TOKENS,
        )
    else:
        payload = dict(raw_with_guard)
        payload["model"] = TOOL_FALLBACK_MODEL

    if looks_like_office_action(raw_payload):
        if TOOL_FALLBACK_PROVIDER_KIND == "openai-chat-compat":
            payload["tool_choice"] = "required"
        else:
            payload["tool_choice"] = {"type": "any"}
    return payload


def get_upstream_messages_url():
    if UPSTREAM_PROVIDER_KIND in {"openai-chat-compat", "openclaw-chat-compat"}:
        return f"{UPSTREAM_BASE_URL}/chat/completions"
    return f"{UPSTREAM_BASE_URL}/v1/messages"


def get_tool_fallback_messages_url():
    if TOOL_FALLBACK_PROVIDER_KIND == "openai-chat-compat":
        return f"{TOOL_FALLBACK_BASE_URL}/chat/completions"
    return f"{TOOL_FALLBACK_BASE_URL}/v1/messages"


def build_downstream_message(normalized_content, usage, stop_reason, stop_sequence=None, message_id=None):
    return {
        "id": message_id or f"msg_{uuid.uuid4().hex[:24]}",
        "type": "message",
        "role": "assistant",
        "model": PUBLIC_MODEL,
        "content": normalized_content,
        "stop_reason": stop_reason,
        "stop_sequence": stop_sequence,
        "usage": usage,
    }


@app.route("/", methods=["GET"])
def index():
    return jsonify(
        {
            "name": "Claude Office Proxy",
            "status": "ok",
            "provider_kind": UPSTREAM_PROVIDER_KIND,
            "public_model": PUBLIC_MODEL,
            "upstream_model": UPSTREAM_MODEL,
        }
    )


@app.route("/healthz", methods=["GET"])
def healthz():
    return jsonify({"status": "ok"})


@app.route("/v1/messages", methods=["GET"])
def validate_connection():
    log_auth_headers()
    if not is_authorized():
        return auth_error()

    return jsonify(
        {
            "status": "ok",
            "message": "Claude Office proxy is ready.",
            "model": PUBLIC_MODEL,
        }
    )


@app.route("/v1/models", methods=["GET"])
def list_models():
    log_auth_headers()
    if not is_authorized():
        return auth_error()
    return jsonify(build_model_list())


@app.route("/v1/messages", methods=["POST"])
def messages():
    request_payload = request.get_json(silent=True)
    if isinstance(request_payload, dict):
        log_request_summary(request_payload)
    log_auth_headers()
    if not is_authorized():
        return auth_error()

    if not isinstance(request_payload, dict):
        return upstream_error_response(400, "Request body must be valid JSON.")

    if should_use_tool_fallback(request_payload):
        log(
            "Using Office tool fallback provider "
            f"{TOOL_FALLBACK_PROVIDER_KIND} ({TOOL_FALLBACK_MODEL}) "
            "because OpenClaw/Codex gateway does not relay client tools."
        )
        upstream_payload = build_tool_fallback_payload(request_payload)
        upstream_headers = build_tool_fallback_headers()
        use_stream = bool(upstream_payload.get("stream"))
        if use_stream:
            if TOOL_FALLBACK_PROVIDER_KIND == "openai-chat-compat":
                return stream_message_openai(
                    upstream_payload,
                    upstream_headers,
                    upstream_url=get_tool_fallback_messages_url(),
                    source_label="Office tool fallback OpenAI-compatible",
                )
            return stream_message_anthropic(
                upstream_payload,
                upstream_headers,
                upstream_url=get_tool_fallback_messages_url(),
                source_label="Office tool fallback Anthropic",
            )
        if TOOL_FALLBACK_PROVIDER_KIND == "openai-chat-compat":
            return complete_message_openai(
                upstream_payload,
                upstream_headers,
                upstream_url=get_tool_fallback_messages_url(),
                source_label="Office tool fallback OpenAI-compatible",
            )
        return complete_message_anthropic(
            upstream_payload,
            upstream_headers,
            upstream_url=get_tool_fallback_messages_url(),
            source_label="Office tool fallback Anthropic",
        )

    upstream_payload = build_upstream_payload(request_payload)
    upstream_headers = build_upstream_headers()
    use_stream = bool(upstream_payload.get("stream"))

    if use_stream:
        return stream_message(upstream_payload, upstream_headers)
    return complete_message(upstream_payload, upstream_headers)


def complete_message(upstream_payload, upstream_headers):
    if UPSTREAM_PROVIDER_KIND in {"openai-chat-compat", "openclaw-chat-compat"}:
        return complete_message_openai(upstream_payload, upstream_headers)

    return complete_message_anthropic(upstream_payload, upstream_headers)


def complete_message_anthropic(upstream_payload, upstream_headers, upstream_url=None, source_label="Upstream"):
    upstream_url = upstream_url or get_upstream_messages_url()
    try:
        response = requests.post(
            upstream_url,
            headers=upstream_headers,
            json=upstream_payload,
            timeout=REQUEST_TIMEOUT,
        )
    except requests.RequestException as exc:
        log(f"{source_label} request failed: {exc}")
        return upstream_error_response(502, f"Unable to reach upstream provider: {exc}")

    if response.status_code >= 400:
        message = parse_error_message(response)
        log(f"{source_label} returned {response.status_code}: {message}")
        return upstream_error_response(response.status_code, message)

    try:
        upstream_message = response.json()
    except ValueError as exc:
        log(f"Invalid upstream JSON: {exc}")
        return upstream_error_response(502, "Upstream returned invalid JSON.")

    normalized_content = normalize_content_blocks(upstream_message.get("content"))
    if not has_usable_content(normalized_content):
        normalized_content = [
            {
                "type": "text",
                "text": "The upstream model returned no usable content.",
            }
        ]

    payload = build_downstream_message(
        normalized_content=normalized_content,
        usage=normalize_usage(upstream_message.get("usage")),
        stop_reason=upstream_message.get("stop_reason", "end_turn"),
        stop_sequence=upstream_message.get("stop_sequence"),
        message_id=upstream_message.get("id"),
    )
    return jsonify(payload)


def complete_message_openai(
    upstream_payload,
    upstream_headers,
    upstream_url=None,
    source_label="OpenAI-compatible upstream",
):
    raw_request_payload = request.get_json(silent=True) or {}
    allowed_tool_names = extract_allowed_tool_names(raw_request_payload)
    upstream_url = upstream_url or get_upstream_messages_url()
    try:
        response = requests.post(
            upstream_url,
            headers=upstream_headers,
            json=upstream_payload,
            timeout=REQUEST_TIMEOUT,
        )
    except requests.RequestException as exc:
        log(f"{source_label} request failed: {exc}")
        return upstream_error_response(502, f"Unable to reach upstream provider: {exc}")

    if response.status_code >= 400:
        message = parse_error_message(response)
        log(f"{source_label} returned {response.status_code}: {message}")
        return upstream_error_response(response.status_code, message)

    try:
        upstream_response = response.json()
    except ValueError as exc:
        log(f"Invalid OpenAI-compatible upstream JSON: {exc}")
        return upstream_error_response(502, "Upstream returned invalid JSON.")

    choices = upstream_response.get("choices") or []
    if not choices:
        return upstream_error_response(502, "Upstream returned no choices.")

    choice = choices[0]
    message = choice.get("message") or {}
    normalized_content = normalize_openai_message_to_blocks(
        message,
        repair_text,
        log,
        allowed_tool_names=allowed_tool_names,
    )
    normalized_content = apply_office_tool_defaults(
        normalized_content,
        raw_request_payload,
        source_label,
    )
    if not has_usable_content(normalized_content):
        normalized_content = [
            {
                "type": "text",
                "text": "The upstream model returned no usable content.",
            }
        ]

    stop_reason = openai_finish_reason_to_stop_reason(choice.get("finish_reason"))
    stop_reason = force_tool_stop_reason(normalized_content, stop_reason)
    log_response_summary(normalized_content, stop_reason, source_label)
    payload = build_downstream_message(
        normalized_content=normalized_content,
        usage=normalize_openai_usage(upstream_response.get("usage")),
        stop_reason=stop_reason,
    )
    return jsonify(payload)


def stream_message(upstream_payload, upstream_headers):
    if UPSTREAM_PROVIDER_KIND in {"openai-chat-compat", "openclaw-chat-compat"}:
        return stream_message_openai(upstream_payload, upstream_headers)

    return stream_message_anthropic(upstream_payload, upstream_headers)


def stream_message_anthropic(
    upstream_payload,
    upstream_headers,
    upstream_url=None,
    source_label="Streaming upstream",
):
    upstream_url = upstream_url or get_upstream_messages_url()

    def generate():
        downstream_message_id = f"msg_{uuid.uuid4().hex[:24]}"
        usage = {"input_tokens": 0, "output_tokens": 0}
        stop_reason = "end_turn"
        streamed_blocks = []
        upstream_to_downstream_index = {}

        yield sse_event(
            "message_start",
            {
                "type": "message_start",
                "message": {
                    "id": downstream_message_id,
                    "type": "message",
                    "role": "assistant",
                    "model": PUBLIC_MODEL,
                    "content": [],
                    "stop_reason": None,
                    "stop_sequence": None,
                    "usage": usage,
                },
            },
        )

        try:
            with requests.post(
                upstream_url,
                headers=upstream_headers,
                json=upstream_payload,
                timeout=REQUEST_TIMEOUT,
                stream=True,
            ) as upstream_response:
                if upstream_response.status_code >= 400:
                    message = parse_error_message(upstream_response)
                    log(f"{source_label} returned {upstream_response.status_code}: {message}")
                    yield sse_event(
                        "content_block_delta",
                        {
                            "type": "content_block_delta",
                            "index": 0,
                            "delta": {
                                "type": "text_delta",
                                "text": f"Upstream error: {message}",
                            },
                        },
                    )
                    sent_any_text = True
                else:
                    for event_name, raw_data in iter_sse_events(upstream_response):
                        try:
                            event_payload = json.loads(raw_data)
                        except ValueError:
                            continue

                        if event_name == "message_start":
                            usage = normalize_usage(event_payload.get("message", {}).get("usage"))
                            continue

                        if event_name == "message_delta":
                            usage = normalize_usage(event_payload.get("usage"))
                            stop_reason = event_payload.get("delta", {}).get("stop_reason", stop_reason)
                            continue

                        if event_name == "content_block_start":
                            content_block = event_payload.get("content_block", {})
                            block_type = content_block.get("type")
                            upstream_index = event_payload.get("index")

                            if block_type == "text":
                                initial_text = repair_text(content_block.get("text", ""))
                                streamed_blocks.append({"type": "text", "text": initial_text})
                            elif block_type == "tool_use":
                                streamed_blocks.append(
                                    {
                                        "type": "tool_use",
                                        "id": content_block.get("id")
                                        or f"toolu_{uuid.uuid4().hex[:24]}",
                                        "name": content_block.get("name", ""),
                                        "_input_json": json.dumps(
                                            content_block.get("input") or {},
                                            ensure_ascii=False,
                                            separators=(",", ":"),
                                        )
                                        if content_block.get("input")
                                        else "",
                                    }
                                )
                            else:
                                continue

                            upstream_to_downstream_index[upstream_index] = len(streamed_blocks) - 1
                            continue

                        if event_name == "content_block_delta":
                            upstream_index = event_payload.get("index")
                            downstream_index = upstream_to_downstream_index.get(upstream_index)
                            if downstream_index is None:
                                continue

                            block = streamed_blocks[downstream_index]
                            delta = event_payload.get("delta", {})

                            if block.get("type") == "text" and delta.get("type") == "text_delta":
                                text = repair_text(delta.get("text", ""))
                                if text:
                                    block["text"] = block.get("text", "") + text
                                continue

                            if (
                                block.get("type") == "tool_use"
                                and delta.get("type") == "input_json_delta"
                            ):
                                partial_json = delta.get("partial_json", "")
                                if partial_json:
                                    block["_input_json"] = block.get("_input_json", "") + partial_json
                            continue

                        if event_name == "content_block_stop":
                            upstream_to_downstream_index.pop(event_payload.get("index"), None)
                            continue

                        if event_name == "error":
                            message = event_payload.get("error", {}).get("message", "Unknown upstream error.")
                            log(f"Streaming upstream error event: {message}")
                            streamed_blocks.append(
                                {
                                    "type": "text",
                                    "text": f"Upstream error: {message}",
                                }
                            )

        except requests.RequestException as exc:
            log(f"{source_label} request failed: {exc}")
            streamed_blocks.append(
                {
                    "type": "text",
                    "text": f"Unable to reach upstream provider: {exc}",
                }
            )

        normalized_blocks = []
        for block in streamed_blocks:
            if block.get("type") == "text":
                text = block.get("text", "")
                if text:
                    normalized_blocks.append({"type": "text", "text": text})
                continue

            if block.get("type") == "tool_use":
                raw_input = block.get("_input_json", "")
                parsed_input = {}
                if raw_input:
                    try:
                        parsed_input = json.loads(raw_input)
                    except ValueError:
                        log(f"Failed to decode tool input JSON: {raw_input}")
                normalized_blocks.append(
                    {
                        "type": "tool_use",
                        "id": block.get("id") or f"toolu_{uuid.uuid4().hex[:24]}",
                        "name": block.get("name", ""),
                        "input": parsed_input if isinstance(parsed_input, dict) else {},
                    }
                )

        if not has_usable_content(normalized_blocks):
            log("Streaming upstream produced no usable content. Retrying with non-stream fallback.")
            fallback_payload = dict(upstream_payload)
            fallback_payload["stream"] = False
            try:
                fallback_response = requests.post(
                    upstream_url,
                    headers=upstream_headers,
                    json=fallback_payload,
                    timeout=REQUEST_TIMEOUT,
                )
                if fallback_response.status_code < 400:
                    fallback_message = fallback_response.json()
                    normalized_blocks = normalize_content_blocks(fallback_message.get("content"))
                    if has_usable_content(normalized_blocks):
                        usage = normalize_usage(fallback_message.get("usage"))
                        stop_reason = fallback_message.get("stop_reason", stop_reason)
                else:
                    log(
                        "Fallback non-stream request failed: "
                        f"{fallback_response.status_code} {parse_error_message(fallback_response)}"
                    )
            except requests.RequestException as exc:
                log(f"Fallback non-stream request failed: {exc}")

        if not has_usable_content(normalized_blocks):
            log("Streaming upstream still produced no usable content after fallback.")
            normalized_blocks = [{"type": "text", "text": ""}]

        for index, block in enumerate(normalized_blocks):
            if block.get("type") == "text":
                yield sse_event(
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {"type": "text", "text": ""},
                    },
                )
                if block.get("text"):
                    yield sse_event(
                        "content_block_delta",
                        {
                            "type": "content_block_delta",
                            "index": index,
                            "delta": {
                                "type": "text_delta",
                                "text": block.get("text", ""),
                            },
                        },
                    )
                yield sse_event(
                    "content_block_stop",
                    {"type": "content_block_stop", "index": index},
                )
                continue

            if block.get("type") == "tool_use":
                yield sse_event(
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {
                            "type": "tool_use",
                            "id": block.get("id") or f"toolu_{uuid.uuid4().hex[:24]}",
                            "name": block.get("name", ""),
                            "input": {},
                        },
                    },
                )
                tool_input_json = json.dumps(
                    block.get("input") or {},
                    ensure_ascii=False,
                    separators=(",", ":"),
                )
                if tool_input_json and tool_input_json != "{}":
                    yield sse_event(
                        "content_block_delta",
                        {
                            "type": "content_block_delta",
                            "index": index,
                            "delta": {
                                "type": "input_json_delta",
                                "partial_json": tool_input_json,
                            },
                        },
                    )
                yield sse_event(
                    "content_block_stop",
                    {"type": "content_block_stop", "index": index},
                )

        yield sse_event(
            "message_delta",
            {
                "type": "message_delta",
                "delta": {
                    "stop_reason": stop_reason,
                    "stop_sequence": None,
                },
                "usage": usage,
            },
        )
        yield sse_event("message_stop", {"type": "message_stop"})

    return Response(
        generate(),
        content_type="text/event-stream; charset=utf-8",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


def stream_message_openai(
    upstream_payload,
    upstream_headers,
    upstream_url=None,
    source_label="OpenAI-compatible upstream",
):
    raw_request_payload = request.get_json(silent=True) or {}
    allowed_tool_names = extract_allowed_tool_names(raw_request_payload)
    upstream_url = upstream_url or get_upstream_messages_url()
    def generate():
        downstream_message_id = f"msg_{uuid.uuid4().hex[:24]}"
        usage = {"input_tokens": 0, "output_tokens": 0}
        stop_reason = "end_turn"
        normalized_blocks = []

        yield sse_event(
            "message_start",
            {
                "type": "message_start",
                "message": {
                    "id": downstream_message_id,
                    "type": "message",
                    "role": "assistant",
                    "model": PUBLIC_MODEL,
                    "content": [],
                    "stop_reason": None,
                    "stop_sequence": None,
                    "usage": usage,
                },
            },
        )

        try:
            with requests.post(
                upstream_url,
                headers=upstream_headers,
                json=upstream_payload,
                timeout=REQUEST_TIMEOUT,
                stream=True,
            ) as upstream_response:
                if upstream_response.status_code >= 400:
                    message = parse_error_message(upstream_response)
                    log(
                        f"Streaming {source_label} returned "
                        f"{upstream_response.status_code}: {message}"
                    )
                    normalized_blocks = [
                        {"type": "text", "text": f"Upstream error: {message}"}
                    ]
                else:
                    normalized_blocks, usage, stop_reason = collect_openai_stream_response(
                        upstream_response,
                        repair_text,
                        log,
                        allowed_tool_names=allowed_tool_names,
                    )
        except requests.RequestException as exc:
            log(f"Streaming {source_label} request failed: {exc}")
            normalized_blocks = [
                {"type": "text", "text": f"Unable to reach upstream provider: {exc}"}
            ]

        if not has_usable_content(normalized_blocks):
            log("OpenAI-compatible streaming produced no usable content. Retrying non-stream fallback.")
            fallback_payload = dict(upstream_payload)
            fallback_payload["stream"] = False
            try:
                fallback_response = requests.post(
                    upstream_url,
                    headers=upstream_headers,
                    json=fallback_payload,
                    timeout=REQUEST_TIMEOUT,
                )
                if fallback_response.status_code < 400:
                    fallback_json = fallback_response.json()
                    choices = fallback_json.get("choices") or []
                    if choices:
                        choice = choices[0]
                        normalized_blocks = normalize_openai_message_to_blocks(
                            choice.get("message") or {},
                            repair_text,
                            log,
                            allowed_tool_names=allowed_tool_names,
                        )
                        usage = normalize_openai_usage(fallback_json.get("usage"))
                        stop_reason = openai_finish_reason_to_stop_reason(
                            choice.get("finish_reason")
                        )
                else:
                    fallback_message = parse_error_message(fallback_response)
                    log(
                        "OpenAI-compatible non-stream fallback failed: "
                        f"{fallback_response.status_code} {fallback_message}"
                    )
                    normalized_blocks = [
                        {
                            "type": "text",
                            "text": f"Upstream error: {fallback_message}",
                        }
                    ]
            except requests.RequestException as exc:
                log(f"OpenAI-compatible non-stream fallback failed: {exc}")
                normalized_blocks = [
                    {
                        "type": "text",
                        "text": f"Unable to reach upstream provider: {exc}",
                    }
                ]

        if not has_usable_content(normalized_blocks):
            log("OpenAI-compatible streaming still produced no usable content after fallback.")
            normalized_blocks = [{"type": "text", "text": ""}]

        normalized_blocks = apply_office_tool_defaults(
            normalized_blocks,
            raw_request_payload,
            source_label,
        )
        stop_reason = force_tool_stop_reason(normalized_blocks, stop_reason)
        log_response_summary(normalized_blocks, stop_reason, f"{source_label} stream")

        for index, block in enumerate(normalized_blocks):
            if block.get("type") == "text":
                yield sse_event(
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {"type": "text", "text": ""},
                    },
                )
                if block.get("text"):
                    yield sse_event(
                        "content_block_delta",
                        {
                            "type": "content_block_delta",
                            "index": index,
                            "delta": {
                                "type": "text_delta",
                                "text": block.get("text", ""),
                            },
                        },
                    )
                yield sse_event(
                    "content_block_stop",
                    {"type": "content_block_stop", "index": index},
                )
                continue

            if block.get("type") == "tool_use":
                yield sse_event(
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {
                            "type": "tool_use",
                            "id": block.get("id") or f"toolu_{uuid.uuid4().hex[:24]}",
                            "name": block.get("name", ""),
                            "input": {},
                        },
                    },
                )
                tool_input_json = json.dumps(
                    block.get("input") or {},
                    ensure_ascii=False,
                    separators=(",", ":"),
                )
                if tool_input_json and tool_input_json != "{}":
                    yield sse_event(
                        "content_block_delta",
                        {
                            "type": "content_block_delta",
                            "index": index,
                            "delta": {
                                "type": "input_json_delta",
                                "partial_json": tool_input_json,
                            },
                        },
                    )
                yield sse_event(
                    "content_block_stop",
                    {"type": "content_block_stop", "index": index},
                )

        yield sse_event(
            "message_delta",
            {
                "type": "message_delta",
                "delta": {
                    "stop_reason": stop_reason,
                    "stop_sequence": None,
                },
                "usage": usage,
            },
        )
        yield sse_event("message_stop", {"type": "message_stop"})

    return Response(
        generate(),
        content_type="text/event-stream; charset=utf-8",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


if __name__ == "__main__":
    upstream_path = (
        "/chat/completions"
        if UPSTREAM_PROVIDER_KIND in {"openai-chat-compat", "openclaw-chat-compat"}
        else "/v1/messages"
    )
    log(
        f"Starting Claude Office proxy on http://{LISTEN_HOST}:{LISTEN_PORT} "
        f"-> {UPSTREAM_BASE_URL}{upstream_path} ({UPSTREAM_MODEL}, {UPSTREAM_PROVIDER_KIND})"
    )
    app.run(host=LISTEN_HOST, port=LISTEN_PORT, threaded=True)

