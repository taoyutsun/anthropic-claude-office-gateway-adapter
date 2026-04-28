param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectRoot,
    [string]$ProfileId,
    [int]$CheckIntervalSeconds = 45
)

$ErrorActionPreference = "Stop"

$StatePath = Join-Path $ProjectRoot "ClaudeOffice.runtime.json"
$LauncherScript = Join-Path $ProjectRoot "Start-Claude-Office-CodexBridge.ps1"
$LogDir = Join-Path $ProjectRoot "logs"
$LogPath = Join-Path $LogDir "claude-office-codex-bridge-watchdog.log"

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

function Write-WatchdogLog {
    param([string]$Message)
    $timestamp = Get-Date -Format "s"
    Add-Content -LiteralPath $LogPath -Value "[$timestamp] $Message" -Encoding utf8
}

function Read-StateSafe {
    if (-not (Test-Path -LiteralPath $StatePath)) {
        return $null
    }

    try {
        return Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    } catch {
        Write-WatchdogLog "Ignoring malformed runtime state file."
        return $null
    }
}

function Test-ProcessAlive {
    param([int]$ProcessId)
    if (-not $ProcessId) {
        return $false
    }
    return [bool](Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Test-LocalProxyReady {
    try {
        Invoke-RestMethod -Method Get -Uri "http://127.0.0.1:4010/healthz" -TimeoutSec 5 | Out-Null
        return $true
    } catch {
        return $false
    }
}

function Test-PublicGatewayReady {
    param(
        [string]$PublicUrl,
        [string]$Token
    )

    if ([string]::IsNullOrWhiteSpace($PublicUrl)) {
        return $false
    }

    try {
        Invoke-RestMethod -Method Get -Uri ($PublicUrl.TrimEnd("/") + "/v1/models") -Headers @{
            "X-Api-Key" = $Token
            "anthropic-version" = "2023-06-01"
        } -TimeoutSec 12 | Out-Null
        return $true
    } catch {
        return $false
    }
}

function Invoke-Recovery {
    param(
        [string]$LauncherPath,
        [string]$RequestedProfileId
    )

    $powershellExe = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"
    $arguments = @(
        "-NoLogo",
        "-ExecutionPolicy", "Bypass",
        "-File", ('"{0}"' -f $LauncherPath),
        "-NonInteractive",
        "-NoWatchdog"
    )
    if (-not [string]::IsNullOrWhiteSpace($RequestedProfileId)) {
        $arguments += @("-ProfileId", ('"{0}"' -f $RequestedProfileId))
    }

    $process = Start-Process -FilePath $powershellExe -ArgumentList $arguments `
        -WorkingDirectory $ProjectRoot -WindowStyle Hidden -Wait -PassThru
    return $process.ExitCode
}

$publicFailureCount = 0
$nextRecoveryAllowedAt = Get-Date
Write-WatchdogLog "Watchdog started for profile '$ProfileId'."

while ($true) {
    Start-Sleep -Seconds $CheckIntervalSeconds

    $state = Read-StateSafe
    if (-not $state) {
        continue
    }

    $activeProfileId = if ($state.profile -and $state.profile.id) { [string]$state.profile.id } else { $ProfileId }
    $proxyAlive = $false
    $tunnelAlive = $false

    if ($state.proxy -and $state.proxy.pid) {
        $proxyAlive = Test-ProcessAlive -ProcessId ([int]$state.proxy.pid)
    }
    if ($state.tunnel -and $state.tunnel.pid) {
        $tunnelAlive = Test-ProcessAlive -ProcessId ([int]$state.tunnel.pid)
    }

    $localReady = $proxyAlive -and (Test-LocalProxyReady)
    $publicReady = $false
    if ($proxyAlive -and $tunnelAlive) {
        $publicReady = Test-PublicGatewayReady -PublicUrl ([string]$state.tunnel.publicUrl) -Token ([string]$state.token)
    }

    if ($publicReady) {
        $publicFailureCount = 0
        continue
    }

    if ($proxyAlive -and $tunnelAlive -and $localReady) {
        $publicFailureCount += 1
        Write-WatchdogLog "Public gateway check failed ($publicFailureCount)."
    } else {
        $publicFailureCount = 2
        Write-WatchdogLog "Detected local failure. proxyAlive=$proxyAlive tunnelAlive=$tunnelAlive localReady=$localReady"
    }

    if ((Get-Date) -lt $nextRecoveryAllowedAt) {
        continue
    }

    if ($publicFailureCount -lt 2) {
        continue
    }

    $oldPublicUrl = ""
    if ($state.tunnel -and $state.tunnel.publicUrl) {
        $oldPublicUrl = [string]$state.tunnel.publicUrl
    }

    Write-WatchdogLog "Starting recovery for profile '$activeProfileId'."
    $exitCode = Invoke-Recovery -LauncherPath $LauncherScript -RequestedProfileId $activeProfileId
    $nextRecoveryAllowedAt = (Get-Date).AddSeconds([Math]::Max(60, $CheckIntervalSeconds))
    $publicFailureCount = 0

    if ($exitCode -ne 0) {
        Write-WatchdogLog "Recovery launcher failed with exit code $exitCode."
        continue
    }

    $newState = Read-StateSafe
    $newPublicUrl = ""
    if ($newState -and $newState.tunnel -and $newState.tunnel.publicUrl) {
        $newPublicUrl = [string]$newState.tunnel.publicUrl
    }

    if ($oldPublicUrl -and $newPublicUrl -and ($oldPublicUrl -ne $newPublicUrl)) {
        Write-WatchdogLog "Recovery succeeded but tunnel URL changed: $oldPublicUrl -> $newPublicUrl"
    } elseif ($newPublicUrl) {
        Write-WatchdogLog "Recovery succeeded. Gateway URL: $newPublicUrl"
    } else {
        Write-WatchdogLog "Recovery succeeded, but the new gateway URL could not be read."
    }
}

