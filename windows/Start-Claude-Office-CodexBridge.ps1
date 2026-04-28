param(
    [string]$ProfileId,
    [switch]$NonInteractive,
    [switch]$DryRun,
    [switch]$NoWatchdog
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [Console]::OutputEncoding

$ProjectRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$ProxyScript = Join-Path $ProjectRoot "ClaudeOfficeProxy.py"
$CodexRuntimeGatewayScript = Join-Path $ProjectRoot "ClaudeOfficeCodexRuntimeGateway.py"
$WatchdogScript = Join-Path $ProjectRoot "ClaudeOfficeCodexBridgeWatchdog.ps1"
$StatePath = Join-Path $ProjectRoot "ClaudeOffice.runtime.json"
$LogDir = Join-Path $ProjectRoot "logs"
$ConfigPath = Join-Path $ProjectRoot "ClaudeOfficeLauncherProfiles.CodexBridge.json"
$GatewayInfoPath = Join-Path $ProjectRoot "ClaudeOffice.current-gateway.txt"

$ProxyPort = 4010
$ProxyHealthUrl = "http://127.0.0.1:$ProxyPort/healthz"
$GatewayToken = "ollama"
$PublicModel = "claude-opus-4-6"
$UpstreamBaseUrl = "http://127.0.0.1:11434"
$UpstreamToken = "ollama"
$UpstreamModel = "minimax-m2.7:cloud"
$UpstreamOpenClawModel = ""
$SelectedProviderKind = "ollama-anthropic"
$SelectedProfile = $null
$TunnelProvider = "localhost.run"
$MinimumUpstreamMaxTokens = 0
$UseOpenClawGatewayConfig = $false
$UseOpenClawGatewayAutoStart = $false
$UseOpenClawOfficeGateway = $false
$OpenClawDistro = "Ubuntu"
$OpenClawOfficeConfigPath = Join-Path $ProjectRoot "OpenClaw-Office-Gateway.generated.json"
$OpenClawOfficeWslConfigPath = '~/.openclaw-office/openclaw-office-gateway.generated.json'
$OpenClawOfficeWorkspacePath = "/home/$($env:USERNAME)/.openclaw-office/office-workspace"
$UseCodexRuntimeBridge = $false
$CodexRuntimeCodexHome = Join-Path $env:USERPROFILE ".codex-lab"
$CodexRuntimeWorkspace = Join-Path $ProjectRoot "codex-runtime-workspace"
$CodexRuntimeAppServerPort = 4061
$CodexRuntimeAppServerUrl = "ws://127.0.0.1:$CodexRuntimeAppServerPort"
$CodexRuntimeReasoningEffort = "low"

function Write-Info {
    param([string]$Message)
    Write-Host "[INFO] $Message" -ForegroundColor Cyan
}

function Write-WarnLine {
    param([string]$Message)
    Write-Host "[WARN] $Message" -ForegroundColor Yellow
}

function Write-ErrorLine {
    param([string]$Message)
    Write-Host "[ERROR] $Message" -ForegroundColor Red
}

function Normalize-ProcessEnvironment {
    $keys = [System.Environment]::GetEnvironmentVariables("Process").Keys
    if (($keys -contains "Path") -and ($keys -contains "PATH")) {
        [System.Environment]::SetEnvironmentVariable("PATH", $null, "Process")
    }
}

function New-GatewayToken {
    $bytes = [byte[]]::new(24)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    return ([Convert]::ToBase64String($bytes)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Resolve-GatewayToken {
    param($Config)

    $configured = ""
    if ($Config -and ($Config.PSObject.Properties.Name -contains "gatewayToken")) {
        $configured = [string]$Config.gatewayToken
    }

    if ([string]::IsNullOrWhiteSpace($configured) -or $configured -ieq "auto") {
        return New-GatewayToken
    }

    return $configured
}

function Read-State {
    if (-not (Test-Path -LiteralPath $StatePath)) {
        return $null
    }

    try {
        return Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    } catch {
        Write-WarnLine "Ignoring malformed runtime state file."
        return $null
    }
}

function Write-State {
    param([hashtable]$State)
    $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $StatePath -Encoding utf8
}

function Write-GatewayInfoFile {
    param(
        [string]$ProfileSummary,
        [string]$PublicUrl
    )

    $lines = @(
        "updated_at=$(Get-Date -Format s)",
        "profile=$ProfileSummary",
        "gateway_url=$PublicUrl",
        "token=$GatewayToken",
        "model=$PublicModel",
        "upstream_model=$UpstreamModel",
        "upstream_base_url=$UpstreamBaseUrl",
        "tunnel_provider=$TunnelProvider"
    )
    if (-not [string]::IsNullOrWhiteSpace($UpstreamOpenClawModel)) {
        $lines += "upstream_backend_model=$UpstreamOpenClawModel"
    }
    Set-Content -LiteralPath $GatewayInfoPath -Value $lines -Encoding utf8
}

function Load-LauncherConfig {
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Launcher profile config not found: $ConfigPath"
    }

    try {
        $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
    } catch {
        throw "Launcher profile config is invalid JSON: $ConfigPath"
    }

    $profiles = @($config.profiles)
    if (-not $profiles -or $profiles.Count -eq 0) {
        throw "Launcher profile config contains no profiles: $ConfigPath"
    }

    return $config
}

function Resolve-EnvFilePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $null
    }

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return $Path
    }

    return Join-Path $ProjectRoot $Path
}

function Import-EnvFile {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return
    }

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Env file not found: $Path"
    }

    Import-EnvLines -Lines (Get-Content -LiteralPath $Path -Encoding utf8)
}

function Import-EnvLines {
    param([string[]]$Lines)

    foreach ($line in $Lines) {
        $trimmed = $line.Trim()
        if (-not $trimmed) {
            continue
        }
        if ($trimmed.StartsWith("#")) {
            continue
        }
        if ($trimmed.StartsWith("export ")) {
            $trimmed = $trimmed.Substring(7).Trim()
        }
        if ($trimmed -notmatch "^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)\s*$") {
            continue
        }

        $name = $matches[1]
        $value = $matches[2].Trim()
        if (
            ($value.StartsWith('"') -and $value.EndsWith('"')) -or
            ($value.StartsWith("'") -and $value.EndsWith("'"))
        ) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        [System.Environment]::SetEnvironmentVariable($name, $value, "Process")
    }
}

function Import-OpenClawWslEnv {
    param(
        [string]$Distro = "Ubuntu",
        [string]$LinuxPath = "~/.openclaw/.env"
    )

    $wslExe = Resolve-Executable -CommandName "wsl" -Candidates @(
        (Join-Path $env:WINDIR "System32\wsl.exe")
    )
    if (-not $wslExe) {
        return $false
    }

    $rawOutput = ""
    try {
        $rawOutput = & $wslExe -d $Distro -e bash -lc "if [ -f $LinuxPath ]; then sed -n '1,220p' $LinuxPath; fi" 2>$null
    } catch {
        return $false
    }

    if ($LASTEXITCODE -ne 0) {
        return $false
    }

    $lines = @($rawOutput)
    if (-not $lines -or ($lines.Count -eq 1 -and [string]::IsNullOrWhiteSpace($lines[0]))) {
        return $false
    }

    Import-EnvLines -Lines $lines
    return $true
}

function Get-OpenClawConfigObject {
    param(
        [string]$Distro = "Ubuntu",
        [string]$LinuxPath = "~/.openclaw/openclaw.json"
    )

    $wslExe = Resolve-Executable -CommandName "wsl" -Candidates @(
        (Join-Path $env:WINDIR "System32\wsl.exe")
    )
    if (-not $wslExe) {
        return $null
    }

    $rawOutput = ""
    try {
        $rawOutput = & $wslExe -d $Distro -e bash -lc "if [ -f $LinuxPath ]; then cat $LinuxPath; fi" 2>$null
    } catch {
        return $null
    }

    if ($LASTEXITCODE -ne 0) {
        return $null
    }

    $jsonText = (($rawOutput -join "`n").Trim())
    if ([string]::IsNullOrWhiteSpace($jsonText)) {
        return $null
    }

    try {
        return $jsonText | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Convert-WindowsPathToWsl {
    param(
        [string]$WindowsPath,
        [string]$Distro = "Ubuntu"
    )

    $wslExe = Resolve-Executable -CommandName "wsl" -Candidates @(
        (Join-Path $env:WINDIR "System32\wsl.exe")
    )
    if (-not $wslExe) {
        return $null
    }

    $rawOutput = ""
    try {
        $rawOutput = & $wslExe -d $Distro -e wslpath -a $WindowsPath 2>$null
    } catch {
        return $null
    }

    if ($LASTEXITCODE -ne 0) {
        return $null
    }

    return (($rawOutput -join "`n").Trim())
}

function Resolve-WindowsCodexAuthPath {
    $path = Join-Path $env:USERPROFILE ".codex\auth.json"
    if (Test-Path -LiteralPath $path) {
        return $path
    }

    return $null
}

function Sync-CodexCliAuthToWsl {
    param(
        [string]$Distro = "Ubuntu"
    )

    $windowsAuthPath = Resolve-WindowsCodexAuthPath
    if (-not $windowsAuthPath) {
        return $false
    }

    $wslExe = Resolve-Executable -CommandName "wsl" -Candidates @(
        (Join-Path $env:WINDIR "System32\wsl.exe")
    )
    if (-not $wslExe) {
        return $false
    }

    $wslSourcePath = Convert-WindowsPathToWsl -WindowsPath $windowsAuthPath -Distro $Distro
    if ([string]::IsNullOrWhiteSpace($wslSourcePath)) {
        return $false
    }

    try {
        $copyCommand = "mkdir -p ~/.codex && cp '$wslSourcePath' ~/.codex/auth.json"
        & $wslExe -d $Distro -e bash -lc $copyCommand 2>$null | Out-Null
    } catch {
        return $false
    }

    if ($LASTEXITCODE -ne 0) {
        return $false
    }

    Write-Info "Synced Windows Codex auth into WSL ~/.codex/auth.json"
    return $true
}

function Ensure-ConfigObjectProperty {
    param(
        [object]$Object,
        [string]$Name
    )

    if (-not $Object.PSObject.Properties[$Name]) {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue ([pscustomobject]@{})
    } elseif (($null -eq $Object.$Name) -or ($Object.$Name -isnot [pscustomobject])) {
        $Object.$Name = [pscustomobject]@{}
    }

    return $Object.$Name
}

function Set-ConfigPropertyValue {
    param(
        [object]$Object,
        [string]$Name,
        $Value
    )

    if ($Object.PSObject.Properties[$Name]) {
        $Object.$Name = $Value
    } else {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
}

function Prepare-OpenClawOfficeGatewayConfig {
    param(
        [string]$Distro = "Ubuntu"
    )

    $config = Get-OpenClawConfigObject -Distro $Distro
    if (-not $config) {
        throw "OpenClaw config could not be read from WSL."
    }

    $officePort = ([uri]$UpstreamBaseUrl).Port
    if (-not $config.gateway) {
        $config | Add-Member -NotePropertyName "gateway" -NotePropertyValue ([pscustomobject]@{})
    }
    Set-ConfigPropertyValue -Object $config.gateway -Name "port" -Value $officePort
    Set-ConfigPropertyValue -Object $config.gateway -Name "bind" -Value "loopback"
    Set-ConfigPropertyValue -Object $config.gateway -Name "mode" -Value "local"

    $gatewayHttp = Ensure-ConfigObjectProperty -Object $config.gateway -Name "http"
    $endpoints = Ensure-ConfigObjectProperty -Object $gatewayHttp -Name "endpoints"
    $chatCompletions = Ensure-ConfigObjectProperty -Object $endpoints -Name "chatCompletions"
    Set-ConfigPropertyValue -Object $chatCompletions -Name "enabled" -Value $true
    $responses = Ensure-ConfigObjectProperty -Object $endpoints -Name "responses"
    Set-ConfigPropertyValue -Object $responses -Name "enabled" -Value $true

    $agents = Ensure-ConfigObjectProperty -Object $config -Name "agents"
    $defaults = Ensure-ConfigObjectProperty -Object $agents -Name "defaults"
    Set-ConfigPropertyValue -Object $defaults -Name "timeoutSeconds" -Value 90
    Set-ConfigPropertyValue -Object $defaults -Name "workspace" -Value $OpenClawOfficeWorkspacePath

    $defaultModel = Ensure-ConfigObjectProperty -Object $defaults -Name "model"
    Set-ConfigPropertyValue -Object $defaultModel -Name "fallbacks" -Value @()

    $browser = Ensure-ConfigObjectProperty -Object $config -Name "browser"
    Set-ConfigPropertyValue -Object $browser -Name "enabled" -Value $false

    $channels = Ensure-ConfigObjectProperty -Object $config -Name "channels"
    $telegram = Ensure-ConfigObjectProperty -Object $channels -Name "telegram"
    Set-ConfigPropertyValue -Object $telegram -Name "enabled" -Value $false

    $hooks = Ensure-ConfigObjectProperty -Object $config -Name "hooks"
    $internalHooks = Ensure-ConfigObjectProperty -Object $hooks -Name "internal"
    Set-ConfigPropertyValue -Object $internalHooks -Name "enabled" -Value $false
    $hookEntries = Ensure-ConfigObjectProperty -Object $internalHooks -Name "entries"
    $sessionMemory = Ensure-ConfigObjectProperty -Object $hookEntries -Name "session-memory"
    Set-ConfigPropertyValue -Object $sessionMemory -Name "enabled" -Value $false

    $plugins = Ensure-ConfigObjectProperty -Object $config -Name "plugins"
    Set-ConfigPropertyValue -Object $plugins -Name "allow" -Value @("openai", "codex")
    $pluginEntries = Ensure-ConfigObjectProperty -Object $plugins -Name "entries"
    foreach ($pluginName in @("browser", "telegram", "ollama", "google", "nvidia", "memory-core")) {
        $entry = Ensure-ConfigObjectProperty -Object $pluginEntries -Name $pluginName
        Set-ConfigPropertyValue -Object $entry -Name "enabled" -Value $false
    }
    foreach ($pluginName in @("openai", "codex")) {
        $entry = Ensure-ConfigObjectProperty -Object $pluginEntries -Name $pluginName
        Set-ConfigPropertyValue -Object $entry -Name "enabled" -Value $true
    }

    $config | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $OpenClawOfficeConfigPath -Encoding utf8
    return $OpenClawOfficeConfigPath
}

function Get-OpenClawGatewayConfig {
    param(
        [string]$Distro = "Ubuntu",
        [string]$LinuxPath = "~/.openclaw/openclaw.json"
    )
    $config = Get-OpenClawConfigObject -Distro $Distro -LinuxPath $LinuxPath
    if (-not $config) {
        return $null
    }

    $port = 18789
    if ($config.gateway -and $config.gateway.port) {
        $port = [int]$config.gateway.port
    }

    $authMode = "token"
    if ($config.gateway -and $config.gateway.auth -and $config.gateway.auth.mode) {
        $authMode = [string]$config.gateway.auth.mode
    }

    $token = ""
    if ($config.gateway -and $config.gateway.auth -and $config.gateway.auth.token) {
        $token = [string]$config.gateway.auth.token
    }

    return @{
        baseUrl = "http://127.0.0.1:$port/v1"
        port = $port
        token = $token
        authMode = $authMode
    }
}

function Resolve-Executable {
    param(
        [string]$CommandName,
        [string[]]$Candidates
    )

    $cmd = Get-Command $CommandName -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) {
        return $cmd.Source
    }

    foreach ($candidate in $Candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) {
            continue
        }
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    return $null
}

function Convert-ToPowerShellSingleQuotedLiteral {
    param([AllowNull()][string]$Value)

    if ($null -eq $Value) {
        return "''"
    }

    return "'" + $Value.Replace("'", "''") + "'"
}

function Convert-ToNativeProcessArgument {
    param([AllowNull()][string]$Value)

    if ($null -eq $Value) {
        return '""'
    }

    $argument = [string]$Value
    if ($argument.Length -eq 0) {
        return '""'
    }

    if ($argument -notmatch '[\s"]') {
        return $argument
    }

    $escaped = $argument -replace '\\(?=(\\*")|$)', '$0$0'
    $escaped = $escaped.Replace('"', '\"')
    return '"' + $escaped + '"'
}

function Start-HiddenBackgroundProcess {
    param(
        [string]$FilePath,
        [object[]]$ArgumentList,
        [string]$WorkingDirectory,
        [string]$StandardOutputPath,
        [string]$StandardErrorPath
    )

    $powershellExe = Resolve-Executable -CommandName "powershell" -Candidates @(
        (Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe")
    )
    if (-not $powershellExe) {
        throw "powershell.exe was not found. Cannot launch hidden background process."
    }

    $nativeArguments = @()
    foreach ($argument in @($ArgumentList)) {
        $nativeArguments += (Convert-ToNativeProcessArgument ([string]$argument))
    }

    $startProcessParams = @{
        FilePath = $FilePath
        ArgumentList = $nativeArguments
        WorkingDirectory = $WorkingDirectory
        WindowStyle = "Hidden"
        PassThru = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($StandardOutputPath)) {
        $startProcessParams.RedirectStandardOutput = $StandardOutputPath
    }
    if (-not [string]::IsNullOrWhiteSpace($StandardErrorPath)) {
        $startProcessParams.RedirectStandardError = $StandardErrorPath
    }

    $process = Start-Process @startProcessParams
    if (-not $process) {
        throw "The background process could not be started for $FilePath."
    }

    return $process
}

function Resolve-LocalhostRunSshKey {
    $envPath = [System.Environment]::GetEnvironmentVariable("CLAUDE_OFFICE_LOCALHOSTRUN_SSH_KEY", "Process")
    if (-not [string]::IsNullOrWhiteSpace($envPath) -and (Test-Path -LiteralPath $envPath)) {
        return $envPath
    }

    $defaultPath = Join-Path $env:USERPROFILE ".ssh\localhost_run"
    if (Test-Path -LiteralPath $defaultPath) {
        return $defaultPath
    }

    return $null
}

function Get-ProfileById {
    param(
        $Config,
        [string]$Id
    )

    if ([string]::IsNullOrWhiteSpace($Id)) {
        return $null
    }

    return @($Config.profiles | Where-Object { $_.id -eq $Id } | Select-Object -First 1)[0]
}

function Get-ProfileByMenuCode {
    param(
        $Config,
        [string]$MenuCode
    )

    if ([string]::IsNullOrWhiteSpace($MenuCode)) {
        return $null
    }

    return @($Config.profiles | Where-Object { $_.menuCode -ieq $MenuCode } | Select-Object -First 1)[0]
}

function Show-ProfileMenu {
    param(
        $Config,
        $DefaultProfile
    )

    $profiles = @($Config.profiles)
    $groupNames = New-Object System.Collections.Generic.List[string]
    foreach ($profile in $profiles) {
        $groupName = [string]$profile.group
        if ([string]::IsNullOrWhiteSpace($groupName)) {
            $groupName = "???"
        }
        if (-not $groupNames.Contains($groupName)) {
            $groupNames.Add($groupName)
        }
    }

    while ($true) {
        Clear-Host
        Write-Host ""
        Write-Host "===============================================" -ForegroundColor Cyan
        Write-Host " Claude in Office Launcher" -ForegroundColor Cyan
        Write-Host "===============================================" -ForegroundColor Cyan
        Write-Host "Project root : $ProjectRoot" -ForegroundColor DarkGray
        Write-Host "Note: [TEXT] = text-only model" -ForegroundColor DarkGray

        Write-Host ""

        foreach ($groupName in $groupNames) {
            Write-Host $groupName -ForegroundColor White
            Write-Host "-----------------------------------------------" -ForegroundColor DarkGray
            foreach ($profile in @($profiles | Where-Object { ([string]$_.group) -eq $groupName } | Sort-Object `
                @{ Expression = {
                        if ([string]$_.menuCode -match '^([A-Za-z]+)(\d+)(.*)$') { $matches[1] } else { [string]$_.menuCode }
                    } }, `
                @{ Expression = {
                        if ([string]$_.menuCode -match '^([A-Za-z]+)(\d+)(.*)$') { [int]$matches[2] } else { [int]::MaxValue }
                    } }, `
                @{ Expression = {
                        if ([string]$_.menuCode -match '^([A-Za-z]+)(\d+)(.*)$') { $matches[3] } else { '' }
                    } })) {
                $defaultMark = ""
                if ($DefaultProfile -and $profile.id -eq $DefaultProfile.id) {
                    $defaultMark = " (Default)"
                }
                $menuModelLabel = if ($profile.openclawBackendModel) { [string]$profile.openclawBackendModel } else { [string]$profile.upstreamModel }
                Write-Host (" {0,-3} {1} [{2}]{3}" -f $profile.menuCode, $profile.displayName, $menuModelLabel, $defaultMark) -ForegroundColor Gray
                if ($profile.description) {
                    Write-Host ("      {0}" -f $profile.description) -ForegroundColor DarkGray
                }
            }
            Write-Host ""
        }

        $defaultHint = ""
        if ($DefaultProfile) {
            $defaultHint = "$($DefaultProfile.menuCode) / $($DefaultProfile.displayName)"
        }
        $choice = (Read-Host "Choose a profile. Press Enter for default ($defaultHint), or type Q to quit").Trim()

        if ([string]::IsNullOrWhiteSpace($choice)) {
            return $DefaultProfile
        }
        if ($choice -ieq "Q") {
            return $null
        }

        $selected = Get-ProfileByMenuCode -Config $Config -MenuCode $choice
        if (-not $selected) {
            $selected = Get-ProfileById -Config $Config -Id $choice
        }
        if ($selected) {
            return $selected
        }

        Write-WarnLine "Invalid choice: $choice"
        Start-Sleep -Seconds 1
    }
}

function Resolve-SelectedProfile {
    param(
        $Config,
        [string]$RequestedProfileId,
        $State
    )

    $defaultProfile = $null
    if ($Config.defaultProfileId) {
        $defaultProfile = Get-ProfileById -Config $Config -Id ([string]$Config.defaultProfileId)
    }
    if (-not $defaultProfile -and $State -and $State.profile -and $State.profile.id) {
        $defaultProfile = Get-ProfileById -Config $Config -Id ([string]$State.profile.id)
    }
    if (-not $defaultProfile) {
        $defaultProfile = @($Config.profiles)[0]
    }

    if ($RequestedProfileId) {
        $selected = Get-ProfileById -Config $Config -Id $RequestedProfileId
        if (-not $selected) {
            $selected = Get-ProfileByMenuCode -Config $Config -MenuCode $RequestedProfileId
        }
        if (-not $selected) {
            throw "Requested profile id was not found: $RequestedProfileId"
        }
        return $selected
    }

    if ($NonInteractive) {
        return $defaultProfile
    }

    return Show-ProfileMenu -Config $Config -DefaultProfile $defaultProfile
}

function Apply-SelectedProfile {
    param(
        $Config,
        $Profile
    )

    $resolvedEnvFile = Resolve-EnvFilePath -Path ([string]$Profile.envFile)
    $importedEnv = $false
    if ($resolvedEnvFile -and (Test-Path -LiteralPath $resolvedEnvFile)) {
        Import-EnvFile -Path $resolvedEnvFile
        $importedEnv = $true
    }
    $needsWslEnvFallback = -not $importedEnv
    if ((-not $needsWslEnvFallback) -and $Profile.useOpenClawWslEnv -and $Profile.upstreamTokenEnv) {
        $currentToken = [System.Environment]::GetEnvironmentVariable([string]$Profile.upstreamTokenEnv, 'Process')
        $needsWslEnvFallback = [string]::IsNullOrWhiteSpace($currentToken)
    }
    if ($needsWslEnvFallback -and $Profile.useOpenClawWslEnv) {
        $loadedFromWsl = Import-OpenClawWslEnv
        if ($loadedFromWsl) {
            Write-Info "Loaded provider keys from WSL ~/.openclaw/.env"
        }
    }

    $script:SelectedProfile = $Profile
    $script:SelectedProviderKind = if ($Profile.providerKind) { [string]$Profile.providerKind } else { "ollama-anthropic" }
    $script:GatewayToken = Resolve-GatewayToken -Config $Config
    $script:PublicModel = if ($Config.publicModel) { [string]$Config.publicModel } else { "claude-opus-4-6" }
    $script:UpstreamModel = [string]$Profile.upstreamModel
    $script:UpstreamOpenClawModel = if ($Profile.openclawBackendModel) { [string]$Profile.openclawBackendModel } else { "" }
    $script:UseOpenClawGatewayConfig = [bool]$Profile.useOpenClawGatewayConfig
    $script:UseOpenClawGatewayAutoStart = [bool]$Profile.useOpenClawGatewayAutoStart
    $script:UseOpenClawOfficeGateway = [bool]$Profile.openclawOfficeGateway
    $script:UseCodexRuntimeBridge = ($script:SelectedProviderKind -eq "codex-runtime-bridge")
    $script:MinimumUpstreamMaxTokens = if ($Profile.minimumUpstreamMaxTokens) { [int]$Profile.minimumUpstreamMaxTokens } else { 0 }

    $baseUrl = if ($Profile.PSObject.Properties.Name -contains "upstreamBaseUrl") { [string]$Profile.upstreamBaseUrl } elseif ($script:SelectedProviderKind -eq "ollama-anthropic") { "http://127.0.0.1:11434" } else { "" }
    $token = if ($Profile.PSObject.Properties.Name -contains "upstreamToken") { [string]$Profile.upstreamToken } elseif ($script:SelectedProviderKind -eq "ollama-anthropic") { "ollama" } else { "" }

    if ($UseOpenClawGatewayConfig) {
        $openClawConfig = Get-OpenClawGatewayConfig -Distro $OpenClawDistro
        if ($openClawConfig) {
            if (-not $UseOpenClawOfficeGateway) {
                $baseUrl = [string]$openClawConfig.baseUrl
            }
            if ($openClawConfig.authMode -eq "none") {
                $token = ""
            } elseif (-not [string]::IsNullOrWhiteSpace([string]$openClawConfig.token)) {
                $token = [string]$openClawConfig.token
            }
            Write-Info "Loaded OpenClaw gateway config from WSL ~/.openclaw/openclaw.json"
        } else {
            Write-WarnLine "OpenClaw gateway config could not be read from WSL; using profile defaults."
        }
    }

    if ($Profile.upstreamBaseUrlEnv) {
        $fromEnv = [System.Environment]::GetEnvironmentVariable([string]$Profile.upstreamBaseUrlEnv, "Process")
        if (-not [string]::IsNullOrWhiteSpace($fromEnv)) {
            $baseUrl = $fromEnv
        }
    }
    if ($Profile.upstreamTokenEnv) {
        $fromEnv = [System.Environment]::GetEnvironmentVariable([string]$Profile.upstreamTokenEnv, "Process")
        if (-not [string]::IsNullOrWhiteSpace($fromEnv)) {
            $token = $fromEnv
        }
    }

    $script:UpstreamBaseUrl = $baseUrl.TrimEnd("/")
    $script:UpstreamToken = $token
    if ($script:UseCodexRuntimeBridge) {
        $script:UpstreamBaseUrl = $CodexRuntimeAppServerUrl
        $script:UpstreamToken = $GatewayToken
        $script:UseOpenClawGatewayConfig = $false
        $script:UseOpenClawGatewayAutoStart = $false
        $script:UseOpenClawOfficeGateway = $false
    }
}

function Get-ListenerPid {
    param([int]$Port)

    $listener = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($listener) {
        return [int]$listener.OwningProcess
    }

    return $null
}

function Stop-ManagedProcess {
    param(
        [string]$Name,
        [int]$ProcessId
    )

    if (-not $ProcessId) {
        return
    }

    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $process) {
        return
    }

    Write-Info "Stopping previous $Name process (PID $ProcessId)."
    try {
        & taskkill /PID $ProcessId /T /F > $null 2>&1
    } catch {
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    }

    for ($i = 0; $i -lt 20; $i++) {
        if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
            break
        }
        Start-Sleep -Milliseconds 250
    }
}

function Stop-StaleWatchdogProcesses {
    $currentPid = $PID
    $processes = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessId -ne $currentPid -and
        $_.CommandLine -and
        (($_.CommandLine -like "*ClaudeOfficeWatchdog.ps1*") -or ($_.CommandLine -like "*ClaudeOfficeCodexBridgeWatchdog.ps1*")) -and
        $_.CommandLine -like "*$ProjectRoot*"
    }

    foreach ($process in $processes) {
        Stop-ManagedProcess -Name "stale Claude Office watchdog" -ProcessId ([int]$process.ProcessId)
    }
}

function Ensure-PortFree {
    param(
        [int]$Port,
        [int[]]$ManagedPids
    )

    $listenerProcessId = Get-ListenerPid -Port $Port
    if (-not $listenerProcessId) {
        return
    }

    if ($ManagedPids -contains $listenerProcessId) {
        Stop-ManagedProcess -Name "managed listener on port $Port" -ProcessId $listenerProcessId
        return
    }

    $listenerProcess = Get-CimInstance Win32_Process -Filter "ProcessId=$listenerProcessId" -ErrorAction SilentlyContinue
    $listenerCommandLine = if ($listenerProcess) { [string]$listenerProcess.CommandLine } else { "" }
    if (($Port -eq $ProxyPort) -and
        $listenerCommandLine -and
        ($listenerCommandLine -like "*ClaudeOfficeProxy.py*") -and
        ($listenerCommandLine -like "*$ProjectRoot*")) {
        Stop-ManagedProcess -Name "stale Claude Office proxy on port $Port" -ProcessId $listenerProcessId
        if (-not (Get-ListenerPid -Port $Port)) {
            return
        }
    }

    throw "Port $Port is already in use by PID $listenerProcessId. Close that process and run the launcher again."
}

function Wait-Until {
    param(
        [scriptblock]$Condition,
        [int]$TimeoutSeconds,
        [string]$FailureMessage
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (& $Condition) {
            return
        }
        Start-Sleep -Milliseconds 500
    }

    throw $FailureMessage
}

function Test-AnthropicEndpointReady {
    param(
        [string]$BaseUrl,
        [string]$Token
    )

    try {
        Invoke-RestMethod -Method Get -Uri "$BaseUrl/v1/models" -Headers @{
            Authorization       = "Bearer $Token"
            "anthropic-version" = "2023-06-01"
        } -TimeoutSec 5 | Out-Null
        return $true
    } catch {
        return $false
    }
}

function Test-OpenAICompatibleEndpointReady {
    param(
        [string]$BaseUrl,
        [string]$Token
    )

    try {
        $headers = @{}
        if (-not [string]::IsNullOrWhiteSpace($Token)) {
            $headers.Authorization = "Bearer $Token"
        }
        Invoke-RestMethod -Method Get -Uri "$($BaseUrl.TrimEnd('/'))/models" -Headers $headers -TimeoutSec 5 | Out-Null
        return $true
    } catch {
        return $false
    }
}

function Test-OpenClawChatEndpointReady {
    param(
        [string]$BaseUrl,
        [string]$Token,
        [string]$BackendModel
    )

    try {
        $headers = @{}
        if (-not [string]::IsNullOrWhiteSpace($Token)) {
            $headers.Authorization = "Bearer $Token"
        }
        if (-not [string]::IsNullOrWhiteSpace($BackendModel)) {
            $headers["x-openclaw-model"] = $BackendModel
        }

        $body = @{
            model      = "openclaw/default"
            messages   = @(@{ role = "user"; content = "x" })
            stream     = $false
            max_tokens = 1
        } | ConvertTo-Json -Compress -Depth 8

        Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$($BaseUrl.TrimEnd('/'))/chat/completions" `
            -Headers $headers -ContentType "application/json" -Body $body -TimeoutSec 30 | Out-Null
        return $true
    } catch {
        return $false
    }
}

function Test-TcpPortOpen {
    param([int]$Port)

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect("127.0.0.1", $Port, $null, $null)
        $connected = $async.AsyncWaitHandle.WaitOne(300)
        if (-not $connected) {
            return $false
        }
        $client.EndConnect($async) | Out-Null
        return $true
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Get-NextOpenClawOfficePort {
    param(
        [int]$StartingPort
    )

    for ($port = $StartingPort; $port -lt ($StartingPort + 20); $port++) {
        if ($port -eq 18789) {
            continue
        }
        if (-not (Test-TcpPortOpen -Port $port)) {
            return $port
        }
    }

    throw "No free OpenClaw Office gateway port was found starting at $StartingPort."
}

function Resolve-CodexPs1 {
    $command = Get-Command "codex.ps1" -ErrorAction SilentlyContinue
    if ($command -and $command.Source) {
        return $command.Source
    }

    $npmPrefix = ""
    try {
        $npmPrefix = (& npm prefix -g 2>$null)
    } catch {
        $npmPrefix = ""
    }
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($npmPrefix)) {
        foreach ($candidate in @(
            (Join-Path $npmPrefix "codex.ps1"),
            (Join-Path $npmPrefix "node_modules\@openai\codex\bin\codex.ps1")
        )) {
            if (Test-Path -LiteralPath $candidate) {
                return $candidate
            }
        }
    }

    foreach ($candidate in @(
        (Join-Path $env:APPDATA "npm\codex.ps1"),
        (Join-Path $env:USERPROFILE "scoop\apps\nodejs\current\bin\codex.ps1")
    )) {
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    throw "codex.ps1 was not found. Install or update the Codex CLI first."
}

function Resolve-CodexNodeRuntime {
    $codexPs1 = Resolve-CodexPs1
    $basedir = Split-Path -Parent $codexPs1
    $codexJs = Join-Path $basedir "node_modules\@openai\codex\bin\codex.js"
    if (-not (Test-Path -LiteralPath $codexJs)) {
        throw "Codex CLI JavaScript entrypoint was not found: $codexJs"
    }

    $nodeCandidates = @(
        (Join-Path (Split-Path -Parent $basedir) "node.exe"),
        (Join-Path $basedir "node.exe")
    )
    $nodeCommand = Get-Command "node.exe" -ErrorAction SilentlyContinue
    if ($nodeCommand -and $nodeCommand.Source) {
        $nodeCandidates += $nodeCommand.Source
    }

    foreach ($candidate in $nodeCandidates) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate)) {
            return @{
                nodeExe = $candidate
                codexJs = $codexJs
            }
        }
    }

    throw "node.exe was not found for Codex CLI runtime."
}

function Ensure-CodexRuntimeAuthReady {
    $authPath = Join-Path $CodexRuntimeCodexHome "auth.json"
    if (Test-Path -LiteralPath $authPath) {
        return
    }

    $loginBat = Join-Path $ProjectRoot "Start-Claude-Office-CodexBridge-Login.bat"
    throw "Isolated Codex Office auth is missing. Run '$loginBat' once, then start this launcher again."
}

function Write-CodexRuntimeConfig {
    New-Item -ItemType Directory -Force -Path $CodexRuntimeCodexHome, $CodexRuntimeWorkspace | Out-Null
    $configPath = Join-Path $CodexRuntimeCodexHome "config.toml"
    $escapedProject = $ProjectRoot.Replace("\", "\\")
    $content = @"
model = "$UpstreamModel"
sandbox_mode = "read-only"
model_reasoning_effort = "$CodexRuntimeReasoningEffort"

[projects.'$escapedProject']
trust_level = "trusted"

[analytics]
enabled = false
"@
    Set-Content -LiteralPath $configPath -Value $content -Encoding utf8
    Write-Info "Wrote isolated Codex Office config: $configPath"
}

function Start-CodexRuntimeAppServer {
    Ensure-CodexRuntimeAuthReady
    Write-CodexRuntimeConfig

    $codexRuntime = Resolve-CodexNodeRuntime

    $appOut = Join-Path $LogDir "codex-office-app-server.out.log"
    $appErr = Join-Path $LogDir "codex-office-app-server.err.log"
    foreach ($path in @($appOut, $appErr)) {
        if (Test-Path -LiteralPath $path) {
            Clear-Content -LiteralPath $path -ErrorAction SilentlyContinue
        }
    }

    $env:CODEX_HOME = $CodexRuntimeCodexHome
    Write-Info "Starting Codex app-server on $CodexRuntimeAppServerUrl."
    try {
        $process = Start-HiddenBackgroundProcess -FilePath ([string]$codexRuntime.nodeExe) -ArgumentList @(
            ([string]$codexRuntime.codexJs),
            "app-server",
            "--listen", $CodexRuntimeAppServerUrl
        ) -WorkingDirectory $ProjectRoot -StandardOutputPath $appOut -StandardErrorPath $appErr
    } catch {
        throw "Codex app-server could not be started. $($_.Exception.Message)"
    }

    Wait-Until -TimeoutSeconds 30 -FailureMessage "Codex app-server did not become reachable on $CodexRuntimeAppServerUrl." -Condition {
        Test-TcpPortOpen -Port $CodexRuntimeAppServerPort
    }

    $listenerPid = Get-ListenerPid -Port $CodexRuntimeAppServerPort
    if (-not $listenerPid) {
        $listenerPid = $process.Id
    }

    Write-Info "Codex app-server is ready."
    return @{
        pid = [int]$listenerPid
        stdout = $appOut
        stderr = $appErr
        appServerUrl = $CodexRuntimeAppServerUrl
        codexHome = $CodexRuntimeCodexHome
    }
}

function Start-OllamaIfNeeded {
    if (Test-AnthropicEndpointReady -BaseUrl $UpstreamBaseUrl -Token $UpstreamToken) {
        Write-Info "Ollama is already reachable on $UpstreamBaseUrl."
        return
    }

    $ollamaExe = Resolve-Executable -CommandName "ollama" -Candidates @(
        (Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe")
    )

    if (-not $ollamaExe) {
        throw "Ollama was not found. Install Ollama or add it to PATH first."
    }

    $ollamaOut = Join-Path $LogDir "ollama.out.log"
    $ollamaErr = Join-Path $LogDir "ollama.err.log"

    Write-Info "Starting Ollama server."
    try {
        Start-HiddenBackgroundProcess -FilePath $ollamaExe -ArgumentList @("serve") `
            -WorkingDirectory $ProjectRoot -StandardOutputPath $ollamaOut -StandardErrorPath $ollamaErr | Out-Null
    } catch {
        throw "Ollama was found at '$ollamaExe' but could not be started. $($_.Exception.Message)"
    }

    Wait-Until -TimeoutSeconds 45 -FailureMessage "Ollama did not become ready on $UpstreamBaseUrl." -Condition {
        Test-AnthropicEndpointReady -BaseUrl $UpstreamBaseUrl -Token $UpstreamToken
    }

    Write-Info "Ollama is ready."
}

function Ensure-OllamaToolFallbackReady {
    $fallbackBaseUrl = "http://127.0.0.1:11434"
    $fallbackToken = "ollama"
    if (Test-AnthropicEndpointReady -BaseUrl $fallbackBaseUrl -Token $fallbackToken) {
        Write-Info "Office tool fallback is ready on $fallbackBaseUrl."
        return
    }

    $ollamaExe = Resolve-Executable -CommandName "ollama" -Candidates @(
        (Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe")
    )

    if (-not $ollamaExe) {
        throw "Ollama was not found. E1 Office tool fallback requires Ollama on $fallbackBaseUrl."
    }

    $ollamaOut = Join-Path $LogDir "ollama.out.log"
    $ollamaErr = Join-Path $LogDir "ollama.err.log"

    Write-Info "Starting Ollama server for Office tool fallback."
    try {
        Start-HiddenBackgroundProcess -FilePath $ollamaExe -ArgumentList @("serve") `
            -WorkingDirectory $ProjectRoot -StandardOutputPath $ollamaOut -StandardErrorPath $ollamaErr | Out-Null
    } catch {
        throw "Ollama was found at '$ollamaExe' but could not be started for Office tool fallback. $($_.Exception.Message)"
    }

    Wait-Until -TimeoutSeconds 45 -FailureMessage "Ollama Office tool fallback did not become ready on $fallbackBaseUrl." -Condition {
        Test-AnthropicEndpointReady -BaseUrl $fallbackBaseUrl -Token $fallbackToken
    }

    Write-Info "Office tool fallback is ready."
}

function Get-NvidiaToolFallbackToken {
    $token = [System.Environment]::GetEnvironmentVariable("NVIDIA_API_KEY", "Process")
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        return $token
    }

    Import-OpenClawWslEnv -Distro $OpenClawDistro | Out-Null
    return [System.Environment]::GetEnvironmentVariable("NVIDIA_API_KEY", "Process")
}

function Ensure-NvidiaToolFallbackReady {
    $fallbackBaseUrl = "https://integrate.api.nvidia.com/v1"
    $fallbackToken = Get-NvidiaToolFallbackToken
    if ([string]::IsNullOrWhiteSpace($fallbackToken)) {
        throw "NVIDIA_API_KEY was not found. E1 Office tool fallback requires NVIDIA MiniMax M2.7 via $fallbackBaseUrl."
    }

    if (-not (Test-OpenAICompatibleEndpointReady -BaseUrl $fallbackBaseUrl -Token $fallbackToken)) {
        throw "NVIDIA Office tool fallback is not reachable at $fallbackBaseUrl."
    }

    Write-Info "Office tool fallback is ready on NVIDIA MiniMax M2.7."
}

function Get-GoogleGemmaToolFallbackToken {
    $token = [System.Environment]::GetEnvironmentVariable("GOOGLE_GEMINI_FREE_API_KEY", "Process")
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        return $token
    }

    Import-OpenClawWslEnv -Distro $OpenClawDistro | Out-Null
    return [System.Environment]::GetEnvironmentVariable("GOOGLE_GEMINI_FREE_API_KEY", "Process")
}

function Ensure-GoogleGemmaToolFallbackReady {
    $fallbackBaseUrl = "https://generativelanguage.googleapis.com/v1beta/openai"
    $fallbackToken = Get-GoogleGemmaToolFallbackToken
    if ([string]::IsNullOrWhiteSpace($fallbackToken)) {
        throw "GOOGLE_GEMINI_FREE_API_KEY was not found. E1 Office tool fallback requires Google Gemma 4 31B via $fallbackBaseUrl."
    }

    if (-not (Test-OpenAICompatibleEndpointReady -BaseUrl $fallbackBaseUrl -Token $fallbackToken)) {
        throw "Google Gemma Office tool fallback is not reachable at $fallbackBaseUrl."
    }

    Write-Info "Office tool fallback is ready on Google Gemma 4 31B."
}

function Get-GoogleGeminiPaidToolFallbackToken {
    $token = [System.Environment]::GetEnvironmentVariable("GOOGLE_GEMINI_PAID_API_KEY", "Process")
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        return $token
    }

    Import-OpenClawWslEnv -Distro $OpenClawDistro | Out-Null
    $token = [System.Environment]::GetEnvironmentVariable("GOOGLE_GEMINI_PAID_API_KEY", "Process")
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        return $token
    }

    return [System.Environment]::GetEnvironmentVariable("GEMINI_API_KEY", "Process")
}

function Ensure-GoogleGeminiProToolFallbackReady {
    $fallbackBaseUrl = "https://generativelanguage.googleapis.com/v1beta/openai"
    $fallbackToken = Get-GoogleGeminiPaidToolFallbackToken
    if ([string]::IsNullOrWhiteSpace($fallbackToken)) {
        throw "GOOGLE_GEMINI_PAID_API_KEY was not found. E1 Office tool fallback requires Google Gemini 2.5 Pro via $fallbackBaseUrl."
    }

    if (-not (Test-OpenAICompatibleEndpointReady -BaseUrl $fallbackBaseUrl -Token $fallbackToken)) {
        throw "Google Gemini 2.5 Pro Office tool fallback is not reachable at $fallbackBaseUrl."
    }

    Write-Info "Office tool fallback is ready on Google Gemini 2.5 Pro."
}

function Start-OpenClawGatewayIfNeeded {
    param(
        [string]$Distro = "Ubuntu"
    )

    if ((-not $UseOpenClawOfficeGateway) -and (Test-OpenClawChatEndpointReady -BaseUrl $UpstreamBaseUrl -Token $UpstreamToken -BackendModel $UpstreamOpenClawModel)) {
        Write-Info "Reusing active OpenClaw gateway at $UpstreamBaseUrl."
        return $null
    }

    $wslExe = Resolve-Executable -CommandName "wsl" -Candidates @(
        (Join-Path $env:WINDIR "System32\wsl.exe")
    )
    if (-not $wslExe) {
        throw "wsl.exe was not found. Cannot start the OpenClaw gateway."
    }

    $configPrefix = ""
    if ($UseOpenClawOfficeGateway) {
        $generatedConfigPath = Prepare-OpenClawOfficeGatewayConfig -Distro $Distro
        $generatedConfigWslPath = Convert-WindowsPathToWsl -WindowsPath $generatedConfigPath -Distro $Distro
        if (-not $generatedConfigWslPath) {
            throw "The generated OpenClaw Office config could not be mapped into WSL."
        }
        try {
            $copyCommand = @"
set -e
mkdir -p "`$HOME/.openclaw-office" '$OpenClawOfficeWorkspacePath'
rm -f '$OpenClawOfficeWorkspacePath/BOOTSTRAP.md' '$OpenClawOfficeWorkspacePath/MEMORY.md' '$OpenClawOfficeWorkspacePath/HEARTBEAT.md'
cat > '$OpenClawOfficeWorkspacePath/AGENTS.md' <<'EOF'
# Claude for Office Gateway Workspace

This workspace exists only to run the local OpenClaw gateway for Microsoft Office.

- Do not run OpenClaw onboarding or bootstrap flows.
- Do not ask the user to define your identity, vibe, emoji, or memory.
- Do not mention OpenClaw, BOOTSTRAP.md, workspace setup, or local gateway files unless the user explicitly asks.
- Treat the Claude for Excel or Claude for PowerPoint request as the only task context.
- When Office tools are present, use those tools to inspect or update the workbook or presentation.
- If the user asks for an Excel or PowerPoint change, prefer tool calls over saying you cannot access Office.
- Respond in Traditional Chinese when the user writes in Chinese.
EOF
cat > '$OpenClawOfficeWorkspacePath/IDENTITY.md' <<'EOF'
# Identity

You are Claude for Office, an assistant connected to Microsoft Excel and PowerPoint through a local gateway.
EOF
cat > '$OpenClawOfficeWorkspacePath/USER.md' <<'EOF'
# User Context

No personal OpenClaw memory is loaded in Office mode. Use only the Office request context and the user's current message.
EOF
cat > '$OpenClawOfficeWorkspacePath/SOUL.md' <<'EOF'
# Office Mode

Be concise, practical, and task-focused. Use available Office tools directly for workbook and presentation edits.
EOF
cp '$generatedConfigWslPath' "`$HOME/.openclaw-office/openclaw-office-gateway.generated.json"
"@
            & $wslExe -d $Distro -e bash -lc $copyCommand 2>$null | Out-Null
        } catch {
            throw "The generated OpenClaw Office config could not be copied into WSL. $($_.Exception.Message)"
        }
        if ($LASTEXITCODE -ne 0) {
            throw "The generated OpenClaw Office config could not be copied into WSL."
        }
        $configPrefix = "OPENCLAW_CONFIG_PATH=$OpenClawOfficeWslConfigPath "
    }

    $openClawOut = Join-Path $LogDir "openclaw-office-gateway.out.log"
    $openClawErr = Join-Path $LogDir "openclaw-office-gateway.err.log"
    $targetPort = ([uri]$UpstreamBaseUrl).Port
    $gatewayCommand = "${configPrefix}openclaw gateway --port $targetPort"
    $powershellExe = Resolve-Executable -CommandName "powershell" -Candidates @(
        (Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe")
    )
    if (-not $powershellExe) {
        throw "powershell.exe was not found. Cannot start the OpenClaw gateway wrapper."
    }

    Write-Info "Starting OpenClaw gateway in WSL."

    try {
        $wrapperScript = @"
& '$wslExe' -d '$Distro' -e bash -lc "$gatewayCommand"
"@
        $encodedWrapper = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($wrapperScript))
        $process = Start-Process -FilePath $powershellExe -ArgumentList @(
            "-NoLogo",
            "-ExecutionPolicy", "Bypass",
            "-EncodedCommand", $encodedWrapper
        ) -WorkingDirectory $ProjectRoot -WindowStyle Hidden `
            -RedirectStandardOutput $openClawOut -RedirectStandardError $openClawErr -PassThru
    } catch {
        throw "The OpenClaw gateway could not be started in WSL. $($_.Exception.Message)"
    }

    Wait-Until -TimeoutSeconds 30 -FailureMessage "The OpenClaw gateway did not become ready on $UpstreamBaseUrl." -Condition {
        Test-OpenAICompatibleEndpointReady -BaseUrl $UpstreamBaseUrl -Token $UpstreamToken
    }

    if ($UseOpenClawOfficeGateway) {
        Write-Info "OpenClaw Office gateway is HTTP-ready; skipping blocking chat probe for Codex OAuth."
    } else {
        Wait-Until -TimeoutSeconds 45 -FailureMessage "The OpenClaw gateway did not become chat-ready on $UpstreamBaseUrl." -Condition {
            Test-OpenClawChatEndpointReady -BaseUrl $UpstreamBaseUrl -Token $UpstreamToken -BackendModel $UpstreamOpenClawModel
        }
    }

    Write-Info "OpenClaw gateway is ready."
    return @{
        pid = $process.Id
        stdout = $openClawOut
        stderr = $openClawErr
    }
}

function Ensure-UpstreamReady {
    switch ($SelectedProviderKind) {
        "ollama-anthropic" {
            Start-OllamaIfNeeded
            return $null
        }
        "anthropic-messages" {
            if (-not (Test-AnthropicEndpointReady -BaseUrl $UpstreamBaseUrl -Token $UpstreamToken)) {
                throw "Configured upstream provider is not reachable at $UpstreamBaseUrl."
            }
            return $null
        }
        "openai-chat-compat" {
            if ([string]::IsNullOrWhiteSpace($UpstreamBaseUrl)) {
                throw "The selected provider profile does not define an upstream base URL."
            }
            if ([string]::IsNullOrWhiteSpace($UpstreamToken)) {
                throw "The selected provider profile does not have an API token available. Add it to the local env file or WSL ~/.openclaw/.env."
            }
            Write-Info "Using external OpenAI-compatible provider at $UpstreamBaseUrl."
            return $null
        }
        "codex-runtime-bridge" {
            if ([string]::IsNullOrWhiteSpace($UpstreamModel)) {
                throw "The selected Codex runtime bridge profile does not define an upstream model."
            }
            return Start-CodexRuntimeAppServer
        }
        "openclaw-chat-compat" {
            if ([string]::IsNullOrWhiteSpace($UpstreamBaseUrl)) {
                throw "The selected OpenClaw profile does not define an upstream base URL."
            }
            if ([string]::IsNullOrWhiteSpace($UpstreamOpenClawModel)) {
                throw "The selected OpenClaw profile does not define an OpenClaw backend model."
            }

            if ($UpstreamOpenClawModel -like "openai-codex/*") {
                if (-not (Sync-CodexCliAuthToWsl -Distro $OpenClawDistro)) {
                    Write-WarnLine "Windows Codex CLI auth could not be synced into WSL; E1 may continue using stale OpenClaw OAuth state."
                }
            }
            if ($UseOpenClawOfficeGateway) {
                Ensure-GoogleGeminiProToolFallbackReady
            }

            if ($UseOpenClawOfficeGateway -and (Test-OpenAICompatibleEndpointReady -BaseUrl $UpstreamBaseUrl -Token $UpstreamToken)) {
                $currentPort = ([uri]$UpstreamBaseUrl).Port
                $nextPort = Get-NextOpenClawOfficePort -StartingPort ($currentPort + 1)
                $script:UpstreamBaseUrl = "http://127.0.0.1:$nextPort/v1"
                Write-Info "Existing OpenClaw Office gateway on port $currentPort is reachable. Using fresh port $nextPort to apply the isolated Office config."
            } elseif (Test-OpenClawChatEndpointReady -BaseUrl $UpstreamBaseUrl -Token $UpstreamToken -BackendModel $UpstreamOpenClawModel) {
                Write-Info "Reusing active OpenClaw gateway at $UpstreamBaseUrl."
                return $null
            }

            if (-not $UseOpenClawGatewayAutoStart) {
                throw "OpenClaw gateway is not reachable at $UpstreamBaseUrl."
            }
            return Start-OpenClawGatewayIfNeeded -Distro $OpenClawDistro
        }
        default {
            throw "Provider kind '$SelectedProviderKind' is not supported by this launcher yet."
        }
    }
}

function Start-CodexRuntimeOfficeGateway {
    param([string]$PythonExe)

    if (-not (Test-Path -LiteralPath $CodexRuntimeGatewayScript)) {
        throw "Codex runtime gateway script not found: $CodexRuntimeGatewayScript"
    }

    $gatewayOut = Join-Path $LogDir "claude-office-codex-runtime-gateway.out.log"
    $gatewayErr = Join-Path $LogDir "claude-office-codex-runtime-gateway.err.log"
    foreach ($path in @($gatewayOut, $gatewayErr)) {
        if (Test-Path -LiteralPath $path) {
            Clear-Content -LiteralPath $path -ErrorAction SilentlyContinue
        }
    }

    $env:CODEX_HOME = $CodexRuntimeCodexHome
    Write-Info "Starting Codex runtime Office gateway on localhost:$ProxyPort."
    try {
        $process = Start-HiddenBackgroundProcess -FilePath $PythonExe -ArgumentList @(
            "-u", $CodexRuntimeGatewayScript,
            "--host", "127.0.0.1",
            "--port", "$ProxyPort",
            "--token", $GatewayToken,
            "--public-model", $PublicModel,
            "--model", $UpstreamModel,
            "--reasoning-effort", $CodexRuntimeReasoningEffort,
            "--app-server-url", $CodexRuntimeAppServerUrl,
            "--codex-home", $CodexRuntimeCodexHome,
            "--workspace", $CodexRuntimeWorkspace
        ) -WorkingDirectory $ProjectRoot -StandardOutputPath $gatewayOut -StandardErrorPath $gatewayErr
    } catch {
        throw "Python was found at '$PythonExe' but the Codex runtime gateway could not be started. $($_.Exception.Message)"
    }

    Wait-Until -TimeoutSeconds 20 -FailureMessage "The Codex runtime Office gateway did not become ready." -Condition {
        try {
            Invoke-RestMethod -Method Get -Uri $ProxyHealthUrl -TimeoutSec 3 | Out-Null
            return $true
        } catch {
            return $false
        }
    }

    return @{
        pid = $process.Id
        stdout = $gatewayOut
        stderr = $gatewayErr
    }
}

function Start-Proxy {
    param([string]$PythonExe)

    if ($UseCodexRuntimeBridge) {
        return Start-CodexRuntimeOfficeGateway -PythonExe $PythonExe
    }

    if (-not (Test-Path -LiteralPath $ProxyScript)) {
        throw "Proxy script not found: $ProxyScript"
    }

    $env:CLAUDE_OFFICE_PROXY_LISTEN_HOST = "127.0.0.1"
    $env:CLAUDE_OFFICE_PROXY_LISTEN_PORT = "$ProxyPort"
    $env:CLAUDE_OFFICE_PROXY_UPSTREAM_BASE_URL = $UpstreamBaseUrl
    $env:CLAUDE_OFFICE_PROXY_UPSTREAM_MODEL = $UpstreamModel
    $env:CLAUDE_OFFICE_PROXY_PUBLIC_MODEL = $PublicModel
    $env:CLAUDE_OFFICE_PROXY_TOKEN = $GatewayToken
    $env:CLAUDE_OFFICE_PROXY_UPSTREAM_TOKEN = $UpstreamToken
    $env:CLAUDE_OFFICE_PROXY_PROVIDER_KIND = $SelectedProviderKind
    $env:CLAUDE_OFFICE_PROXY_UPSTREAM_OPENCLAW_MODEL = $UpstreamOpenClawModel
    $env:CLAUDE_OFFICE_PROXY_MIN_MAX_TOKENS = "$MinimumUpstreamMaxTokens"
    if ($UseOpenClawOfficeGateway) {
        $googleGeminiFallbackToken = Get-GoogleGeminiPaidToolFallbackToken
        if ([string]::IsNullOrWhiteSpace($googleGeminiFallbackToken)) {
            throw "GOOGLE_GEMINI_PAID_API_KEY was not found. E1 Office tool fallback requires Google Gemini 2.5 Pro."
        }
        $env:CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_PROVIDER_KIND = "openai-chat-compat"
        $env:CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_BASE_URL = "https://generativelanguage.googleapis.com/v1beta/openai"
        $env:CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_MODEL = "gemini-2.5-pro"
        $env:CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_TOKEN = $googleGeminiFallbackToken
    } else {
        Remove-Item Env:CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_PROVIDER_KIND -ErrorAction SilentlyContinue
        Remove-Item Env:CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_BASE_URL -ErrorAction SilentlyContinue
        Remove-Item Env:CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_MODEL -ErrorAction SilentlyContinue
        Remove-Item Env:CLAUDE_OFFICE_PROXY_TOOL_FALLBACK_TOKEN -ErrorAction SilentlyContinue
    }

    $proxyOut = Join-Path $LogDir "claude-office-proxy.out.log"
    $proxyErr = Join-Path $LogDir "claude-office-proxy.err.log"

    Write-Info "Starting Claude Office proxy on localhost:$ProxyPort."
    try {
        $process = Start-HiddenBackgroundProcess -FilePath $PythonExe -ArgumentList @('-u', $ProxyScript) `
            -WorkingDirectory $ProjectRoot -StandardOutputPath $proxyOut -StandardErrorPath $proxyErr
    } catch {
        throw "Python was found at '$PythonExe' but the Claude Office proxy could not be started. $($_.Exception.Message)"
    }

    Wait-Until -TimeoutSeconds 20 -FailureMessage "The Claude Office proxy did not become ready." -Condition {
        try {
            Invoke-RestMethod -Method Get -Uri $ProxyHealthUrl -TimeoutSec 3 | Out-Null
            return $true
        } catch {
            return $false
        }
    }

    return @{
        pid = $process.Id
        stdout = $proxyOut
        stderr = $proxyErr
    }
}

function Start-Tunnel {
    $sshExe = Resolve-Executable -CommandName "ssh" -Candidates @(
        (Join-Path $env:WINDIR "System32\OpenSSH\ssh.exe")
    )

    if (-not $sshExe) {
        throw "OpenSSH ssh.exe was not found. Install the Windows OpenSSH client and run the launcher again."
    }

    $tunnelOut = Join-Path $LogDir "localhostrun.out.log"
    $tunnelErr = Join-Path $LogDir "localhostrun.err.log"
    foreach ($path in @($tunnelOut, $tunnelErr)) {
        if (Test-Path -LiteralPath $path) {
            Clear-Content -LiteralPath $path -ErrorAction SilentlyContinue
        }
    }

    Write-Info "Starting $TunnelProvider tunnel for localhost:$ProxyPort."
    $sshArguments = @(
        "-o", "UserKnownHostsFile=NUL",
        "-o", "StrictHostKeyChecking=no",
        "-o", "LogLevel=ERROR",
        "-o", "ServerAliveInterval=30",
        "-o", "ServerAliveCountMax=2",
        "-o", "TCPKeepAlive=yes",
        "-o", "ExitOnForwardFailure=yes",
        "-T",
        "-R", "80:127.0.0.1:$ProxyPort"
    )

    $sshKeyPath = Resolve-LocalhostRunSshKey
    if ($sshKeyPath) {
        Write-Info "Using localhost.run SSH key: $sshKeyPath"
        $sshArguments += @("-i", $sshKeyPath, "localhost.run")
    } else {
        Write-WarnLine "localhost.run SSH key was not found. Falling back to nokey@localhost.run; this is less stable than a registered account key."
        $sshArguments += @("nokey@localhost.run")
    }

    try {
        $process = Start-HiddenBackgroundProcess -FilePath $sshExe -ArgumentList $sshArguments `
            -WorkingDirectory $ProjectRoot -StandardOutputPath $tunnelOut -StandardErrorPath $tunnelErr
    } catch {
        throw "ssh.exe was found at '$sshExe' but $TunnelProvider could not be started. $($_.Exception.Message)"
    }

    $script:LocalhostRunPublicUrl = $null
    try {
        Wait-Until -TimeoutSeconds 25 -FailureMessage "$TunnelProvider did not print an HTTPS URL." -Condition {
            try {
                if (-not (Test-Path -LiteralPath $tunnelOut)) {
                    return $false
                }
                $content = Get-Content -LiteralPath $tunnelOut -Raw -ErrorAction SilentlyContinue
                if ($content -match "https://\S+") {
                    $script:LocalhostRunPublicUrl = $matches[0]
                    return $true
                }
                return $false
            } catch {
                return $false
            }
        }
    } catch {
        $stderr = ""
        try {
            if (Test-Path -LiteralPath $tunnelErr) {
                $stderr = (Get-Content -LiteralPath $tunnelErr -Raw -ErrorAction SilentlyContinue).Trim()
            }
        } catch {
            $stderr = ""
        }

        $stdout = ""
        try {
            if (Test-Path -LiteralPath $tunnelOut) {
                $stdout = (Get-Content -LiteralPath $tunnelOut -Raw -ErrorAction SilentlyContinue).Trim()
            }
        } catch {
            $stdout = ""
        }

        if ($stderr) {
            throw "$TunnelProvider did not expose an HTTPS URL. ssh stderr: $stderr"
        }
        if ($stdout) {
            throw "$TunnelProvider did not expose an HTTPS URL. ssh output: $stdout"
        }
        throw
    }

    if (-not $script:LocalhostRunPublicUrl) {
        throw "$TunnelProvider started, but no HTTPS URL could be parsed from its output."
    }

    return @{
        pid = $process.Id
        stdout = $tunnelOut
        stderr = $tunnelErr
        publicUrl = $script:LocalhostRunPublicUrl
    }
}

function Start-Watchdog {
    param(
        [string]$ProfileIdValue
    )

    if (-not (Test-Path -LiteralPath $WatchdogScript)) {
        throw "Watchdog script not found: $WatchdogScript"
    }

    $watchdogLog = Join-Path $LogDir "claude-office-codex-bridge-watchdog.log"
    $watchdogOut = Join-Path $LogDir "claude-office-codex-bridge-watchdog.out.log"
    $watchdogErr = Join-Path $LogDir "claude-office-codex-bridge-watchdog.err.log"
    $powershellExe = Resolve-Executable -CommandName "powershell" -Candidates @(
        (Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe")
    )
    if (-not $powershellExe) {
        throw "powershell.exe was not found. Cannot start watchdog."
    }

    $argumentList = @(
        "-NoLogo",
        "-ExecutionPolicy", "Bypass",
        "-File", ('"{0}"' -f $WatchdogScript),
        "-ProjectRoot", ('"{0}"' -f $ProjectRoot),
        "-ProfileId", ('"{0}"' -f $ProfileIdValue)
    )

    Normalize-ProcessEnvironment
    foreach ($path in @($watchdogOut, $watchdogErr)) {
        if (Test-Path -LiteralPath $path) {
            Clear-Content -LiteralPath $path -ErrorAction SilentlyContinue
        }
    }

    try {
        $process = Start-Process -FilePath $powershellExe -ArgumentList $argumentList `
            -WorkingDirectory $ProjectRoot -WindowStyle Hidden `
            -RedirectStandardOutput $watchdogOut -RedirectStandardError $watchdogErr `
            -PassThru
    } catch {
        throw "The watchdog could not be started. $($_.Exception.Message)"
    }

    Start-Sleep -Milliseconds 800
    if (-not (Get-Process -Id $process.Id -ErrorAction SilentlyContinue)) {
        $watchdogError = ""
        if (Test-Path -LiteralPath $watchdogErr) {
            $watchdogError = (Get-Content -LiteralPath $watchdogErr -Raw -ErrorAction SilentlyContinue).Trim()
        }
        $watchdogOutput = ""
        if (Test-Path -LiteralPath $watchdogOut) {
            $watchdogOutput = (Get-Content -LiteralPath $watchdogOut -Raw -ErrorAction SilentlyContinue).Trim()
        }
        if ($watchdogError) {
            throw "The watchdog exited immediately. stderr: $watchdogError"
        }
        if ($watchdogOutput) {
            throw "The watchdog exited immediately. output: $watchdogOutput"
        }
        throw "The watchdog exited immediately for an unknown reason."
    }

    return @{
        pid = $process.Id
        log = $watchdogLog
        script = $WatchdogScript
        stdout = $watchdogOut
        stderr = $watchdogErr
    }
}

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
Normalize-ProcessEnvironment

$config = Load-LauncherConfig
$state = Read-State
$selectedProfile = Resolve-SelectedProfile -Config $config -RequestedProfileId $ProfileId -State $state
if (-not $selectedProfile) {
    Write-Info "Launcher cancelled."
    exit 0
}
Apply-SelectedProfile -Config $config -Profile $selectedProfile

$selectedProfileSummary = $selectedProfile.displayName
if ($selectedProfile.menuCode) {
    $selectedProfileSummary = "$($selectedProfile.menuCode) - $($selectedProfile.displayName)"
}

if ($DryRun) {
    Write-Host ""
    Write-Host "Claude in Office launcher dry run" -ForegroundColor Green
    Write-Host "Profile      : $selectedProfileSummary" -ForegroundColor White
    Write-Host "ProviderKind : $SelectedProviderKind" -ForegroundColor White
    Write-Host "Public Model : $PublicModel" -ForegroundColor White
    Write-Host "Upstream URL : $UpstreamBaseUrl" -ForegroundColor White
    Write-Host "Upstream     : $UpstreamModel" -ForegroundColor White
    if (-not [string]::IsNullOrWhiteSpace($UpstreamOpenClawModel)) {
        Write-Host "Backend      : $UpstreamOpenClawModel" -ForegroundColor White
    }
    exit 0
}

$managedPids = @()
if ($state -and $state.proxy -and $state.proxy.pid) {
    $managedPids += [int]$state.proxy.pid
}
if ($state -and $state.tunnel -and $state.tunnel.pid) {
    $managedPids += [int]$state.tunnel.pid
}
if ($state -and $state.ngrok -and $state.ngrok.pid) {
    $managedPids += [int]$state.ngrok.pid
}
if ($state -and $state.upstreamProcess -and $state.upstreamProcess.pid) {
    $managedPids += [int]$state.upstreamProcess.pid
}

if (-not $NoWatchdog) {
    Stop-StaleWatchdogProcesses
}

if ((-not $NoWatchdog) -and $state -and $state.watchdog -and $state.watchdog.pid) {
    Stop-ManagedProcess -Name "Claude Office watchdog" -ProcessId ([int]$state.watchdog.pid)
}
if ($state -and $state.tunnel -and $state.tunnel.pid) {
    Stop-ManagedProcess -Name "tunnel" -ProcessId ([int]$state.tunnel.pid)
}
if ($state -and $state.ngrok -and $state.ngrok.pid) {
    Stop-ManagedProcess -Name "legacy ngrok" -ProcessId ([int]$state.ngrok.pid)
}
if ($state -and $state.proxy -and $state.proxy.pid) {
    Stop-ManagedProcess -Name "Claude Office proxy" -ProcessId ([int]$state.proxy.pid)
}
if ($state -and $state.upstreamProcess -and $state.upstreamProcess.pid) {
        Stop-ManagedProcess -Name "upstream process" -ProcessId ([int]$state.upstreamProcess.pid)
}

Ensure-PortFree -Port $ProxyPort -ManagedPids $managedPids
if ($UseCodexRuntimeBridge) {
    Ensure-PortFree -Port $CodexRuntimeAppServerPort -ManagedPids $managedPids
}

$pythonExe = Resolve-Executable -CommandName "python" -Candidates @(
    (Join-Path $env:SystemDrive "Python310\python.exe")
)
if (-not $pythonExe) {
    throw "python.exe was not found. Install Python 3 and ensure it is on PATH."
}

$proxy = $null
$tunnel = $null
$watchdog = $null
$upstreamProcess = $null

try {
    Write-Info "Selected profile: $selectedProfileSummary"
    Write-Info "Selected upstream model: $UpstreamModel"
    $upstreamProcess = Ensure-UpstreamReady
    $proxy = Start-Proxy -PythonExe $pythonExe
    $tunnel = Start-Tunnel

    $watchdogState = $null
    if ($NoWatchdog) {
        if ($state -and $state.watchdog -and $state.watchdog.pid) {
            $watchdogState = @{
                pid = [int]$state.watchdog.pid
                log = [string]$state.watchdog.log
                script = [string]$state.watchdog.script
            }
        }
    } else {
        $watchdog = Start-Watchdog -ProfileIdValue ([string]$selectedProfile.id)
        $watchdogState = $watchdog
    }

    $newState = @{
        updatedAt = (Get-Date).ToString("s")
        proxy = $proxy
        tunnel = $tunnel
        token = $GatewayToken
        publicModel = $PublicModel
        upstreamModel = $UpstreamModel
        upstreamBackendModel = $UpstreamOpenClawModel
        upstreamBaseUrl = $UpstreamBaseUrl
        tunnelProvider = $TunnelProvider
        profile = @{
            id = $selectedProfile.id
            menuCode = $selectedProfile.menuCode
            displayName = $selectedProfile.displayName
            providerKind = $SelectedProviderKind
        }
    }
    if ($upstreamProcess) {
        $newState.upstreamProcess = $upstreamProcess
    }
    if ($watchdogState) {
        $newState.watchdog = $watchdogState
    }
    Write-State -State $newState
    Write-GatewayInfoFile -ProfileSummary $selectedProfileSummary -PublicUrl $tunnel.publicUrl

    Write-Host ""
    Write-Host "===============================================" -ForegroundColor Green
    Write-Host "Claude in Office is ready." -ForegroundColor Green
    Write-Host "===============================================" -ForegroundColor Green
    Write-Host "Profile     : $selectedProfileSummary" -ForegroundColor White
    Write-Host "Gateway URL : $($tunnel.publicUrl)" -ForegroundColor White
    Write-Host "Token       : $GatewayToken" -ForegroundColor White
    Write-Host "Model       : $PublicModel" -ForegroundColor White
    Write-Host "Upstream    : $UpstreamModel" -ForegroundColor White
    if (-not [string]::IsNullOrWhiteSpace($UpstreamOpenClawModel)) {
        Write-Host "Backend     : $UpstreamOpenClawModel" -ForegroundColor White
    }
    Write-Host "Base URL    : $UpstreamBaseUrl" -ForegroundColor White
    Write-Host "Tunnel      : $TunnelProvider" -ForegroundColor White
    Write-Host ""
    Write-Host "Proxy log   : $($proxy.stdout)" -ForegroundColor DarkGray
    Write-Host "Tunnel log  : $($tunnel.stdout)" -ForegroundColor DarkGray
    if ($upstreamProcess -and $upstreamProcess.stdout) {
        Write-Host "Upstream log: $($upstreamProcess.stdout)" -ForegroundColor DarkGray
    }
    if ($watchdogState) {
        Write-Host "Watchdog log: $($watchdogState.log)" -ForegroundColor DarkGray
    }
    Write-Host ""
    Write-Host "Paste the URL and token into the Excel, PowerPoint, or Word Gateway screen." -ForegroundColor Cyan
} catch {
    if ($watchdog -and $watchdog.pid) {
        Stop-ManagedProcess -Name "Claude Office watchdog" -ProcessId ([int]$watchdog.pid)
    }
    if ($tunnel -and $tunnel.pid) {
        Stop-ManagedProcess -Name "tunnel" -ProcessId ([int]$tunnel.pid)
    }
    if ($proxy -and $proxy.pid) {
        Stop-ManagedProcess -Name "Claude Office proxy" -ProcessId ([int]$proxy.pid)
    }
    if ($upstreamProcess -and $upstreamProcess.pid) {
        Stop-ManagedProcess -Name "upstream process" -ProcessId ([int]$upstreamProcess.pid)
    }
    if (Test-Path -LiteralPath $StatePath) {
        Remove-Item -LiteralPath $StatePath -Force -ErrorAction SilentlyContinue
    }
    throw
}



