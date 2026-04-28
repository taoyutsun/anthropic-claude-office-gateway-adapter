# anthropic-claude-office-gateway-adapter

Unofficial local gateway adapter for using third-party LLM providers with Claude for Office Gateway mode.

This project runs a local Anthropic-compatible `/v1/messages` gateway, translates requests to upstream providers, and exposes the local gateway through an HTTPS localhost.run tunnel so Claude for Excel, PowerPoint, and Word can connect to it.

## What This Solves

Claude for Office Gateway mode expects an Anthropic-compatible HTTPS gateway. Many useful models and providers expose Ollama-style, OpenAI-compatible, or Codex runtime interfaces instead.

This adapter bridges those gaps:

- Anthropic Messages API surface for Claude for Office.
- OpenAI-compatible upstream provider support.
- Ollama local or cloud model support.
- Optional Codex app-server bridge for GPT-5.5 through an isolated Codex OAuth home.
- HTTPS tunnel through localhost.run.
- One Windows launcher that prints the Gateway URL and token.

This is not an Anthropic, Microsoft, OpenAI, Ollama, Google, NVIDIA, or localhost.run official project.

## Current Platform Scope

Tested design target:

- Windows 11.
- Claude for Office add-ins using Gateway mode.
- Python 3.10+.
- Windows OpenSSH client.
- Recommended localhost.run account with an SSH key.

The scripts are Windows-first PowerShell launchers. WSL is optional and only used for some legacy provider-env fallback paths.

## Repository Layout

```text
.
├─ README.md
├─ README.en.md
├─ LICENSE
├─ NOTICE
├─ CITATION.cff
├─ SECURITY.md
├─ docs/
├─ examples/
│  └─ ClaudeOfficeProviders.env.example
└─ windows/
   ├─ Start-Claude-Office-CodexBridge.bat
   ├─ Start-Claude-Office-CodexBridge.ps1
   ├─ Start-Claude-Office-CodexBridge-Login.bat
   ├─ Start-Claude-Office-CodexBridge-Login.ps1
   ├─ ClaudeOfficeLauncherProfiles.CodexBridge.json
   ├─ ClaudeOfficeProxy.py
   ├─ ClaudeOfficeOpenAIAdapter.py
   ├─ ClaudeOfficeCodexRuntimeGateway.py
   ├─ ClaudeOfficeProviders.env.example
   ├─ ClaudeOfficeCodexBridgeWatchdog.ps1
   ├─ ClaudeOfficeWatchdog.ps1
   └─ requirements.txt
```

## Quick Start

### 1. Install prerequisites

Install:

- Python 3.10 or newer, available as `python` on PATH.
- Windows OpenSSH Client, available as `ssh` on PATH.
- At least one upstream provider. The following are tested examples, not a hard provider limit:
  - Ollama for local or Ollama Cloud models.
  - Google Gemini API key.
  - NVIDIA API key.
  - Codex CLI login for the experimental E1 CodexBridge GPT-5.5 profile. Codex CLI is not bundled with this repository; install and sign in separately.
  - Other OpenAI-compatible providers by adding or copying an `openai-chat-compat` profile.

Install Python dependencies:

```powershell
cd .\windows
python -m pip install -r requirements.txt
```

### 2. Configure localhost.run SSH key

Using a registered localhost.run account with an SSH key is recommended. It is usually more stable than anonymous `nokey@localhost.run` usage.

Create a key:

```powershell
ssh-keygen -t rsa -b 4096 -f "$env:USERPROFILE\.ssh\localhost_run" -C "localhost.run"
```

Then add the public key to your localhost.run account:

```powershell
Get-Content "$env:USERPROFILE\.ssh\localhost_run.pub"
```

The launcher automatically uses:

```text
%USERPROFILE%\.ssh\localhost_run
```

If your key is elsewhere, set:

```powershell
$env:CLAUDE_OFFICE_LOCALHOSTRUN_SSH_KEY = "C:\path\to\your\private_key"
```

Using a registered localhost.run SSH key generally gives a more stable free tunnel than anonymous `nokey` usage and may improve the chance of retaining a similar hostname after reconnects. It is still not a guaranteed fixed domain. If no key is found, the launcher falls back to `nokey@localhost.run` with a warning.

### 3. Configure provider keys

For Google or NVIDIA profiles:

```powershell
cd .\windows
Copy-Item .\ClaudeOfficeProviders.env.example .\ClaudeOfficeProviders.env
notepad .\ClaudeOfficeProviders.env
```

Fill only the keys you use.

For Ollama profiles, make sure Ollama is installed and the selected model is available. The launcher checks `http://127.0.0.1:11434` and tries to start Ollama if needed.

For CodexBridge GPT-5.5, you need a working Codex CLI installation first. Codex CLI is an official OpenAI tool and is not installed by cloning this repository.

Per the [OpenAI Codex CLI docs](https://developers.openai.com/codex/cli), it can be installed with npm:

```powershell
npm i -g @openai/codex
codex --version
```

Before using CodexBridge, complete a Codex login. You can run `codex` directly and follow the prompts, or use this project's login helper. For Codex authentication behavior, see the [OpenAI Codex authentication docs](https://developers.openai.com/codex/auth):

```powershell
.\Start-Claude-Office-CodexBridge-Login.bat
```

The helper creates or uses an isolated Codex home and does not directly read or overwrite your main `%USERPROFILE%\.codex`:

```text
%USERPROFILE%\.codex-lab
```

Do not commit or share `%USERPROFILE%\.codex-lab\auth.json`.

### 4. Start the adapter

```powershell
.\Start-Claude-Office-CodexBridge.bat
```

Choose a model profile. The launcher starts the local proxy, starts the HTTPS tunnel, then prints:

```text
Gateway URL : https://....lhr.life
Token       : <auto-generated token printed by the launcher>
```

The token is generated automatically on each launch. The batch file also copies the Gateway URL to your clipboard.

### 5. Connect Claude for Office

In Claude for Excel, PowerPoint, or Word:

1. Open the Claude add-in.
2. Choose Gateway / Bedrock / Vertex sign-in mode.
3. Select Gateway.
4. Paste the `Gateway URL`.
5. Enter the `Token` printed by the launcher.
6. Continue.

After sign-in, ask a simple test question first. Then test a small Office operation such as reading or writing a selected cell range.

## Model Profiles

Profiles live in:

```text
windows\ClaudeOfficeLauncherProfiles.CodexBridge.json
```

The included profiles are tested examples, not a provider allowlist:

- Ollama local/cloud models.
- Google OpenAI-compatible API profiles.
- NVIDIA OpenAI-compatible API profiles.
- Experimental CodexBridge GPT-5.5 profile.

You can add new OpenAI-compatible providers by copying an existing `openai-chat-compat` profile and changing:

- `displayName`
- `upstreamModel`
- `upstreamBaseUrl`
- `upstreamTokenEnv`
- `envFile`

## Notes on localhost.run

The adapter needs a public HTTPS URL because Office add-ins cannot reliably connect to arbitrary local HTTP services. localhost.run gives a quick HTTPS tunnel to the local proxy.

For real usage, create a localhost.run account and add an SSH key. Anonymous `nokey@localhost.run` can work for quick tests, but it is less stable and more likely to change or disconnect.

If you need a fixed production URL, use a paid/static tunnel service or deploy the gateway on a server you control.

## Limitations

- This is a local adapter, not a production hosted gateway.
- Free tunnels can disconnect.
- Provider rate limits still apply.
- Office tool-calling behavior depends on the model's ability to follow structured tool instructions.
- CodexBridge is experimental and depends on local Codex CLI app-server behavior.
- The included model list is a reference; provider model names and availability can change.

## Troubleshooting

See:

- [Architecture](docs/architecture.md)
- [localhost.run setup](docs/localhost-run.md)
- [Troubleshooting](docs/troubleshooting.md)
- [Release checklist](docs/release-checklist.md)

## License

This project is licensed under the [Apache License 2.0](LICENSE).

When redistributing or modifying this project, retain `LICENSE` and `NOTICE` according to the Apache-2.0 terms. If you reference this project in an article, tutorial, or research context, see [CITATION.cff](CITATION.cff).

