$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [Console]::OutputEncoding

$CodexHome = Join-Path $env:USERPROFILE ".codex-lab"

function Write-Info {
    param([string]$Message)
    Write-Host "[INFO] $Message" -ForegroundColor Cyan
}

function Resolve-CommandPath {
    param([string]$CommandName)
    $cmd = Get-Command $CommandName -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }
    return $null
}

$codexExe = Resolve-CommandPath -CommandName "codex"
if (-not $codexExe) {
    throw "codex CLI was not found in PATH."
}

New-Item -ItemType Directory -Force -Path $CodexHome | Out-Null

$env:CODEX_HOME = $CodexHome
Write-Info "Using isolated CODEX_HOME: $CodexHome"
Write-Info "This login does not read or overwrite $env:USERPROFILE\.codex."
Write-Host ""

Write-Info "Current shared Codex Bridge login status:"
& $codexExe login status
Write-Host ""

Write-Info "Starting Codex OAuth login for the shared Codex Bridge home."
Write-Host "Complete the browser/device login flow if prompted." -ForegroundColor Yellow
Write-Host ""

& $codexExe login --device-auth

Write-Host ""
Write-Info "Updated shared Codex Bridge login status:"
& $codexExe login status

$authPath = Join-Path $CodexHome "auth.json"
if (Test-Path -LiteralPath $authPath) {
    Write-Info "Shared Codex Bridge auth file exists: $authPath"
} else {
    Write-Warning "No isolated auth.json was found. Login may not have completed."
}
