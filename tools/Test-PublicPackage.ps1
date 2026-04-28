param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = "Stop"

$windows = Join-Path $Root "windows"
$psFiles = @(
    "Start-Claude-Office-CodexBridge.ps1",
    "Start-Claude-Office-CodexBridge-Login.ps1",
    "ClaudeOfficeCodexBridgeWatchdog.ps1"
)

foreach ($name in $psFiles) {
    $path = Join-Path $windows $name
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Missing file: $path"
    }
    $errors = $null
    $tokens = $null
    [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path -LiteralPath $path), [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors) {
        $errors | Format-List * | Out-String | Write-Error
        throw "PowerShell syntax check failed: $path"
    }
}

$profilePath = Join-Path $windows "ClaudeOfficeLauncherProfiles.CodexBridge.json"
Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json | Out-Null

$forbiddenFilePatterns = @(
    "*.env",
    "auth.json",
    "*.pem",
    "*.key",
    "*.pfx",
    "*.pyc",
    "*.log",
    "*.runtime.json",
    "*.current-gateway.txt"
)

foreach ($pattern in $forbiddenFilePatterns) {
    $hits = Get-ChildItem -LiteralPath $Root -Recurse -Force -File -Filter $pattern -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike "*.env.example" }
    if ($hits) {
        $hits | Select-Object FullName | Format-Table -AutoSize
        throw "Forbidden local/runtime file pattern found: $pattern"
    }
}

$userProfilePattern = [regex]::Escape($env:USERPROFILE)
$wslUserPattern = if ($env:USERNAME) { "/home/$([regex]::Escape($env:USERNAME))" } else { "/home/[^/\\s]+" }
$secretPattern = "sk-(ant-)?[A-Za-z0-9_\-]{16,}|AIza[A-Za-z0-9_\-]{20,}|gsk_[A-Za-z0-9_\-]{16,}|nvapi-[A-Za-z0-9_\-]{16,}|xai-[A-Za-z0-9_\-]{16,}|$userProfilePattern|$wslUserPattern"
$textFiles = Get-ChildItem -LiteralPath $Root -Recurse -Force -File |
    Where-Object { $_.Extension -notin @(".pyc", ".png", ".jpg", ".jpeg", ".gif", ".ico", ".exe", ".dll") }
$hits = $textFiles | Select-String -Pattern $secretPattern -ErrorAction SilentlyContinue
if ($hits) {
    $hits | Select-Object Path, LineNumber, Line | Format-Table -AutoSize -Wrap
    throw "Potential secret or personal path pattern found."
}

Write-Host "Public package checks passed." -ForegroundColor Green

