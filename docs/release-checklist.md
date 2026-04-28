# Release Checklist

Before publishing:

- Choose and add a license.
- Confirm `.gitignore` excludes `.env`, `auth.json`, logs, runtime state, certificates, and private keys.
- Run the package test script or manually parse the PowerShell/JSON files.
- Search for personal paths and secrets.
- Test at least one provider path from a clean folder.
- Confirm README instructions match the published file layout.

Recommended safety scan:

```powershell
Select-String -Path .\**\* -Pattern "sk-|AIza|gsk_|nvapi-|xai-|auth.json|C:\\Users\\your-name" -ErrorAction SilentlyContinue
```
