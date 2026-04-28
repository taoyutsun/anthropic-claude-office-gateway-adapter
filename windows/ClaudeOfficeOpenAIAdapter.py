import json
import re
import uuid

import requests
from flask import Response, jsonify


def normalize_tool_name_key(name):
    if not name:
        return ""
    return "".join(ch for ch in str(name).lower() if ch.isalnum())


def resolve_tool_name(name, allowed_tool_names, log):
    if not name or not allowed_tool_names:
        return name
    if name in allowed_tool_names:
        return name

    lowered = str(name).lower()
    exact_casefold = {}
    canonical = {}
    for allowed_name in allowed_tool_names:
        exact_casefold.setdefault(str(allowed_name).lower(), []).append(allowed_name)
        canonical.setdefault(normalize_tool_name_key(allowed_name), []).append(allowed_name)

    casefold_matches = exact_casefold.get(lowered) or []
    if len(casefold_matches) == 1:
        resolved = casefold_matches[0]
        log(f"Resolved tool name by case-insensitive match: {name} -> {resolved}")
        return resolved

    canonical_matches = canonical.get(normalize_tool_name_key(name)) or []
    if len(canonical_matches) == 1:
        resolved = canonical_matches[0]
        log(f"Resolved tool name by canonical match: {name} -> {resolved}")
        return resolved

    log(f"OpenAI-compatible upstream returned unknown tool name: {name}")
    return name


def sanitize_json_schema(value):
    if not isinstance(value, dict):
        return {"type": "object", "properties": {}}

    sanitized = {}
    value_type = value.get("type")
    if value_type:
        sanitized["type"] = value_type

    for key in (
        "title",
        "description",
        "format",
        "default",
        "const",
        "enum",
        "required",
        "minimum",
        "maximum",
        "exclusiveMinimum",
        "exclusiveMaximum",
        "minLength",
        "maxLength",
        "pattern",
        "minItems",
        "maxItems",
        "uniqueItems",
        "minProperties",
        "maxProperties",
    ):
        if key in value:
            sanitized[key] = value[key]

    additional_properties = value.get("additionalProperties")
    if isinstance(additional_properties, bool):
        sanitized["additionalProperties"] = additional_properties
    elif isinstance(additional_properties, dict):
        sanitized["additionalProperties"] = sanitize_json_schema(additional_properties)

    properties = value.get("properties")
    if isinstance(properties, dict):
        sanitized["type"] = sanitized.get("type") or "object"
        sanitized["properties"] = {
            key: sanitize_json_schema(schema)
            for key, schema in properties.items()
            if isinstance(key, str)
        }

    pattern_properties = value.get("patternProperties")
    if isinstance(pattern_properties, dict):
        sanitized["type"] = sanitized.get("type") or "object"
        sanitized["patternProperties"] = {
            key: sanitize_json_schema(schema)
            for key, schema in pattern_properties.items()
            if isinstance(key, str)
        }

    items = value.get("items")
    if isinstance(items, list):
        sanitized["items"] = [sanitize_json_schema(item) for item in items]
    elif items is not None:
        sanitized["items"] = sanitize_json_schema(items)

    for union_key in ("oneOf", "anyOf", "allOf"):
        union_value = value.get(union_key)
        if isinstance(union_value, list):
            sanitized[union_key] = [
                sanitize_json_schema(schema)
                for schema in union_value
                if isinstance(schema, dict)
            ]

    not_schema = value.get("not")
    if isinstance(not_schema, dict):
        sanitized["not"] = sanitize_json_schema(not_schema)

    if (
        sanitized.get("type") == "object"
        and "properties" not in sanitized
        and "additionalProperties" not in sanitized
        and "patternProperties" not in sanitized
    ):
        sanitized["properties"] = {}

    return sanitized


def extract_allowed_tool_names(raw_payload):
    return [
        tool.get("name", "")
        for tool in (raw_payload.get("tools") or [])
        if isinstance(tool, dict) and tool.get("name")
    ]


def flatten_text_content(value):
    if value is None:
        return ""
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        parts = []
        for item in value:
            if isinstance(item, str):
                parts.append(item)
                continue
            if not isinstance(item, dict):
                continue
            item_type = item.get("type")
            if item_type in {"text", "input_text", "output_text"}:
                parts.append(item.get("text", ""))
        return "".join(parts)
    if isinstance(value, dict):
        return value.get("text", "") or value.get("content", "") or ""
    return str(value)


def remove_thought_sections(text):
    if not text:
        return text
    text = re.sub(r"<thought>.*?</thought>", "", text, flags=re.IGNORECASE | re.DOTALL)
    text = re.sub(r"<thinking>.*?</thinking>", "", text, flags=re.IGNORECASE | re.DOTALL)
    return text.strip()


def extract_tool_result_text(block):
    text = flatten_text_content(block.get("content"))
    if block.get("is_error"):
        return f"ERROR: {text}" if text else "ERROR"
    return text


def anthropic_messages_to_openai_messages(raw_payload):
    translated = []
    system_prompt = raw_payload.get("system")
    if system_prompt:
        translated.append({"role": "system", "content": flatten_text_content(system_prompt)})

    for message in raw_payload.get("messages") or []:
        role = message.get("role", "user")
        content = message.get("content", "")

        if role == "assistant":
            if not isinstance(content, list):
                translated.append({"role": "assistant", "content": flatten_text_content(content)})
                continue

            text_parts = []
            tool_calls = []
            for block in content:
                if not isinstance(block, dict):
                    continue
                if block.get("type") == "text":
                    text_parts.append(block.get("text", ""))
                    continue
                if block.get("type") == "tool_use":
                    tool_calls.append(
                        {
                            "id": block.get("id") or f"call_{uuid.uuid4().hex[:24]}",
                            "type": "function",
                            "function": {
                                "name": block.get("name", ""),
                                "arguments": json.dumps(
                                    block.get("input") or {},
                                    ensure_ascii=False,
                                    separators=(",", ":"),
                                ),
                            },
                        }
                    )

            assistant_message = {"role": "assistant", "content": "".join(text_parts)}
            if tool_calls:
                assistant_message["tool_calls"] = tool_calls
            translated.append(assistant_message)
            continue

        if role == "user" and isinstance(content, list):
            pending_text = []

            def flush_pending():
                if pending_text:
                    translated.append({"role": "user", "content": "".join(pending_text)})
                    pending_text.clear()

            for block in content:
                if not isinstance(block, dict):
                    continue
                if block.get("type") == "text":
                    pending_text.append(block.get("text", ""))
                    continue
                if block.get("type") == "tool_result":
                    flush_pending()
                    translated.append(
                        {
                            "role": "tool",
                            "tool_call_id": block.get("tool_use_id", ""),
                            "content": extract_tool_result_text(block),
                        }
                    )

            flush_pending()
            if pending_text:
                flush_pending()
            continue

        translated.append({"role": role, "content": flatten_text_content(content)})

    return translated


def anthropic_tools_to_openai(tools):
    translated = []
    for tool in tools or []:
        translated.append(
            {
                "type": "function",
                "function": {
                    "name": tool.get("name", ""),
                    "description": tool.get("description", ""),
                    "parameters": sanitize_json_schema(
                        tool.get("input_schema") or {"type": "object", "properties": {}}
                    ),
                },
            }
        )
    return translated


def build_openai_chat_payload(raw_payload, upstream_model, minimum_max_tokens=0):
    payload = {
        "model": upstream_model,
        "messages": anthropic_messages_to_openai_messages(raw_payload),
        "stream": bool(raw_payload.get("stream")),
    }
    if raw_payload.get("max_tokens") is not None:
        payload["max_tokens"] = raw_payload.get("max_tokens")
    if minimum_max_tokens > 0:
        payload["max_tokens"] = max(
            int(payload.get("max_tokens") or 0),
            int(minimum_max_tokens),
        )
    if raw_payload.get("temperature") is not None:
        payload["temperature"] = raw_payload.get("temperature")
    if raw_payload.get("top_p") is not None:
        payload["top_p"] = raw_payload.get("top_p")
    translated_tools = anthropic_tools_to_openai(raw_payload.get("tools"))
    if translated_tools:
        payload["tools"] = translated_tools
        payload["tool_choice"] = "auto"
        payload["parallel_tool_calls"] = False
    return payload


def normalize_openai_usage(raw_usage):
    raw_usage = raw_usage or {}
    return {
        "input_tokens": int(raw_usage.get("prompt_tokens", 0) or 0),
        "output_tokens": int(raw_usage.get("completion_tokens", 0) or 0),
    }


def openai_finish_reason_to_stop_reason(finish_reason):
    if finish_reason in {"tool_calls", "function_call"}:
        return "tool_use"
    if finish_reason == "length":
        return "max_tokens"
    return "end_turn"


def normalize_openai_message_to_blocks(message, repair_text, log, allowed_tool_names=None):
    blocks = []
    text = remove_thought_sections(repair_text(flatten_text_content(message.get("content"))))
    if text:
        blocks.append({"type": "text", "text": text})

    for tool_call in message.get("tool_calls") or []:
        function = tool_call.get("function") or {}
        arguments_text = function.get("arguments", "") or ""
        parsed_arguments = {}
        if arguments_text:
            try:
                parsed_arguments = json.loads(arguments_text)
            except ValueError:
                log(f"Failed to decode OpenAI tool arguments: {arguments_text}")
        blocks.append(
            {
                "type": "tool_use",
                "id": tool_call.get("id") or f"toolu_{uuid.uuid4().hex[:24]}",
                "name": resolve_tool_name(function.get("name", ""), allowed_tool_names, log),
                "input": parsed_arguments if isinstance(parsed_arguments, dict) else {},
            }
        )

    return blocks


def iter_openai_sse_data(response):
    for raw_line in response.iter_lines(decode_unicode=False):
        if raw_line is None:
            continue
        line = (
            raw_line.decode("utf-8", errors="replace")
            if isinstance(raw_line, bytes)
            else raw_line
        ).rstrip("\r")
        if not line or line.startswith(":") or not line.startswith("data:"):
            continue
        yield line[5:].lstrip()


def collect_openai_stream_response(upstream_response, repair_text, log, allowed_tool_names=None):
    usage = {"input_tokens": 0, "output_tokens": 0}
    stop_reason = "end_turn"
    text_parts = []
    tool_calls = {}

    for raw_data in iter_openai_sse_data(upstream_response):
        if raw_data == "[DONE]":
            continue
        try:
            event_payload = json.loads(raw_data)
        except ValueError:
            continue
        if event_payload.get("usage"):
            usage = normalize_openai_usage(event_payload.get("usage"))
        choices = event_payload.get("choices") or []
        if not choices:
            continue
        choice = choices[0]
        delta = choice.get("delta") or {}
        finish_reason = choice.get("finish_reason")
        if finish_reason:
            stop_reason = openai_finish_reason_to_stop_reason(finish_reason)
        content_delta = delta.get("content")
        if content_delta:
            text_parts.append(repair_text(flatten_text_content(content_delta)))
        for tool_call in delta.get("tool_calls") or []:
            index = tool_call.get("index", 0)
            existing = tool_calls.setdefault(
                index,
                {
                    "id": tool_call.get("id") or f"call_{uuid.uuid4().hex[:24]}",
                    "name": "",
                    "arguments": "",
                },
            )
            if tool_call.get("id"):
                existing["id"] = tool_call.get("id")
            function = tool_call.get("function") or {}
            if function.get("name"):
                existing["name"] = function.get("name")
            if function.get("arguments"):
                existing["arguments"] += function.get("arguments")

    blocks = []
    text = "".join(text_parts)
    text = remove_thought_sections(text)
    if text:
        blocks.append({"type": "text", "text": text})
    for index in sorted(tool_calls.keys()):
        tool_call = tool_calls[index]
        parsed_arguments = {}
        if tool_call.get("arguments"):
            try:
                parsed_arguments = json.loads(tool_call.get("arguments"))
            except ValueError:
                log(f"Failed to decode OpenAI tool arguments: {tool_call.get('arguments')}")
        blocks.append(
            {
                "type": "tool_use",
                "id": tool_call.get("id") or f"toolu_{uuid.uuid4().hex[:24]}",
                "name": resolve_tool_name(tool_call.get("name", ""), allowed_tool_names, log),
                "input": parsed_arguments if isinstance(parsed_arguments, dict) else {},
            }
        )
    return blocks, usage, stop_reason
