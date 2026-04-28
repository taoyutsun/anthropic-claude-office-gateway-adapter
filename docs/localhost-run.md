# localhost.run Setup

This project uses localhost.run to expose the local adapter through HTTPS.

## Recommended SSH Key

Create a key:

```powershell
ssh-keygen -t rsa -b 4096 -f "$env:USERPROFILE\.ssh\localhost_run" -C "localhost.run"
```

Copy the public key:

```powershell
Get-Content "$env:USERPROFILE\.ssh\localhost_run.pub"
```

Add it to your localhost.run account.

The launcher uses the private key at:

```text
%USERPROFILE%\.ssh\localhost_run
```

To use a different key:

```powershell
$env:CLAUDE_OFFICE_LOCALHOSTRUN_SSH_KEY = "C:\path\to\private_key"
```

## What If You Do Not Have a Key?

Anonymous `nokey@localhost.run` is convenient for demos, but it is less predictable. This package falls back to `nokey@localhost.run` if no SSH key is found, but a registered account key is recommended for more stable repeated reconnects.

This still does not guarantee a permanent hostname. If you need a fixed domain, use a static tunnel plan or host the gateway on a server.

## What the Launcher Runs

The launcher starts an SSH reverse tunnel equivalent to:

```powershell
ssh -i "$env:USERPROFILE\.ssh\localhost_run" -R 80:127.0.0.1:4010 localhost.run
```

The public HTTPS URL printed by localhost.run is the Gateway URL to paste into Claude for Office.

