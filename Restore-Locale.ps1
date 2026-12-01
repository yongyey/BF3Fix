$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
$script:DoEvents = $false

$result = 'Error'
$message = ''
$requestId = ''
$lock = $null

try {
    if (-not (Get-AdminStatus)) {
        throw 'Restore task is not elevated.'
    }

    if (Get-Process -Name 'bf3' -ErrorAction SilentlyContinue) {
        throw 'bf3.exe is still running; refusing to restore the locale.'
    }

    $lock = Enter-StateLock
    $state = Read-State
    if ($null -eq $state) {
        throw 'State file is missing; cannot determine the original locale.'
    }

    if ($state.PendingAction -eq 'Restore' -and $state.PendingRequestId) {
        $requestId = [string]$state.PendingRequestId
    } else {
        $requestId = [guid]::NewGuid().ToString('N')
    }

    $originalLocale = [string]$state.OriginalLocale
    $originalACP = [string]$state.OriginalACP
    $originalOEMCP = [string]$state.OriginalOEMCP
    $originalMACCP = [string]$state.OriginalMACCP
    $originalDefault = [string]$state.OriginalDefault
    if ([string]::IsNullOrWhiteSpace($originalLocale)) {
        throw 'State file does not contain OriginalLocale.'
    }
    if ([string]::IsNullOrWhiteSpace($originalDefault)) {
        $originalDefault = Get-LangId $originalLocale
    }

    $snapshot = Get-LocaleSnapshot
    Write-Log "Restore request $requestId start. Current ACP=$($snapshot.ACP) Applied=$($state.Applied) Original=$originalLocale/$originalACP" -Path $script:TaskLogPath

    if ((Test-LocaleMatches $snapshot $originalACP $originalOEMCP $originalMACCP $originalDefault)) {
        $result = 'Success'
        $message = 'Already at the original locale.'
    } elseif ($state.Applied -ne $true) {
        $result = 'Success'
        $message = 'Locale was not applied by the launcher; no change.'
    } else {
        Set-StateField $state 'LastRequestId' $requestId
        Set-StateField $state 'LastAction' 'Restore'
        Set-StateField $state 'LastResult' 'Pending'
        Set-StateField $state 'LastMessage' 'Restoring the original locale.'
        Set-StateField $state 'LastUpdated' (Get-Date).ToString('o')
        Write-State $state

        try {
            $after = Set-LocaleValues -Locale $originalLocale -ACP $originalACP -OEMCP $originalOEMCP -MACCP $originalMACCP -Default $originalDefault
            if (-not (Test-LocaleMatches $after $originalACP $originalOEMCP $originalMACCP $originalDefault)) {
                throw "Locale verification failed: ACP=$($after.ACP) OEMCP=$($after.OEMCP) MACCP=$($after.MACCP) Default=$($after.Default)"
            }
            $result = 'Success'
            $message = "Restored $originalLocale/$originalACP."
        } catch {
            $result = 'Error'
            $message = $_.Exception.Message
        }
    }

    Set-StateField $state 'LastRequestId' $requestId
    Set-StateField $state 'LastAction' 'Restore'
    Set-StateField $state 'LastResult' $result
    Set-StateField $state 'LastMessage' $message
    Set-StateField $state 'LastUpdated' (Get-Date).ToString('o')
    if ($result -eq 'Success') {
        Set-StateField $state 'Applied' $false
    }
    Set-StateField $state 'PendingAction' ''
    Set-StateField $state 'PendingRequestId' ''
    Set-StateField $state 'PendingRequestedAt' ''
    Write-State $state
    Write-Log "Restore request $requestId result=$result message=$message" -Path $script:TaskLogPath
} catch {
    $result = 'Error'
    $message = $_.Exception.Message
    Write-Log "Restore failed: $message" -Path $script:TaskLogPath
    try {
        if ($null -eq $lock) {
            $lock = Enter-StateLock -TimeoutSeconds 5
        }
        $state = Read-State
        if ($null -ne $state) {
            Set-StateField $state 'LastRequestId' $requestId
            Set-StateField $state 'LastAction' 'Restore'
            Set-StateField $state 'LastResult' $result
            Set-StateField $state 'LastMessage' $message
            Set-StateField $state 'LastUpdated' (Get-Date).ToString('o')
            Write-State $state
        }
    } catch {
    }
} finally {
    if ($lock) {
        $lock.Dispose()
    }
}

if ($result -eq 'Success') {
    exit 0
}
exit 1
