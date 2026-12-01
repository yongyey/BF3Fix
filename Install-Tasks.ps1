$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')

$installLog = Join-Path $PSScriptRoot 'install.log'

function Write-InstallLog {
    param([string]$Message)
    $line = '{0:yyyy-MM-dd HH:mm:ss.fff} {1}' -f (Get-Date), $Message
    Add-Content -LiteralPath $installLog -Value $line -Encoding UTF8
}

try {
    if (-not (Get-AdminStatus)) {
        throw 'Install-Tasks.ps1 must run elevated.'
    }

    $applyScript = Join-Path $PSScriptRoot 'Apply-Locale.ps1'
    $restoreScript = Join-Path $PSScriptRoot 'Restore-Locale.ps1'
    if (-not (Test-Path -LiteralPath $applyScript)) {
        throw "Missing $applyScript"
    }
    if (-not (Test-Path -LiteralPath $restoreScript)) {
        throw "Missing $restoreScript"
    }

    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argumentTemplate = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"'
    $userId = "$env:USERDOMAIN\$env:USERNAME"

    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
    $applyAction = New-ScheduledTaskAction -Execute $powershell -Argument ($argumentTemplate -f $applyScript) -WorkingDirectory $PSScriptRoot
    $restoreAction = New-ScheduledTaskAction -Execute $powershell -Argument ($argumentTemplate -f $restoreScript) -WorkingDirectory $PSScriptRoot

    Register-ScheduledTask -TaskName 'BF3Fix-LocaleApply' -Action $applyAction -Principal $principal -Settings $settings -Description 'Apply en-US/1252 for a Battlefield 3 session.' -Force | Out-Null
    Register-ScheduledTask -TaskName 'BF3Fix-LocaleRestore' -Action $restoreAction -Principal $principal -Settings $settings -Description 'Restore the original system locale after Battlefield 3.' -Force | Out-Null

    $applyTask = Get-ScheduledTask -TaskName 'BF3Fix-LocaleApply'
    $restoreTask = Get-ScheduledTask -TaskName 'BF3Fix-LocaleRestore'

    Write-InstallLog "Install OK. User=$userId Apply=$($applyTask.State) Restore=$($restoreTask.State)"
    Write-InstallLog "Apply action: $powershell $($applyAction.Arguments)"
    Write-InstallLog "Restore action: $powershell $($restoreAction.Arguments)"
    exit 0
} catch {
    try {
        Write-InstallLog "Install FAILED: $($_.Exception.Message)"
    } catch {
    }
    exit 1
}
