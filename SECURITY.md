# Security

This repository is designed to run a local adapter on your machine and expose it to Claude for Office through an HTTPS tunnel.

Do not commit or share:

- API keys or provider `.env` files.
- `%USERPROFILE%\.codex-lab\auth.json`.
- `%USERPROFILE%\.codex\auth.json`.
- SSH private keys such as `%USERPROFILE%\.ssh\localhost_run`.
- Runtime files, logs, generated tunnel state, or gateway URLs.

The Office Gateway token is generated locally by the launcher when `gatewayToken` is set to `auto`. It is not an external provider API key. You can set a fixed local token in `ClaudeOfficeLauncherProfiles.CodexBridge.json` if needed.

If you accidentally expose a provider API key, rotate or revoke it from the provider dashboard immediately.

