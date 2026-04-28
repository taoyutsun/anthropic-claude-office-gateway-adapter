# Troubleshooting

## Claude for Office says it cannot reach the gateway

Check:

- The launcher window is still open or the watchdog is running.
- The Gateway URL starts with `https://`.
- The token matches the value printed by the launcher for this run. By default, `gatewayToken` is `auto`, so the token changes on each launch.
- The localhost.run tunnel printed a URL.
- Your firewall or network is not blocking SSH.

## The launcher says localhost.run SSH key was not found

Create and register the key:

```powershell
ssh-keygen -t rsa -b 4096 -f "$env:USERPROFILE\.ssh\localhost_run" -C "localhost.run"
Get-Content "$env:USERPROFILE\.ssh\localhost_run.pub"
```

Add the public key to localhost.run, then rerun the launcher.

## Google or NVIDIA profile says no token is available

Create:

```text
windows\ClaudeOfficeProviders.env
```

from:

```text
windows\ClaudeOfficeProviders.env.example
```

Then fill the relevant key.

## CodexBridge profile says auth is missing

Run:

```powershell
cd .\windows
.\Start-Claude-Office-CodexBridge-Login.bat
```

This should create `%USERPROFILE%\.codex-lab\auth.json`.

## Office signs in but tool actions fail

Try:

- A smaller selected range.
- A stronger model profile.
- Clear instructions such as "use the tool" and specify the exact target cells.
- If the model writes to non-empty cells, explicitly allow overwrite in the prompt.

Example:

```text
Use the tool to write the selected range into A1:C3. It is OK to overwrite existing cells.
```

## Upstream rate limit

The adapter cannot bypass provider rate limits. If you see `429 Too Many Requests`, wait or switch to another model/provider profile.

