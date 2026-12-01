$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')

$removeLog = Join-Path $PSScriptRoot 'remove.log'

function Write-RemoveLog {
    param([string]$Message)
    $line = '{0:yyyy-MM-dd HH:mm:ss.fff} {1}' -f (Get-Date), $Message
    Add-Content -LiteralPath $removeLog -Value $line -Encoding UTF8
}

try {
    if (-not (Get-AdminStatus)) {
        throw 'Remove-Tasks.ps1 must run elevated.'
    }

    $state = Read-State
    if ($state -and $state.Applied -eq $true) {
        if (Get-Process -Name 'bf3' -ErrorAction SilentlyContinue) {
            throw 'bf3.exe is running. Close the game and restore first.'
        }
        $restoreScript = Join-Path $PSScriptRoot 'Restore-Locale.ps1'
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $proc = Start-Process -FilePath $powershell -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $restoreScript)) -Wait -PassThru
        if ($proc.ExitCode -ne 0) {
            throw 'Restore failed; tasks were not removed.'
        }
    }

    Unregister-ScheduledTask -TaskName 'BF3Fix-LocaleApply' -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName 'BF3Fix-LocaleRestore' -Confirm:$false -ErrorAction SilentlyContinue
    Write-RemoveLog 'Tasks removed.'
    exit 0
} catch {
    try {
        Write-RemoveLog "Remove FAILED: $($_.Exception.Message)"
    } catch {
    }
    exit 1
}
