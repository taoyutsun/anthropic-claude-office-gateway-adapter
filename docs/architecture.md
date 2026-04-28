# Architecture

## Flow

```text
Claude for Office
  -> HTTPS Gateway URL from localhost.run
  -> local SSH reverse tunnel
  -> local Python Anthropic-compatible gateway on 127.0.0.1:4010
  -> selected upstream provider
```

The Office add-in sends Anthropic-style requests to `/v1/messages`. The adapter normalizes those requests and forwards them to the selected upstream provider.

## Main Components

- `Start-Claude-Office-CodexBridge.bat`: user entrypoint.
- `Start-Claude-Office-CodexBridge.ps1`: orchestration launcher.
- `ClaudeOfficeProxy.py`: Anthropic-compatible proxy for Ollama and OpenAI-compatible providers.
- `ClaudeOfficeOpenAIAdapter.py`: OpenAI-compatible response normalization.
- `ClaudeOfficeCodexRuntimeGateway.py`: optional Codex app-server bridge.
- `ClaudeOfficeLauncherProfiles.CodexBridge.json`: provider/model profiles.
- `ClaudeOfficeCodexBridgeWatchdog.ps1`: optional recovery monitor.

## Provider Modes

### Ollama Anthropic

Uses Ollama's local Anthropic-compatible endpoint at `http://127.0.0.1:11434`.

### OpenAI-Compatible Providers

Accepts Claude for Office's Anthropic-style input, converts it to OpenAI-compatible chat/completions shape, calls the upstream provider, then converts the response back to Anthropic message format.

### Codex Runtime Bridge

Starts a local Codex app-server and talks to it over WebSocket. This route uses an isolated `CODEX_HOME` at `%USERPROFILE%\.codex-lab` and is intended for GPT-5.5 experimentation without reusing OpenClaw.

## Office Tool Handling

Claude for Office can provide tool schemas for spreadsheet, document, or presentation operations. The adapter keeps the Anthropic tool envelope stable and tries to normalize responses so Office receives valid text or tool-call blocks.

Models vary in how reliably they call tools. Stronger instruction-following models usually work better for Office editing tasks.

