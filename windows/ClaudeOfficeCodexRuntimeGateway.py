#!/usr/bin/env python3
import argparse
import asyncio
import json
import os
import sys
import time
import traceback
import uuid
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Callable, Dict, List, Optional

try:
    import websockets
except ImportError as exc:  # pragma: no cover
    print("Missing Python dependency: websockets", file=sys.stderr)
    raise exc


SERVER_VERSION = "codex-runtime-office-gateway/0.1"


def now_ms() -> int:
    return int(time.time() * 1000)


def compact_json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def load_lab_tokens(codex_home: str) -> Optional[Dict[str, str]]:
    auth_path = os.path.join(codex_home, "auth.json")
    try:
        with open(auth_path, "r", encoding="utf-8") as handle:
            auth = json.load(handle)
        tokens = auth.get("tokens") or {}
        access_token = tokens.get("access_token")
        account_id = tokens.get("account_id") or auth.get("chatgpt_account_id")
        if access_token and account_id:
            return {
                "accessToken": access_token,
                "chatgptAccountId": account_id,
                "chatgptPlanType": auth.get("chatgpt_plan_type"),
            }
    except Exception:
        return None
    return None


class JsonRpcClient:
    def __init__(self, ws: Any, codex_home: str, log: Callable[[str], None]):
        self.ws = ws
        self.codex_home = codex_home
        self.log = log
        self.next_id = 1

    async def send_request(
        self,
        method: str,
        params: Optional[Dict[str, Any]] = None,
        notification_handler: Optional[Callable[[Dict[str, Any]], None]] = None,
        timeout_s: int = 120,
    ) -> Any:
        request_id = self.next_id
        self.next_id += 1
        payload = {
            "jsonrpc": "2.0",
            "id": request_id,
            "method": method,
            "params": params or {},
        }
        await self.ws.send(compact_json(payload))
        deadline = time.time() + timeout_s

        while True:
            remaining = deadline - time.time()
            if remaining <= 0:
                raise TimeoutError(f"Timed out waiting for JSON-RPC response to {method}.")

            raw = await asyncio.wait_for(self.ws.recv(), timeout=remaining)
            message = json.loads(raw)

            if message.get("id") == request_id and ("result" in message or "error" in message):
                if message.get("error"):
                    raise RuntimeError(f"{method} failed: {message['error']}")
                return message.get("result")

            await self._handle_incoming(message, notification_handler)

    async def recv_until(
        self,
        predicate: Callable[[Dict[str, Any]], bool],
        notification_handler: Optional[Callable[[Dict[str, Any]], None]] = None,
        timeout_s: int = 180,
    ) -> Dict[str, Any]:
        deadline = time.time() + timeout_s
        while True:
            remaining = deadline - time.time()
            if remaining <= 0:
                raise TimeoutError("Timed out waiting for Codex runtime turn completion.")
            raw = await asyncio.wait_for(self.ws.recv(), timeout=remaining)
            message = json.loads(raw)
            await self._handle_incoming(message, notification_handler)
            if predicate(message):
                return message

    async def _handle_incoming(
        self,
        message: Dict[str, Any],
        notification_handler: Optional[Callable[[Dict[str, Any]], None]],
    ) -> None:
        if "method" in message and "id" in message:
            await self._handle_server_request(message)
            return

        if notification_handler is not None:
            notification_handler(message)

    async def _handle_server_request(self, message: Dict[str, Any]) -> None:
        method = message.get("method")
        request_id = message.get("id")

        if method == "account/chatgptAuthTokens/refresh":
            tokens = load_lab_tokens(self.codex_home)
            if tokens:
                await self.ws.send(compact_json({"jsonrpc": "2.0", "id": request_id, "result": tokens}))
                self.log("Answered Codex auth-token refresh request with isolated lab token metadata.")
                return

        await self.ws.send(
            compact_json(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "error": {"code": -32601, "message": f"Unsupported server request: {method}"},
                }
            )
        )
        self.log(f"Rejected unsupported Codex app-server request: {method}")


class CodexRuntimeBridge:
    def __init__(self, args: argparse.Namespace):
        self.args = args

    def log(self, message: str) -> None:
        line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {message}"
        print(line, flush=True)

    async def generate_text(self, prompt: str, request_model: Optional[str] = None) -> str:
        model = request_model or self.args.model
        deltas: List[str] = []
        final_items: List[str] = []
        thread_id: Optional[str] = None

        def handle_notification(message: Dict[str, Any]) -> None:
            method = message.get("method")
            params = message.get("params") or {}
            if method == "item/agentMessage/delta":
                delta = params.get("delta")
                if isinstance(delta, str):
                    deltas.append(delta)
            elif method == "thread/started":
                thread = params.get("thread") or {}
                self.log(f"Codex thread started: {thread.get('id', '<unknown>')}")
            elif method == "turn/completed":
                turn = params.get("turn") or {}
                for item in turn.get("items") or []:
                    if item.get("type") == "agentMessage" and isinstance(item.get("text"), str):
                        final_items.append(item["text"])
                status = turn.get("status")
                error = turn.get("error")
                if status == "failed" and error:
                    raise RuntimeError(f"Codex turn failed: {error}")

        async with websockets.connect(self.args.app_server_url, max_size=None, ping_interval=20) as ws:
            client = JsonRpcClient(ws, self.args.codex_home, self.log)
            await client.send_request(
                "initialize",
                {
                    "clientInfo": {
                        "name": "codex-runtime-office-gateway",
                        "title": "Codex Runtime Office Gateway",
                        "version": "0.1",
                    },
                    "capabilities": {"experimentalApi": True},
                },
                notification_handler=handle_notification,
                timeout_s=30,
            )

            thread_response = await client.send_request(
                "thread/start",
                {
                    "cwd": self.args.workspace,
                    "model": model,
                    "approvalPolicy": "never",
                    "sandbox": "read-only",
                    "ephemeral": True,
                    "baseInstructions": self.base_instructions(),
                    "developerInstructions": self.developer_instructions(),
                    "sessionStartSource": "startup",
                    "personality": "pragmatic",
                },
                notification_handler=handle_notification,
                timeout_s=45,
            )
            thread = (thread_response or {}).get("thread") or {}
            thread_id = thread.get("id")
            if not thread_id:
                raise RuntimeError(f"Codex thread/start did not return a thread id: {thread_response}")

            await client.send_request(
                "turn/start",
                {
                    "threadId": thread_id,
                    "input": [{"type": "text", "text": prompt}],
                    "model": model,
                    "effort": self.args.reasoning_effort,
                    "approvalPolicy": "never",
                    "personality": "pragmatic",
                },
                notification_handler=handle_notification,
                timeout_s=45,
            )

            completed = await client.recv_until(
                lambda msg: msg.get("method") == "turn/completed"
                and (msg.get("params") or {}).get("threadId") == thread_id,
                notification_handler=handle_notification,
                timeout_s=self.args.turn_timeout,
            )

            turn = (completed.get("params") or {}).get("turn") or {}
            if turn.get("status") == "failed":
                error = turn.get("error") or {}
                raise RuntimeError(error.get("message") or f"Codex turn failed: {error}")

        text = "".join(deltas).strip()
        if not text and final_items:
            text = "\n\n".join(x.strip() for x in final_items if x.strip()).strip()
        return text

    def base_instructions(self) -> str:
        return (
            "You are an Office assistant served through an Anthropic-compatible gateway. "
            "Answer the user's Office task directly. Do not mention Codex, OpenClaw, CLI, "
            "workspace bootstrap files, hidden runtime details, or OAuth unless the user asks "
            "about the infrastructure. Use Traditional Chinese by default when the user writes "
            "Chinese. Keep answers practical and concise."
        )

    def developer_instructions(self) -> str:
        return (
            "This is an experimental Codex runtime bridge for Office. If the prompt contains an "
            "OFFICE_TOOL_BRIDGE section, follow that section exactly and output only the requested "
            "JSON object. If no Office tools are provided, answer in normal text and do not claim "
            "that you used Office tools."
        )


class OfficeGatewayHandler(BaseHTTPRequestHandler):
    bridge: CodexRuntimeBridge
    gateway_token: str
    public_model: str

    server_version = SERVER_VERSION

    def log_message(self, fmt: str, *args: Any) -> None:
        self.bridge.log(f"{self.address_string()} {fmt % args}")

    def do_OPTIONS(self) -> None:
        self.send_response(HTTPStatus.NO_CONTENT)
        self.send_cors_headers()
        self.end_headers()

    def do_GET(self) -> None:
        if self.path.startswith("/healthz"):
            self.send_json({"ok": True, "service": SERVER_VERSION})
            return

        if self.path.startswith("/v1/messages"):
            if not self.check_auth():
                self.send_auth_error()
                return
            self.send_json({"ok": True})
            return

        if self.path.startswith("/v1/models"):
            if not self.check_auth():
                self.send_auth_error()
                return
            self.send_json(
                {
                    "object": "list",
                    "data": [
                        {
                            "id": self.public_model,
                            "object": "model",
                            "created": 0,
                            "owned_by": "codex-runtime-lab",
                            "display_name": self.public_model,
                        }
                    ],
                }
            )
            return

        self.send_error(HTTPStatus.NOT_FOUND)

    def do_POST(self) -> None:
        if not self.path.startswith("/v1/messages"):
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        if not self.check_auth():
            self.send_auth_error()
            return

        try:
            body = self.read_json_body()
            stream = bool(body.get("stream"))
            prompt = self.build_prompt(body)
            tools = body.get("tools") if isinstance(body.get("tools"), list) else []
            request_model = self.bridge.args.model
            if stream:
                self.handle_streaming(prompt, request_model, tools)
            else:
                text = asyncio.run(self.bridge.generate_text(prompt, request_model=request_model))
                blocks = self.blocks_from_model_text(text, tools)
                self.send_anthropic_message(blocks)
        except Exception as exc:
            self.bridge.log("Request failed: " + repr(exc))
            self.bridge.log(traceback.format_exc())
            self.send_json(
                {
                    "type": "error",
                    "error": {"type": "api_error", "message": f"Codex runtime bridge error: {exc}"},
                },
                status=HTTPStatus.INTERNAL_SERVER_ERROR,
            )

    def handle_streaming(self, prompt: str, request_model: str, tools: List[Dict[str, Any]]) -> None:
        message_id = f"msg_{uuid.uuid4().hex[:24]}"
        self.send_response(HTTPStatus.OK)
        self.send_cors_headers()
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()

        self.write_sse(
            "message_start",
            {
                "type": "message_start",
                "message": {
                    "id": message_id,
                    "type": "message",
                    "role": "assistant",
                    "model": self.public_model,
                    "content": [],
                    "stop_reason": None,
                    "stop_sequence": None,
                    "usage": {"input_tokens": 0, "output_tokens": 0},
                },
            },
        )
        try:
            text = asyncio.run(self.bridge.generate_text(prompt, request_model=request_model))
        except Exception as exc:
            text = f"Codex runtime bridge error: {exc}"

        if not text:
            text = "The Codex runtime bridge returned no text content."

        blocks = self.blocks_from_model_text(text, tools)
        self.stream_content_blocks(blocks)
        stop_reason = "tool_use" if self.has_tool_use(blocks) else "end_turn"
        self.write_sse(
            "message_delta",
            {
                "type": "message_delta",
                "delta": {"stop_reason": stop_reason, "stop_sequence": None},
                "usage": {"output_tokens": 0},
            },
        )
        self.write_sse("message_stop", {"type": "message_stop"})
        self.close_connection = True

    def build_prompt(self, body: Dict[str, Any]) -> str:
        sections: List[str] = []
        system_value = body.get("system")
        if isinstance(system_value, str) and system_value.strip():
            sections.append("System instructions from Office client:\n" + system_value.strip())
        elif isinstance(system_value, list):
            system_text = self.extract_text_from_blocks(system_value)
            if system_text:
                sections.append("System instructions from Office client:\n" + system_text)

        messages = body.get("messages") or []
        for message in messages:
            role = message.get("role", "user")
            content = self.extract_text_from_blocks(message.get("content"))
            if content:
                sections.append(f"{role.upper()}:\n{content}")

        tools = body.get("tools") if isinstance(body.get("tools"), list) else []
        if tools:
            sections.append(self.build_tool_bridge_prompt(tools))

        if not sections:
            sections.append("USER:\nHello")
        return "\n\n".join(sections).strip()

    def build_tool_bridge_prompt(self, tools: List[Dict[str, Any]]) -> str:
        compact_tools = []
        for tool in tools:
            if not isinstance(tool, dict):
                continue
            compact_tools.append(
                {
                    "name": tool.get("name", ""),
                    "description": tool.get("description", ""),
                    "input_schema": tool.get("input_schema") or {"type": "object", "properties": {}},
                }
            )
        return (
            "OFFICE_TOOL_BRIDGE:\n"
            "The following are real Microsoft Office client tools. If the user asks to edit, write, "
            "read, inspect, or otherwise operate on the workbook or presentation, choose the "
            "appropriate tool call instead of saying tools are unavailable.\n"
            "Output ONLY one JSON object, with no markdown fences and no extra prose.\n"
            "Use this schema when calling tools:\n"
            '{"tool_calls":[{"name":"tool_name","input":{}}]}\n'
            "Use this schema when no tool is needed:\n"
            '{"text":"final answer"}\n'
            "If a tool input requires a cells object, it must be a non-empty object keyed by "
            "A1-style cell addresses such as A1, B2, or L10. When writing over existing cells "
            "because the user explicitly requested replacement, include allow_overwrite=true "
            "when the tool schema supports it.\n"
            "Available tools JSON:\n"
            + json.dumps(compact_tools, ensure_ascii=False)
        )

    def extract_text_from_blocks(self, value: Any) -> str:
        if isinstance(value, str):
            return value.strip()
        if isinstance(value, list):
            parts: List[str] = []
            for item in value:
                if isinstance(item, str):
                    parts.append(item)
                elif isinstance(item, dict):
                    item_type = item.get("type")
                    if item_type in ("text", "input_text"):
                        text = item.get("text")
                        if isinstance(text, str):
                            parts.append(text)
                    elif item_type == "tool_result":
                        parts.append(self.extract_text_from_blocks(item.get("content")))
                    elif item_type == "image":
                        parts.append("[Image input omitted by lab gateway]")
            return "\n".join(part.strip() for part in parts if part and part.strip()).strip()
        if isinstance(value, dict):
            return self.extract_text_from_blocks(value.get("content") or value.get("text") or "")
        return ""

    def read_json_body(self) -> Dict[str, Any]:
        length = int(self.headers.get("Content-Length", "0") or "0")
        raw = self.rfile.read(length)
        if not raw:
            return {}
        return json.loads(raw.decode("utf-8-sig"))

    def check_auth(self) -> bool:
        expected_bearer = f"Bearer {self.gateway_token}"
        candidates = [
            self.headers.get("Authorization", ""),
            self.headers.get("x-api-key", ""),
            self.headers.get("api-key", ""),
            self.headers.get("anthropic-api-key", ""),
            self.headers.get("Proxy-Authorization", ""),
        ]
        for candidate in candidates:
            value = candidate.strip()
            if value == expected_bearer or value == self.gateway_token:
                return True
        return False

    def send_auth_error(self) -> None:
        self.send_json(
            {"type": "error", "error": {"type": "authentication_error", "message": "Invalid or missing bearer token."}},
            status=HTTPStatus.UNAUTHORIZED,
        )

    def send_anthropic_message(self, blocks: List[Dict[str, Any]]) -> None:
        if not blocks:
            blocks = [{"type": "text", "text": "The Codex runtime bridge returned no text content."}]
        self.send_json(
            {
                "id": f"msg_{uuid.uuid4().hex[:24]}",
                "type": "message",
                "role": "assistant",
                "model": self.public_model,
                "content": blocks,
                "stop_reason": "tool_use" if self.has_tool_use(blocks) else "end_turn",
                "stop_sequence": None,
                "usage": {"input_tokens": 0, "output_tokens": 0},
            }
        )

    def stream_content_blocks(self, blocks: List[Dict[str, Any]]) -> None:
        if not blocks:
            blocks = [{"type": "text", "text": "The Codex runtime bridge returned no text content."}]

        for index, block in enumerate(blocks):
            block_type = block.get("type")
            if block_type == "tool_use":
                tool_id = block.get("id") or f"toolu_{uuid.uuid4().hex[:24]}"
                tool_name = block.get("name", "")
                tool_input = block.get("input") if isinstance(block.get("input"), dict) else {}
                self.write_sse(
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {"type": "tool_use", "id": tool_id, "name": tool_name, "input": {}},
                    },
                )
                tool_input_json = json.dumps(tool_input, ensure_ascii=False, separators=(",", ":"))
                if tool_input_json and tool_input_json != "{}":
                    self.write_sse(
                        "content_block_delta",
                        {
                            "type": "content_block_delta",
                            "index": index,
                            "delta": {"type": "input_json_delta", "partial_json": tool_input_json},
                        },
                    )
                self.write_sse("content_block_stop", {"type": "content_block_stop", "index": index})
                continue

            text = block.get("text", "") if isinstance(block.get("text"), str) else ""
            self.write_sse(
                "content_block_start",
                {"type": "content_block_start", "index": index, "content_block": {"type": "text", "text": ""}},
            )
            for chunk in self.chunk_text(text):
                self.write_sse(
                    "content_block_delta",
                    {"type": "content_block_delta", "index": index, "delta": {"type": "text_delta", "text": chunk}},
                )
            self.write_sse("content_block_stop", {"type": "content_block_stop", "index": index})

    def blocks_from_model_text(self, text: str, tools: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
        if not tools:
            return [{"type": "text", "text": text or "The Codex runtime bridge returned no text content."}]

        allowed_names = {
            str(tool.get("name", "")): str(tool.get("name", ""))
            for tool in tools
            if isinstance(tool, dict) and tool.get("name")
        }
        parsed = self.try_parse_json_object(text)
        if not isinstance(parsed, dict):
            return [{"type": "text", "text": text or "The Codex runtime bridge returned no text content."}]

        blocks: List[Dict[str, Any]] = []
        response_text = parsed.get("text")
        if isinstance(response_text, str) and response_text.strip():
            blocks.append({"type": "text", "text": response_text.strip()})

        tool_calls = parsed.get("tool_calls") or parsed.get("office_tool_calls") or []
        if isinstance(tool_calls, dict):
            tool_calls = [tool_calls]
        if isinstance(tool_calls, list):
            for call in tool_calls:
                if not isinstance(call, dict):
                    continue
                name = self.resolve_tool_name(str(call.get("name", "")), allowed_names)
                if not name:
                    continue
                tool_input = call.get("input") if isinstance(call.get("input"), dict) else {}
                blocks.append(
                    {
                        "type": "tool_use",
                        "id": call.get("id") or f"toolu_{uuid.uuid4().hex[:24]}",
                        "name": name,
                        "input": tool_input,
                    }
                )

        if blocks:
            return blocks
        return [{"type": "text", "text": text or "The Codex runtime bridge returned no text content."}]

    def try_parse_json_object(self, text: str) -> Optional[Dict[str, Any]]:
        if not text:
            return None
        candidate = text.strip()
        if candidate.startswith("```"):
            candidate = candidate.strip("`").strip()
            if candidate.lower().startswith("json"):
                candidate = candidate[4:].strip()
        for raw in (candidate, self.extract_first_json_object(candidate)):
            if not raw:
                continue
            try:
                value = json.loads(raw)
                if isinstance(value, dict):
                    return value
            except Exception:
                continue
        return None

    def extract_first_json_object(self, text: str) -> str:
        start = text.find("{")
        end = text.rfind("}")
        if start >= 0 and end > start:
            return text[start : end + 1]
        return ""

    def resolve_tool_name(self, candidate: str, allowed_names: Dict[str, str]) -> str:
        if candidate in allowed_names:
            return allowed_names[candidate]
        lower_map = {key.lower(): value for key, value in allowed_names.items()}
        return lower_map.get(candidate.lower(), "")

    def has_tool_use(self, blocks: List[Dict[str, Any]]) -> bool:
        return any(block.get("type") == "tool_use" for block in blocks or [])

    def send_json(self, payload: Dict[str, Any], status: HTTPStatus = HTTPStatus.OK) -> None:
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_cors_headers()
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def send_cors_headers(self) -> None:
        self.send_header("Access-Control-Allow-Origin", "*")
        requested_headers = self.headers.get("Access-Control-Request-Headers")
        self.send_header("Access-Control-Allow-Headers", requested_headers or "*")
        self.send_header("Access-Control-Allow-Methods", "GET,POST,OPTIONS,HEAD")
        self.send_header("Access-Control-Max-Age", "86400")

    def write_sse(self, event: str, payload: Dict[str, Any]) -> None:
        self.write_raw(f"event: {event}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8"))

    def write_raw(self, data: bytes) -> None:
        self.wfile.write(data)
        self.wfile.flush()

    def chunk_text(self, text: str, size: int = 180) -> List[str]:
        return [text[i : i + size] for i in range(0, len(text), size)] or [""]


def main() -> int:
    parser = argparse.ArgumentParser(description="Anthropic-compatible Office gateway backed by Codex app-server.")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=4025)
    parser.add_argument("--token", default="ollama")
    parser.add_argument("--public-model", default="claude-opus-4-6")
    parser.add_argument("--model", default="gpt-5.5")
    parser.add_argument("--reasoning-effort", default="low")
    parser.add_argument("--app-server-url", default="ws://127.0.0.1:4060")
    parser.add_argument("--codex-home", default=os.path.expanduser("~/.codex-lab"))
    parser.add_argument("--workspace", required=True)
    parser.add_argument("--turn-timeout", type=int, default=240)
    args = parser.parse_args()

    os.makedirs(args.workspace, exist_ok=True)
    bridge = CodexRuntimeBridge(args)
    OfficeGatewayHandler.bridge = bridge
    OfficeGatewayHandler.gateway_token = args.token
    OfficeGatewayHandler.public_model = args.public_model

    server = ThreadingHTTPServer((args.host, args.port), OfficeGatewayHandler)
    bridge.log(f"Starting {SERVER_VERSION} on http://{args.host}:{args.port}")
    bridge.log(f"Codex app-server: {args.app_server_url}")
    bridge.log(f"Model: {args.model}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        return 0
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
