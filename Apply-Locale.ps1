$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
$script:DoEvents = $false

$result = 'Error'
$message = ''
$requestId = ''
$lock = $null

try {
    if (-not (Get-AdminStatus)) {
        throw 'Apply task is not elevated.'
    }

    $lock = Enter-StateLock
    $state = Read-State
    if ($null -eq $state) {
        $state = New-State
        Write-State $state
        Write-Log 'State file was missing; created from the current system. Verify the baseline is correct.' -Path $script:TaskLogPath
    }

    if ($state.PendingAction -eq 'Apply' -and $state.PendingRequestId) {
        $requestId = [string]$state.PendingRequestId
    } else {
        $requestId = [guid]::NewGuid().ToString('N')
    }

    $snapshot = Get-LocaleSnapshot
    Write-Log "Apply request $requestId start. Current ACP=$($snapshot.ACP) Applied=$($state.Applied)" -Path $script:TaskLogPath

    if ($state.Applied -eq $true -and (Test-LocaleMatches $snapshot '1252' '437' '10000' '0409')) {
        $result = 'Success'
        $message = 'Already applied.'
    } else {
        Set-StateField $state 'Applied' $true
        Set-StateField $state 'LastRequestId' $requestId
        Set-StateField $state 'LastAction' 'Apply'
        Set-StateField $state 'LastResult' 'Pending'
        Set-StateField $state 'LastMessage' 'Applying en-US/1252.'
        Set-StateField $state 'LastUpdated' (Get-Date).ToString('o')
        Write-State $state

        try {
            $after = Set-LocaleValues -Locale 'en-US' -ACP '1252' -OEMCP '437' -MACCP '10000' -Default '0409'
            if (-not (Test-LocaleMatches $after '1252' '437' '10000' '0409')) {
                throw "Locale verification failed: ACP=$($after.ACP) OEMCP=$($after.OEMCP) MACCP=$($after.MACCP) Default=$($after.Default)"
            }
            $result = 'Success'
            $message = 'Applied en-US/1252.'
        } catch {
            $result = 'Error'
            $message = $_.Exception.Message
            Set-StateField $state 'Applied' $false
        }
    }

    Set-StateField $state 'LastRequestId' $requestId
    Set-StateField $state 'LastAction' 'Apply'
    Set-StateField $state 'LastResult' $result
    Set-StateField $state 'LastMessage' $message
    Set-StateField $state 'LastUpdated' (Get-Date).ToString('o')
    Set-StateField $state 'PendingAction' ''
    Set-StateField $state 'PendingRequestId' ''
    Set-StateField $state 'PendingRequestedAt' ''
    Write-State $state
    Write-Log "Apply request $requestId result=$result message=$message" -Path $script:TaskLogPath
} catch {
    $result = 'Error'
    $message = $_.Exception.Message
    Write-Log "Apply failed: $message" -Path $script:TaskLogPath
    try {
        if ($null -eq $lock) {
            $lock = Enter-StateLock -TimeoutSeconds 5
        }
        $state = Read-State
        if ($null -ne $state) {
            Set-StateField $state 'LastRequestId' $requestId
            Set-StateField $state 'LastAction' 'Apply'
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
