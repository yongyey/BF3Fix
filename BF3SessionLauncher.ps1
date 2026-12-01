$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$mutex = $null
$mutexAcquired = $false
$script:Form = $null
$script:StatusLabel = $null
$script:WebButton = $null
$script:DirectButton = $null
$script:RestoreButton = $null
$script:MinimizeButton = $null
$script:Timer = $null
$script:UI = $null
$script:GamePath = $null
$script:SteamPath = $null
$script:EaPath = $null
$script:State = $null
$script:Phase = 'Starting'
$script:TargetMode = ''
$script:GameSeen = $false
$script:LastGameSeen = $null
$script:WaitStartedAt = $null
$script:ApplyRequestId = ''
$script:RestoreRequestId = ''
$script:RestoreMode = 'Exit'
$script:CloseAfterRestore = $false
$script:ClosingApproved = $false
$script:AutoCloseAt = $null
$script:PendingDeadline = $null
$script:StatusText = ''
$script:TickBusy = $false

function Test-TasksInstalled {
    $applyXml = & schtasks.exe /Query /TN 'BF3Fix-LocaleApply' /XML 2>$null | Out-String
    if ($LASTEXITCODE -ne 0) {
        return $false
    }
    $restoreXml = & schtasks.exe /Query /TN 'BF3Fix-LocaleRestore' /XML 2>$null | Out-String
    if ($LASTEXITCODE -ne 0) {
        return $false
    }
    $rootPattern = [regex]::Escape($script:Root)
    if ($applyXml -notmatch $rootPattern) {
        return $false
    }
    if ($restoreXml -notmatch $rootPattern) {
        return $false
    }
    return $true
}

function Ensure-Tasks {
    if (Test-TasksInstalled) {
        return $true
    }
    $answer = [System.Windows.Forms.MessageBox]::Show($script:UI.SetupPrompt, $script:UI.SetupTitle, 'YesNo', 'Question')
    if ($answer -ne 'Yes') {
        return $false
    }
    Set-Status $script:UI.StatusSetup
    $install = Join-Path $script:Root 'Install-Tasks.ps1'
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try {
        $proc = Start-Process -FilePath $powershell -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"{0}"' -f $install)) -Wait -PassThru
    } catch {
        Write-Log "Task setup was cancelled or failed: $($_.Exception.Message)"
        [System.Windows.Forms.MessageBox]::Show($script:UI.SetupFailed, $script:UI.SetupTitle, 'OK', 'Error') | Out-Null
        return $false
    }
    if (-not $proc -or $proc.ExitCode -ne 0 -or -not (Test-TasksInstalled)) {
        Write-Log "Task setup failed. ExitCode=$($proc.ExitCode)"
        [System.Windows.Forms.MessageBox]::Show($script:UI.SetupFailed, $script:UI.SetupTitle, 'OK', 'Error') | Out-Null
        return $false
    }
    Write-Log 'Scheduled tasks installed.'
    return $true
}

function Start-Task {
    param([string]$TaskName)
    $output = & schtasks.exe /Run /TN $TaskName 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Log "schtasks /Run $TaskName failed ($LASTEXITCODE): $output"
        return $false
    }
    Write-Log "Started task $TaskName"
    return $true
}

function New-Request {
    param([string]$Action)
    $requestId = [guid]::NewGuid().ToString('N')
    $lock = Enter-StateLock
    try {
        $state = Read-State
        if ($null -eq $state) {
            $state = New-State
            Write-State $state
        }
        Set-StateField $state 'PendingRequestId' $requestId
        Set-StateField $state 'PendingAction' $Action
        Set-StateField $state 'PendingRequestedAt' (Get-Date).ToString('o')
        Set-StateField $state 'LastResult' 'Pending'
        Set-StateField $state 'LastMessage' ''
        Set-StateField $state 'LastUpdated' (Get-Date).ToString('o')
        Write-State $state
    } finally {
        $lock.Dispose()
    }
    return $requestId
}

function Set-Phase {
    param([string]$Phase)
    $script:Phase = $Phase
    $ready = ($Phase -eq 'Ready' -or $Phase -eq 'Error')
    if ($script:WebButton) {
        $script:WebButton.Enabled = $ready
    }
    if ($script:DirectButton) {
        $script:DirectButton.Enabled = $ready
    }
    if ($script:RestoreButton) {
        $script:RestoreButton.Enabled = -not ($Phase -in @('Applying', 'Launching', 'Restoring'))
    }
    Write-Log "Phase=$Phase"
}

function Set-Status {
    param([string]$Text)
    $script:StatusText = $Text
    if ($script:StatusLabel) {
        $script:StatusLabel.Text = $Text
    }
}

function Start-RestoreTask {
    param([string]$Mode = 'Exit')
    if (-not (Ensure-Tasks)) {
        Set-Phase 'Error'
        Set-Status ($script:UI.StatusError -f $script:UI.TaskMissing)
        return $false
    }
    $script:RestoreMode = $Mode
    $script:RestoreRequestId = New-Request -Action 'Restore'
    $script:PendingDeadline = (Get-Date).AddSeconds(60)
    Set-Phase 'Restoring'
    Set-Status $script:UI.StatusRestoring
    if (-not (Start-Task 'BF3Fix-LocaleRestore')) {
        Set-Phase 'Error'
        Set-Status ($script:UI.StatusError -f $script:UI.RestoreFailed)
        return $false
    }
    return $true
}

function Wait-Restore {
    if (-not (Ensure-Tasks)) {
        return $false
    }
    $requestId = New-Request -Action 'Restore'
    if (-not (Start-Task 'BF3Fix-LocaleRestore')) {
        return $false
    }
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        $state = Read-State
        if ($state -and [string]$state.LastRequestId -eq $requestId) {
            $last = [string]$state.LastResult
            if ($last -and $last -ne 'Pending') {
                return ($last -eq 'Success')
            }
        }
        Start-Sleep -Milliseconds 400
        [System.Windows.Forms.Application]::DoEvents()
    }
    return $false
}

function Close-Form {
    $script:ClosingApproved = $true
    if ($script:Timer) {
        $script:Timer.Stop()
    }
    if ($script:Form) {
        $script:Form.Close()
    }
}

function Close-GameThenRestore {
    Set-Status $script:UI.StatusRestoring
    $games = Get-Process -Name 'bf3' -ErrorAction SilentlyContinue
    if ($games) {
        foreach ($p in $games) {
            try {
                $p.CloseMainWindow() | Out-Null
            } catch {
            }
        }
        $deadline = (Get-Date).AddSeconds(10)
        while ((Get-Date) -lt $deadline -and (Get-Process -Name 'bf3' -ErrorAction SilentlyContinue)) {
            Start-Sleep -Milliseconds 300
            [System.Windows.Forms.Application]::DoEvents()
        }
        $remaining = Get-Process -Name 'bf3' -ErrorAction SilentlyContinue
        if ($remaining) {
            if ($script:Form.WindowState -eq 'Minimized') {
                $script:Form.WindowState = 'Normal'
            }
            $script:Form.Activate()
            $force = [System.Windows.Forms.MessageBox]::Show('The game did not close. Force exit?', $script:UI.CloseWhileRunningTitle, 'YesNo', 'Warning', 'Button2')
            if ($force -ne 'Yes') {
                $script:CloseAfterRestore = $false
                Set-Phase 'Monitoring'
                Set-Status $script:UI.StatusMonitoring
                return
            }
            foreach ($p in $remaining) {
                try {
                    $p | Stop-Process -Force -ErrorAction SilentlyContinue
                } catch {
                }
            }
            Start-Sleep -Milliseconds 500
        }
    }
    if (-not (Start-RestoreTask -Mode 'Exit')) {
        $script:CloseAfterRestore = $false
    }
}

function Request-RestoreAndExit {
    if ($script:Phase -in @('Applying', 'Launching', 'Restoring')) {
        return
    }
    $games = Get-Process -Name 'bf3' -ErrorAction SilentlyContinue
    if ($games) {
        if ($script:Form.WindowState -eq 'Minimized') {
            $script:Form.WindowState = 'Normal'
        }
        $script:Form.Activate()
        $answer = [System.Windows.Forms.MessageBox]::Show($script:UI.CloseWhileRunning, $script:UI.CloseWhileRunningTitle, 'YesNo', 'Warning', 'Button2')
        if ($answer -ne 'Yes') {
            return
        }
        $script:CloseAfterRestore = $true
        Close-GameThenRestore
        return
    }
    $state = Read-State
    if ($state -and $state.Applied -eq $true) {
        $script:CloseAfterRestore = $true
        if (-not (Start-RestoreTask -Mode 'Exit')) {
            $script:CloseAfterRestore = $false
        }
    } else {
        Close-Form
    }
}

function On-ApplyFailure {
    param([string]$Message)
    Write-Log "Apply failed: $Message"
    Set-Phase 'Error'
    Set-Status ($script:UI.StatusError -f $Message)
    [System.Windows.Forms.MessageBox]::Show(($script:UI.StatusError -f $Message), $script:UI.Title, 'OK', 'Error') | Out-Null
}

function On-ApplySuccess {
    Set-Phase 'Launching'
    Set-Status $script:UI.StatusLaunching
    try {
        if ($script:TargetMode -eq 'Direct') {
            Start-DirectLaunch -GamePath $script:GamePath -SteamPath $script:SteamPath -EaPath $script:EaPath
            $deadline = (Get-Date).AddSeconds(30)
            $found = $false
            while ((Get-Date) -lt $deadline) {
                if (Get-Process -Name 'bf3' -ErrorAction SilentlyContinue) {
                    $found = $true
                    break
                }
                Start-Sleep -Milliseconds 500
                [System.Windows.Forms.Application]::DoEvents()
            }
            if (-not $found) {
                throw $script:UI.DirectFailed
            }
            $script:GameSeen = $true
            Set-Status $script:UI.StatusMonitoring
        } else {
            Start-WebLaunch -SteamPath $script:SteamPath
            $script:GameSeen = $false
            $script:WaitStartedAt = Get-Date
            Set-Status $script:UI.WebInfo
        }
        Set-Phase 'Monitoring'
        $script:Form.WindowState = 'Minimized'
    } catch {
        $message = $_.Exception.Message
        if (Get-Process -Name 'bf3' -ErrorAction SilentlyContinue) {
            $script:GameSeen = $true
            Set-Phase 'Monitoring'
            Set-Status $script:UI.StatusMonitoring
            $script:Form.WindowState = 'Minimized'
            Write-Log "Launch warning but bf3 is running: $message"
            return
        }
        Write-Log "Launch failed: $message"
        Set-Status $script:UI.StatusRestoring
        [void](Wait-Restore)
        Set-Phase 'Error'
        Set-Status ($script:UI.StatusError -f $message)
        [System.Windows.Forms.MessageBox]::Show(($script:UI.StatusError -f $message), $script:UI.Title, 'OK', 'Error') | Out-Null
    }
}

function Start-LaunchFlow {
    param([string]$Mode)
    if ($script:Phase -notin @('Ready', 'Error')) {
        return
    }
    if (Get-Process -Name 'bf3' -ErrorAction SilentlyContinue) {
        [System.Windows.Forms.MessageBox]::Show('bf3.exe is already running. Close it first.', $script:UI.Title, 'OK', 'Warning') | Out-Null
        return
    }
    if (-not (Ensure-Tasks)) {
        return
    }
    $state = Read-State
    if ($null -eq $state) {
        $state = Ensure-State
    }
    if ($state.Applied -eq $true) {
        Set-Status $script:UI.StatusRestoring
        if (-not (Wait-Restore)) {
            Set-Phase 'Error'
            Set-Status ($script:UI.StatusError -f $script:UI.RestoreFailed)
            return
        }
    }
    $script:TargetMode = $Mode
    $script:GameSeen = $false
    $script:WaitStartedAt = $null
    Set-Phase 'Applying'
    Set-Status $script:UI.StatusApplying
    $script:ApplyRequestId = New-Request -Action 'Apply'
    $script:PendingDeadline = (Get-Date).AddSeconds(60)
    if (-not (Start-Task 'BF3Fix-LocaleApply')) {
        Set-Phase 'Error'
        Set-Status ($script:UI.StatusError -f $script:UI.ApplyFailed)
        [System.Windows.Forms.MessageBox]::Show(($script:UI.StatusError -f $script:UI.ApplyFailed), $script:UI.Title, 'OK', 'Error') | Out-Null
        return
    }
}

function Timer-Tick {
    if ($script:TickBusy) {
        return
    }
    $script:TickBusy = $true
    try {
        if ($script:Phase -eq 'Done' -and $script:AutoCloseAt -and (Get-Date) -ge $script:AutoCloseAt) {
            Close-Form
            return
        }

        if ($script:Phase -eq 'Applying') {
            $state = Read-State
            if ($state -and [string]$state.LastRequestId -eq $script:ApplyRequestId) {
                $last = [string]$state.LastResult
                if ($last -and $last -ne 'Pending') {
                    if ($last -eq 'Success') {
                        On-ApplySuccess
                    } else {
                        On-ApplyFailure $state.LastMessage
                    }
                    return
                }
            }
            if ($script:PendingDeadline -and (Get-Date) -gt $script:PendingDeadline) {
                On-ApplyFailure 'Timed out waiting for the locale task.'
            }
            return
        }

        if ($script:Phase -eq 'Monitoring') {
            $games = Get-Process -Name 'bf3' -ErrorAction SilentlyContinue
            if ($games) {
                if (-not $script:GameSeen) {
                    $script:GameSeen = $true
                    Set-Status $script:UI.StatusMonitoring
                }
                $script:LastGameSeen = Get-Date
            } else {
                if ($script:GameSeen) {
                    $script:GameSeen = $false
                    [void](Start-RestoreTask -Mode 'Exit')
                } elseif ($script:TargetMode -eq 'Web' -and $script:WaitStartedAt -and ((Get-Date) - $script:WaitStartedAt).TotalMinutes -gt 30) {
                    Set-Phase 'Error'
                    Set-Status ($script:UI.StatusError -f $script:UI.DirectFailed)
                    [void](Start-RestoreTask -Mode 'Error')
                } elseif ($script:TargetMode -eq 'Web') {
                    Set-Status $script:UI.WebInfo
                }
            }
            return
        }

        if ($script:Phase -eq 'Restoring') {
            $state = Read-State
            if ($state -and [string]$state.LastRequestId -eq $script:RestoreRequestId) {
                $last = [string]$state.LastResult
                if ($last -and $last -ne 'Pending') {
                    if ($last -eq 'Success') {
                        if ($script:RestoreMode -eq 'Startup') {
                            Set-Phase 'Ready'
                            Set-Status $script:UI.StatusReady
                        } elseif ($script:RestoreMode -eq 'Error') {
                            Set-Phase 'Error'
                            Set-Status $script:UI.StatusRestored
                        } else {
                            Stop-StaleLaunchHelpers -MinAgeSeconds 10
                            Set-Phase 'Done'
                            Set-Status $script:UI.StatusRestored
                            $script:AutoCloseAt = (Get-Date).AddSeconds(5)
                            if ($script:CloseAfterRestore) {
                                Close-Form
                            }
                        }
                    } else {
                        Set-Phase 'Error'
                        Set-Status ($script:UI.StatusError -f $state.LastMessage)
                        [System.Windows.Forms.MessageBox]::Show($script:UI.RestoreFailed, $script:UI.Title, 'OK', 'Error') | Out-Null
                        $script:CloseAfterRestore = $false
                    }
                    return
                }
            }
            if ($script:PendingDeadline -and (Get-Date) -gt $script:PendingDeadline) {
                Set-Phase 'Error'
                Set-Status ($script:UI.StatusError -f $script:UI.RestoreFailed)
                [System.Windows.Forms.MessageBox]::Show($script:UI.RestoreFailed, $script:UI.Title, 'OK', 'Error') | Out-Null
                $script:CloseAfterRestore = $false
            }
            return
        }
    } finally {
        $script:TickBusy = $false
    }
}

try {
    . (Join-Path $PSScriptRoot 'Common.ps1')
    $script:DoEvents = $true
    $script:UI = Get-UiStrings

    $mutex = New-Object System.Threading.Mutex -ArgumentList $false, 'Local\BF3FixSessionLauncher'
    if (-not $mutex.WaitOne(0)) {
        [System.Windows.Forms.MessageBox]::Show($script:UI.AlreadyRunning, $script:UI.AlreadyRunningTitle, 'OK', 'Information') | Out-Null
        exit
    }
    $mutexAcquired = $true

    $config = Get-Config
    $script:GamePath = Find-BF3 -Config $config
    if (-not $script:GamePath) {
        $dialog = New-Object System.Windows.Forms.OpenFileDialog
        $dialog.Title = $script:UI.GameNotFoundTitle
        $dialog.Filter = 'bf3.exe|bf3.exe|All executables (*.exe)|*.exe'
        $dialog.CheckFileExists = $true
        $dialog.Multiselect = $false
        $answer = $dialog.ShowDialog()
        if ($answer -ne [System.Windows.Forms.DialogResult]::OK) {
            exit
        }
        $script:GamePath = $dialog.FileName
    }
    $script:SteamPath = Find-Steam -GamePath $script:GamePath
    $script:EaPath = Find-EA
    $newConfig = [pscustomobject][ordered]@{
        GamePath = $script:GamePath
        SteamPath = $script:SteamPath
        EaPath = $script:EaPath
    }
    Save-Config $newConfig
    Write-Log "Launcher start. Game=$($script:GamePath) Steam=$($script:SteamPath) EA=$($script:EaPath)"

    $script:State = Ensure-State

    [System.Windows.Forms.Application]::EnableVisualStyles()
    $script:Form = New-Object System.Windows.Forms.Form
    $script:Form.Text = $script:UI.Title
    $script:Form.ClientSize = New-Object System.Drawing.Size -ArgumentList 580, 340
    $script:Form.StartPosition = 'CenterScreen'
    $script:Form.FormBorderStyle = 'FixedDialog'
    $script:Form.MaximizeBox = $false
    $script:Form.MinimizeBox = $true
    $script:Form.ShowInTaskbar = $true
    $script:Form.Font = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', 9
    try {
        $script:Form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($script:GamePath)
    } catch {
    }

    $table = New-Object System.Windows.Forms.TableLayoutPanel
    $table.Dock = 'Fill'
    $table.ColumnCount = 2
    $table.RowCount = 5
    $table.Padding = New-Object System.Windows.Forms.Padding -ArgumentList 12
    $colStyle1 = New-Object -TypeName System.Windows.Forms.ColumnStyle -ArgumentList ([System.Windows.Forms.SizeType]::Percent), 50
    $colStyle2 = New-Object -TypeName System.Windows.Forms.ColumnStyle -ArgumentList ([System.Windows.Forms.SizeType]::Percent), 50
    [void]$table.ColumnStyles.Add($colStyle1)
    [void]$table.ColumnStyles.Add($colStyle2)
    [void]$table.RowStyles.Add((New-Object -TypeName System.Windows.Forms.RowStyle -ArgumentList ([System.Windows.Forms.SizeType]::Absolute), 42))
    [void]$table.RowStyles.Add((New-Object -TypeName System.Windows.Forms.RowStyle -ArgumentList ([System.Windows.Forms.SizeType]::Absolute), 58))
    [void]$table.RowStyles.Add((New-Object -TypeName System.Windows.Forms.RowStyle -ArgumentList ([System.Windows.Forms.SizeType]::Absolute), 70))
    [void]$table.RowStyles.Add((New-Object -TypeName System.Windows.Forms.RowStyle -ArgumentList ([System.Windows.Forms.SizeType]::Absolute), 46))
    [void]$table.RowStyles.Add((New-Object -TypeName System.Windows.Forms.RowStyle -ArgumentList ([System.Windows.Forms.SizeType]::Percent), 100))

    $titleLabel = New-Object System.Windows.Forms.Label
    $titleLabel.Text = $script:UI.Title
    $titleLabel.AutoSize = $false
    $titleLabel.Dock = 'Fill'
    $titleLabel.TextAlign = 'MiddleLeft'
    $titleLabel.Font = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', 16, ([System.Drawing.FontStyle]::Bold)
    $titleLabel.Margin = New-Object System.Windows.Forms.Padding -ArgumentList 4, 0, 4, 0
    $table.Controls.Add($titleLabel, 0, 0)
    $table.SetColumnSpan($titleLabel, 2)

    $subtitleLabel = New-Object System.Windows.Forms.Label
    $subtitleLabel.Text = $script:UI.Subtitle
    $subtitleLabel.AutoSize = $false
    $subtitleLabel.Dock = 'Fill'
    $subtitleLabel.TextAlign = 'TopLeft'
    $subtitleLabel.Font = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', 9
    $subtitleLabel.Margin = New-Object System.Windows.Forms.Padding -ArgumentList 4, 0, 4, 6
    $table.Controls.Add($subtitleLabel, 0, 1)
    $table.SetColumnSpan($subtitleLabel, 2)

    $script:WebButton = New-Object System.Windows.Forms.Button
    $script:WebButton.Text = $script:UI.WebButton
    $script:WebButton.Dock = 'Fill'
    $script:WebButton.Font = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', 11
    $script:WebButton.Margin = New-Object System.Windows.Forms.Padding -ArgumentList 6
    $script:WebButton.UseVisualStyleBackColor = $true
    $table.Controls.Add($script:WebButton, 0, 2)

    $script:DirectButton = New-Object System.Windows.Forms.Button
    $script:DirectButton.Text = $script:UI.DirectButton
    $script:DirectButton.Dock = 'Fill'
    $script:DirectButton.Font = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', 11
    $script:DirectButton.Margin = New-Object System.Windows.Forms.Padding -ArgumentList 6
    $script:DirectButton.UseVisualStyleBackColor = $true
    $table.Controls.Add($script:DirectButton, 1, 2)

    $script:RestoreButton = New-Object System.Windows.Forms.Button
    $script:RestoreButton.Text = $script:UI.RestoreButton
    $script:RestoreButton.Dock = 'Fill'
    $script:RestoreButton.Font = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', 9
    $script:RestoreButton.Margin = New-Object System.Windows.Forms.Padding -ArgumentList 6
    $script:RestoreButton.UseVisualStyleBackColor = $true
    $table.Controls.Add($script:RestoreButton, 0, 3)

    $script:MinimizeButton = New-Object System.Windows.Forms.Button
    $script:MinimizeButton.Text = $script:UI.MinimizeButton
    $script:MinimizeButton.Dock = 'Fill'
    $script:MinimizeButton.Font = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', 9
    $script:MinimizeButton.Margin = New-Object System.Windows.Forms.Padding -ArgumentList 6
    $script:MinimizeButton.UseVisualStyleBackColor = $true
    $table.Controls.Add($script:MinimizeButton, 1, 3)

    $script:StatusLabel = New-Object System.Windows.Forms.Label
    $script:StatusLabel.Text = $script:UI.StatusReady
    $script:StatusLabel.AutoSize = $false
    $script:StatusLabel.Dock = 'Fill'
    $script:StatusLabel.TextAlign = 'MiddleLeft'
    $script:StatusLabel.BorderStyle = 'FixedSingle'
    $script:StatusLabel.Padding = New-Object System.Windows.Forms.Padding -ArgumentList 8
    $script:StatusLabel.AutoEllipsis = $true
    $script:StatusLabel.Font = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', 9
    $script:StatusLabel.Margin = New-Object System.Windows.Forms.Padding -ArgumentList 6
    $table.Controls.Add($script:StatusLabel, 0, 4)
    $table.SetColumnSpan($script:StatusLabel, 2)

    $script:Form.Controls.Add($table)

    $script:WebButton.Add_Click({
        Start-LaunchFlow -Mode 'Web'
    })
    $script:DirectButton.Add_Click({
        Start-LaunchFlow -Mode 'Direct'
    })
    $script:RestoreButton.Add_Click({
        Request-RestoreAndExit
    })
    $script:MinimizeButton.Add_Click({
        $script:Form.WindowState = 'Minimized'
    })

    $script:Form.Add_FormClosing({
        param($sender, $e)
        if ($script:ClosingApproved) {
            return
        }
        if ($script:Phase -in @('Applying', 'Launching', 'Restoring')) {
            $e.Cancel = $true
            return
        }
        $games = Get-Process -Name 'bf3' -ErrorAction SilentlyContinue
        if ($games) {
            if ($script:Form.WindowState -eq 'Minimized') {
                $script:Form.WindowState = 'Normal'
            }
            $script:Form.Activate()
            $answer = [System.Windows.Forms.MessageBox]::Show($script:UI.CloseWhileRunning, $script:UI.CloseWhileRunningTitle, 'YesNo', 'Warning', 'Button2')
            if ($answer -ne 'Yes') {
                $e.Cancel = $true
                return
            }
            $e.Cancel = $true
            $script:CloseAfterRestore = $true
            Close-GameThenRestore
            return
        }
        $state = Read-State
        if ($state -and $state.Applied -eq $true) {
            $e.Cancel = $true
            $script:CloseAfterRestore = $true
            if (-not (Start-RestoreTask -Mode 'Exit')) {
                $script:CloseAfterRestore = $false
            }
        }
    })

    $script:Form.Add_Shown({
        try {
            $script:State = Read-State
            $games = Get-Process -Name 'bf3' -ErrorAction SilentlyContinue
            if ($games) {
                if ($script:State -and $script:State.Applied -eq $true) {
                    if (-not (Ensure-Tasks)) {
                        Set-Phase 'Error'
                        Set-Status ($script:UI.StatusError -f $script:UI.TaskMissing)
                        return
                    }
                    $script:GameSeen = $true
                    Set-Phase 'Monitoring'
                    Set-Status $script:UI.StatusMonitoring
                    $script:Form.WindowState = 'Minimized'
                    Write-Log 'Game already running; monitoring.'
                } else {
                    Set-Phase 'Error'
                    Set-Status ($script:UI.StatusError -f 'bf3.exe is already running outside the launcher.')
                    [System.Windows.Forms.MessageBox]::Show('bf3.exe is already running outside the launcher. Close it and start again.', $script:UI.Title, 'OK', 'Warning') | Out-Null
                }
                return
            }
            if ($script:State -and $script:State.Applied -eq $true) {
                if (-not (Start-RestoreTask -Mode 'Startup')) {
                    return
                }
            } else {
                Set-Phase 'Ready'
                Set-Status $script:UI.StatusReady
            }
        } catch {
            Write-Log "Startup failed: $($_.Exception.Message)"
            Set-Phase 'Error'
            Set-Status ($script:UI.StatusError -f $_.Exception.Message)
        }
    })

    Set-Phase 'Starting'
    Set-Status $script:UI.StatusReady

    $script:Timer = New-Object System.Windows.Forms.Timer
    $script:Timer.Interval = 1000
    $script:Timer.Add_Tick({
        Timer-Tick
    })
    $script:Timer.Start()

    [System.Windows.Forms.Application]::Run($script:Form)
} catch {
    Write-Log "Fatal: $($_.Exception.Message)"
    try {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Battlefield 3 Launcher', 'OK', 'Error') | Out-Null
    } catch {
    }
} finally {
    if ($mutex -and $mutexAcquired) {
        try {
            $mutex.ReleaseMutex()
        } catch {
        }
        try {
            $mutex.Dispose()
        } catch {
        }
    }
}




