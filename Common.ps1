$ErrorActionPreference = 'Stop'

$script:Root = $PSScriptRoot
$script:StatePath = Join-Path $script:Root 'state.json'
$script:ConfigPath = Join-Path $script:Root 'config.json'
$script:LogPath = Join-Path $script:Root 'launcher.log'
$script:TaskLogPath = Join-Path $script:Root 'tasks.log'
$script:LockPath = Join-Path $script:Root 'state.lock'
$script:UiPath = Join-Path $script:Root 'ui.json'
$script:DoEvents = $false

function Write-Log {
    param(
        [string]$Message,
        [string]$Path = $script:LogPath
    )
    try {
        if (Test-Path -LiteralPath $Path) {
            $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
            if ($item -and $item.Length -gt 1MB) {
                Move-Item -LiteralPath $Path -Destination ($Path + '.old') -Force -ErrorAction SilentlyContinue
            }
        }
        $line = '{0:yyyy-MM-dd HH:mm:ss.fff} [{1}] {2}' -f (Get-Date), $env:USERNAME, $Message
        Add-Content -LiteralPath $Path -Value $line -Encoding UTF8 -ErrorAction Stop
    } catch {
    }
}

function Get-AdminStatus {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-LocaleSnapshot {
    $cp = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\CodePage'
    $lang = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language'
    $sys = Get-WinSystemLocale
    return [pscustomobject][ordered]@{
        Locale = $sys.Name
        ACP = [string]$cp.ACP
        OEMCP = [string]$cp.OEMCP
        MACCP = [string]$cp.MACCP
        Default = [string]$lang.Default
        InstallLanguage = [string]$lang.InstallLanguage
    }
}

function Read-State {
    if (-not (Test-Path -LiteralPath $script:StatePath)) {
        return $null
    }
    try {
        $raw = Get-Content -LiteralPath $script:StatePath -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return $null
        }
        return $raw | ConvertFrom-Json
    } catch {
        Write-Log "Failed to read state: $($_.Exception.Message)"
        return $null
    }
}

function Write-State {
    param($State)
    $tmp = Join-Path $script:Root ('state.{0}.tmp' -f ([guid]::NewGuid().ToString('N')))
    $json = $State | ConvertTo-Json -Depth 6
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8 -ErrorAction Stop
    Move-Item -LiteralPath $tmp -Destination $script:StatePath -Force -ErrorAction Stop
}

function Set-StateField {
    param(
        $State,
        [string]$Name,
        $Value
    )
    if ($State.PSObject.Properties.Name -contains $Name) {
        $State.$Name = $Value
    } else {
        $State | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
}

function New-State {
    param([string]$MachineName = $env:COMPUTERNAME)
    $snap = Get-LocaleSnapshot
    return [pscustomobject][ordered]@{
        Version = 1
        MachineName = $MachineName
        OriginalLocale = $snap.Locale
        OriginalACP = $snap.ACP
        OriginalOEMCP = $snap.OEMCP
        OriginalMACCP = $snap.MACCP
        OriginalDefault = $snap.Default
        Applied = $false
        PendingRequestId = ''
        PendingAction = ''
        PendingRequestedAt = ''
        LastRequestId = ''
        LastAction = ''
        LastResult = ''
        LastMessage = ''
        LastUpdated = (Get-Date).ToString('o')
    }
}

function Ensure-State {
    $state = Read-State
    if ($null -eq $state) {
        $state = New-State
        Write-State $state
        Write-Log "Created state baseline: locale=$($state.OriginalLocale) ACP=$($state.OriginalACP) OEMCP=$($state.OriginalOEMCP) MACCP=$($state.OriginalMACCP) Default=$($state.OriginalDefault)"
        return $state
    }
    if ($state.MachineName -ne $env:COMPUTERNAME) {
        $oldMachine = $state.MachineName
        $state = New-State
        $state.LastMessage = "Machine changed from $oldMachine to $($env:COMPUTERNAME); baseline re-captured."
        Write-State $state
        Write-Log $state.LastMessage
    }
    return $state
}

function Invoke-StateLock {
    param(
        [scriptblock]$Script,
        [int]$TimeoutSeconds = 30
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $stream = $null
    while ((Get-Date) -lt $deadline) {
        try {
            $stream = [System.IO.File]::Open($script:LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            break
        } catch {
            Start-Sleep -Milliseconds 200
        }
    }
    if ($null -eq $stream) {
        throw "Could not acquire state lock within $TimeoutSeconds seconds."
    }
    try {
        . $Script
    } finally {
        $stream.Dispose()
    }
}

function Enter-StateLock {
    param([int]$TimeoutSeconds = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            return [System.IO.File]::Open($script:LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch {
            Start-Sleep -Milliseconds 200
        }
    }
    throw "Could not acquire state lock within $TimeoutSeconds seconds."
}

function Set-LocaleValues {
    param(
        [Parameter(Mandatory)][string]$Locale,
        [Parameter(Mandatory)][string]$ACP,
        [Parameter(Mandatory)][string]$OEMCP,
        [Parameter(Mandatory)][string]$MACCP,
        [Parameter(Mandatory)][string]$Default
    )
    $before = Get-LocaleSnapshot
    Write-Log "Locale before: locale=$($before.Locale) ACP=$($before.ACP) OEMCP=$($before.OEMCP) MACCP=$($before.MACCP) Default=$($before.Default)" -Path $script:TaskLogPath
    Set-WinSystemLocale -SystemLocale $Locale -ErrorAction Stop
    Start-Sleep -Milliseconds 700
    $cpPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\CodePage'
    $langPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language'
    $cp = Get-ItemProperty -LiteralPath $cpPath
    if ([string]$cp.ACP -ne $ACP) {
        Set-ItemProperty -LiteralPath $cpPath -Name ACP -Value $ACP -ErrorAction Stop
    }
    if ([string]$cp.OEMCP -ne $OEMCP) {
        Set-ItemProperty -LiteralPath $cpPath -Name OEMCP -Value $OEMCP -ErrorAction Stop
    }
    if ([string]$cp.MACCP -ne $MACCP) {
        Set-ItemProperty -LiteralPath $cpPath -Name MACCP -Value $MACCP -ErrorAction Stop
    }
    $lang = Get-ItemProperty -LiteralPath $langPath
    if ([string]$lang.Default -ne $Default) {
        Set-ItemProperty -LiteralPath $langPath -Name Default -Value $Default -ErrorAction Stop
    }
    Start-Sleep -Milliseconds 300
    $after = Get-LocaleSnapshot
    Write-Log "Locale after: locale=$($after.Locale) ACP=$($after.ACP) OEMCP=$($after.OEMCP) MACCP=$($after.MACCP) Default=$($after.Default)" -Path $script:TaskLogPath
    return $after
}

function Test-LocaleMatches {
    param(
        $Snapshot,
        [string]$ACP,
        [string]$OEMCP,
        [string]$MACCP,
        [string]$Default
    )
    return ([string]$Snapshot.ACP -eq $ACP -and [string]$Snapshot.OEMCP -eq $OEMCP -and [string]$Snapshot.MACCP -eq $MACCP -and [string]$Snapshot.Default -eq $Default)
}

function Get-LangId {
    param([string]$Locale)
    return ([System.Globalization.CultureInfo]::GetCultureInfo($Locale).LCID).ToString('X4')
}

function Get-UiStrings {
    $fallback = [ordered]@{
        Title = 'Battlefield 3 - Session Launcher'
        Subtitle = 'Choose a launch mode. The locale fix is temporary and restores after the game exits.'
        WebButton = 'Web / Multiplayer'
        DirectButton = 'Direct Campaign'
        RestoreButton = 'Restore & Exit'
        MinimizeButton = 'Minimize'
        CancelButton = 'Cancel'
        StatusReady = 'Choose how to launch Battlefield 3.'
        StatusApplying = 'Applying temporary locale fix...'
        StatusLaunching = 'Starting the game...'
        StatusWaiting = 'Waiting for the game to start...'
        StatusMonitoring = 'Game running. Locale fix applied. It will restore when the game exits.'
        StatusRestoring = 'Restoring the original system locale...'
        StatusRestored = 'Original system locale restored. You can close the launcher.'
        StatusError = 'Error: {0}'
        StatusSetup = 'Installing scheduled tasks (one UAC prompt)...'
        SetupPrompt = 'First run needs a one-time scheduled task setup (one UAC prompt). Install now?'
        SetupTitle = 'First-time setup'
        SetupFailed = 'Scheduled task setup failed or was cancelled.'
        TaskMissing = 'Scheduled tasks are missing. Please install them.'
        GameNotFound = 'bf3.exe was not found. Select the game executable.'
        GameNotFoundTitle = 'Select bf3.exe'
        CloseWhileRunning = 'The game is still running. Exit the game and restore the original system locale? Unsaved progress may be lost.'
        CloseWhileRunningTitle = 'Game is running'
        RestoreFailed = 'Failed to restore the original locale. Use Restore & Exit or reboot.'
        AlreadyRunning = 'The launcher is already running.'
        AlreadyRunningTitle = 'Battlefield 3 - Session Launcher'
        WebInfo = 'Battlelog opened. Log in and click Play. The locale fix will restore after the game exits.'
        DirectInfo = 'Starting the single-player campaign directly...'
        ApplyFailed = 'Failed to apply the locale fix.'
        LaunchFailed = 'Failed to start the game.'
        DirectFailed = 'The game did not start in time.'
        RestoreDoneTitle = 'Restored'
    }
    if (-not (Test-Path -LiteralPath $script:UiPath)) {
        return [pscustomobject]$fallback
    }
    try {
        $ui = Get-Content -LiteralPath $script:UiPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($key in $fallback.Keys) {
            if (-not ($ui.PSObject.Properties.Name -contains $key)) {
                $ui | Add-Member -NotePropertyName $key -NotePropertyValue $fallback[$key]
            }
        }
        return $ui
    } catch {
        Write-Log "Failed to read ui.json: $($_.Exception.Message)"
        return [pscustomobject]$fallback
    }
}

function Get-Config {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) {
        return $null
    }
    try {
        return (Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Save-Config {
    param($Config)
    $json = $Config | ConvertTo-Json -Depth 4
    Set-Content -LiteralPath $script:ConfigPath -Value $json -Encoding UTF8 -ErrorAction Stop
}

function Find-BF3 {
    param($Config)
    $candidates = @()
    if ($Config -and $Config.GamePath) {
        $candidates += $Config.GamePath
    }
    $steam = $null
    try {
        $steam = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -ErrorAction Stop).SteamPath
    } catch {
    }
    if (-not $steam) {
        try {
            $steam = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction SilentlyContinue).InstallPath
        } catch {
        }
    }
    if ($steam) {
        $steam = $steam -replace '/', '\'
        $candidates += (Join-Path $steam 'steamapps\common\Battlefield 3\bf3.exe')
        $libFile = Join-Path $steam 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $libFile) {
            $text = Get-Content -LiteralPath $libFile -Raw -Encoding UTF8
            $pathMatches = [regex]::Matches($text, '"path"\s*"([^"]+)"')
            foreach ($m in $pathMatches) {
                $lib = $m.Groups[1].Value -replace '\\\\', '\'
                $candidates += (Join-Path $lib 'steamapps\common\Battlefield 3\bf3.exe')
            }
        }
    }
    $candidates += 'E:\LIOULANGQI\Steam1\steamapps\common\Battlefield 3\bf3.exe'
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            return (Resolve-Path -LiteralPath $p).Path
        }
    }
    return $null
}

function Find-Steam {
    param([string]$GamePath)
    if ($GamePath) {
        $p = $GamePath
        for ($i = 0; $i -lt 7; $i++) {
            $p = Split-Path -Path $p -Parent
            if (-not $p) {
                break
            }
            $candidate = Join-Path $p 'steam.exe'
            if (Test-Path -LiteralPath $candidate) {
                return $candidate
            }
            $candidate = Join-Path $p 'Steam.exe'
            if (Test-Path -LiteralPath $candidate) {
                return $candidate
            }
        }
    }
    try {
        $steam = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -ErrorAction Stop).SteamPath
        $candidate = Join-Path $steam 'steam.exe'
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    } catch {
    }
    return $null
}

function Find-SteamAppId {
    param([string]$GamePath)
    if (-not $GamePath) {
        return $null
    }
    $gameDir = Split-Path -Path $GamePath -Parent
    $steamApps = Split-Path -Path $gameDir -Parent
    if (-not (Test-Path -LiteralPath $steamApps)) {
        return $null
    }
    $acf = Get-ChildItem -LiteralPath $steamApps -Filter 'appmanifest_*.acf' -File -ErrorAction SilentlyContinue
    foreach ($f in $acf) {
        $txt = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8
        if ($txt -match '"installdir"\s*"Battlefield 3"') {
            if ($f.Name -match 'appmanifest_(\d+)\.acf') {
                return $matches[1]
            }
        }
    }
    return $null
}

function Find-EA {
    $candidates = @(
        'C:\Program Files\Electronic Arts\EA Desktop\EA Desktop\EADesktop.exe',
        'C:\Program Files (x86)\Electronic Arts\EA Desktop\EA Desktop\EADesktop.exe'
    )
    foreach ($p in $candidates) {
        if (Test-Path -LiteralPath $p) {
            return $p
        }
    }
    try {
        $value = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\WOW6432Node\Electronic Arts\EA Desktop' -ErrorAction Stop).InstallPath
        if ($value) {
            $p = Join-Path $value 'EADesktop.exe'
            if (Test-Path -LiteralPath $p) {
                return $p
            }
        }
    } catch {
    }
    return $null
}

function Test-Port3215 {
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect('127.0.0.1', 3215, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(500)) {
            return $false
        }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        if ($client) {
            $client.Close()
        }
    }
}

function Wait-ForPort3215 {
    param([int]$TimeoutSeconds = 45)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-Port3215) {
            return $true
        }
        Start-Sleep -Milliseconds 500
        if ($script:DoEvents) {
            [System.Windows.Forms.Application]::DoEvents()
        }
    }
    return $false
}

function Stop-StaleLaunchHelpers {
    param([int]$MinAgeSeconds = 0)
    $now = Get-Date
    $stopped = @()
    foreach ($name in @('EASteamLauncher', 'BF3WebHelper')) {
        foreach ($proc in (Get-Process -Name $name -ErrorAction SilentlyContinue)) {
            $stale = $true
            if ($MinAgeSeconds -gt 0) {
                try {
                    $stale = (($now - $proc.StartTime).TotalSeconds -ge $MinAgeSeconds)
                } catch {
                    $stale = $true
                }
            }
            if ($stale) {
                $proc | Stop-Process -Force -ErrorAction SilentlyContinue
                if ($stopped -notcontains $name) {
                    $stopped += $name
                }
            }
        }
    }
    if ($stopped.Count -gt 0) {
        Write-Log ('Stopped stale EA launch helpers: ' + ($stopped -join ', ') + '.')
    }
}

function Restart-EA {
    param([string]$EaPath)
    Write-Log 'Restarting EA app to clear a stale launch state.'
    Stop-StaleLaunchHelpers
    Get-Process -Name 'EADesktop', 'EALocalHostSvc' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    if ($EaPath) {
        Start-Process -FilePath $EaPath -ArgumentList '-silent' -WindowStyle Minimized -ErrorAction SilentlyContinue
        if (-not (Get-Process -Name 'EADesktop' -ErrorAction SilentlyContinue)) {
            Start-Process -FilePath $EaPath -WindowStyle Minimized -ErrorAction SilentlyContinue
        }
    }
    if (-not (Wait-ForPort3215 -TimeoutSeconds 90)) {
        throw 'EA local service did not come back after restarting EA app.'
    }
    Write-Log 'EA app restarted and the local service is ready.'
}

function Start-DirectLaunch {
    param(
        [string]$GamePath,
        [string]$SteamPath,
        [string]$EaPath
    )
    if ($SteamPath -and -not (Get-Process -Name 'steam' -ErrorAction SilentlyContinue)) {
        Start-Process -FilePath $SteamPath -ArgumentList '-silent' -ErrorAction SilentlyContinue
    }
    if ($EaPath -and -not (Get-Process -Name 'EADesktop' -ErrorAction SilentlyContinue)) {
        Start-Process -FilePath $EaPath -ErrorAction SilentlyContinue
    }
    if (-not (Get-Process -Name 'bf3' -ErrorAction SilentlyContinue)) {
        Stop-StaleLaunchHelpers -MinAgeSeconds 20
    }
    if (-not (Wait-ForPort3215 -TimeoutSeconds 60)) {
        throw 'EA local service port 3215 did not open.'
    }
    $uri = 'http://127.0.0.1:3215/game/launch?offerIds=DR%3A224766400&cmdParams=singleplayer'
    $headers = @{
        'Origin' = 'https://battlelog.battlefield.com'
        'Referer' = 'https://battlelog.battlefield.com/bf3/'
    }
    $deadline = (Get-Date).AddSeconds(180)
    $busySince = $null
    $helpersKilled = $false
    $eaRestarted = $false
    $transientRetries = 0
    while ($true) {
        try {
            $resp = Invoke-WebRequest -Uri $uri -Method Post -Headers $headers -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
            break
        } catch {
            $statusCode = $null
            if ($_.Exception.Response) {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }
            if ($statusCode -ne 409) {
                if (-not $statusCode -or $statusCode -ge 500) {
                    $transientRetries++
                    if ($transientRetries -le 12) {
                        Write-Log "Launch API transient HTTP $statusCode; retrying."
                        Start-Sleep -Seconds 3
                        if ($script:DoEvents) {
                            [System.Windows.Forms.Application]::DoEvents()
                        }
                        if ((Get-Date) -ge $deadline) {
                            throw "Launch API failed: $($_.Exception.Message)"
                        }
                        continue
                    }
                }
                throw "Launch API failed: $($_.Exception.Message)"
            }
            if (-not $busySince) {
                $busySince = Get-Date
            }
            Write-Log 'Launch API busy; retrying.'
            $retryAt = (Get-Date).AddSeconds(5)
            while ((Get-Date) -lt $retryAt) {
                if (Get-Process -Name 'bf3' -ErrorAction SilentlyContinue) {
                    return $true
                }
                Start-Sleep -Milliseconds 500
                if ($script:DoEvents) {
                    [System.Windows.Forms.Application]::DoEvents()
                }
            }
            if (-not $helpersKilled -and ((Get-Date) - $busySince).TotalSeconds -ge 15) {
                Stop-StaleLaunchHelpers
                $helpersKilled = $true
            }
            if ($EaPath -and -not $eaRestarted -and ((Get-Date) - $busySince).TotalSeconds -ge 20) {
                Restart-EA -EaPath $EaPath
                $eaRestarted = $true
                Start-Sleep -Seconds 5
                if ($script:DoEvents) {
                    [System.Windows.Forms.Application]::DoEvents()
                }
            }
            if ((Get-Date) -ge $deadline) {
                throw 'Another launch is already active, but bf3.exe did not appear.'
            }
        }
    }
    if ([int]$resp.StatusCode -ne 202) {
        throw "Launch API returned HTTP $($resp.StatusCode)."
    }
    $payload = $resp.Content | ConvertFrom-Json
    $statusLink = [string]$payload.statuslink
    if (-not $statusLink) {
        throw 'Launch API did not return a status link.'
    }
    if ($statusLink -notmatch '^https?://') {
        $statusLink = 'http://127.0.0.1:3215' + $statusLink
    }
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        try {
            $st = Invoke-WebRequest -Uri $statusLink -Method Get -Headers $headers -UseBasicParsing -TimeoutSec 10 -ErrorAction Stop
            $obj = $st.Content | ConvertFrom-Json
            $status = [string]$obj.status
            if ($status -eq 'GAME_LAUNCH_SUCCESS') {
                return $true
            }
            if ($status -match 'FAIL|ERROR') {
                throw "Launch status: $status"
            }
        } catch {
            $message = $_.Exception.Message
            if ($message -match 'FAIL|ERROR') {
                throw
            }
        }
        Start-Sleep -Milliseconds 700
        if ($script:DoEvents) {
            [System.Windows.Forms.Application]::DoEvents()
        }
    }
    throw 'Timed out waiting for GAME_LAUNCH_SUCCESS.'
}

function Start-WebLaunch {
    param(
        [string]$SteamPath
    )
    if ($SteamPath -and -not (Get-Process -Name 'steam' -ErrorAction SilentlyContinue)) {
        Start-Process -FilePath $SteamPath -ArgumentList '-silent' -ErrorAction SilentlyContinue
    }
    if (-not (Get-Process -Name 'bf3' -ErrorAction SilentlyContinue)) {
        Stop-StaleLaunchHelpers -MinAgeSeconds 20
    }
    Start-Process -FilePath 'https://battlelog.battlefield.com/bf3/' -ErrorAction Stop
}
