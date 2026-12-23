<#
    Daily Time Monitor - installer
    --------------------------------
    Deploys a per-user copy of the screen-time dashboard, a protected watchdog
    scheduled task, desktop/startup shortcuts, and "require password on wake".

    Run it by double-clicking Install.cmd (it will ask for administrator rights).

    Examples:
        Install.cmd
        Install.cmd -TargetUser Kaira -Minutes 90
        Install.cmd -TargetUser Ashvath -Minutes 60 -DryRun
#>
[CmdletBinding()]
param(
    [string]$TargetUser,
    [int]$Minutes = 90,
    [switch]$DryRun,
    [switch]$NoPause,
    [switch]$CleanupLegacy
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# ----------------------------------------------------------------------------
# Logging
# ----------------------------------------------------------------------------
$logPath = Join-Path $scriptDir 'Install-Result.txt'
try {
    Set-Content -LiteralPath $logPath -Value ("--- Daily Time Monitor install " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + " ---") -Encoding UTF8
} catch {
    $logPath = Join-Path $env:TEMP 'DailyTimeMonitor-Install-Result.txt'
    Set-Content -LiteralPath $logPath -Value ("--- Daily Time Monitor install " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + " ---") -Encoding UTF8
}

function Write-Log {
    param([string]$Message)
    Add-Content -LiteralPath $logPath -Value $Message -Encoding UTF8
}

function Write-Step {
    param([string]$Message, [string]$Color = 'Gray')
    Write-Host $Message -ForegroundColor $Color
    Write-Log $Message
}

function Invoke-Native {
    # Runs a native exe without letting stderr output become a terminating error.
    param([string]$FilePath, [string[]]$Arguments)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $FilePath @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
    }
    return [pscustomobject]@{ ExitCode = $code; Output = (($lines | Out-String).Trim()) }
}

# ----------------------------------------------------------------------------
# Elevate when needed (skipped for -DryRun)
# ----------------------------------------------------------------------------
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin -and -not $DryRun) {
    if ($NoPause) {
        # Called by the updater or a script; elevation is required and nobody is here to click UAC.
        Write-Host 'Administrator rights are required to install.' -ForegroundColor Red
        exit 1
    }
    Write-Host 'Requesting administrator rights...' -ForegroundColor Yellow
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
    if ($TargetUser) { $argList += @('-TargetUser', ('"' + $TargetUser + '"')) }
    if ($PSBoundParameters.ContainsKey('Minutes')) { $argList += @('-Minutes', [string]$Minutes) }
    if ($CleanupLegacy) { $argList += @('-CleanupLegacy') }
    $childExit = 1
    try {
        $proc = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList -Wait -PassThru
        if ($proc -and $null -ne $proc.ExitCode) { $childExit = [int]$proc.ExitCode }
    } catch {
        Write-Host ''
        Write-Host 'Administrator rights were not granted.' -ForegroundColor Red
        Write-Host 'Right-click Install.cmd and choose "Run as administrator".'
        Read-Host 'Press Enter to close'
        exit 1
    }
    exit $childExit
}

$installExitCode = 0
try {
    # ------------------------------------------------------------------------
    # Ask for the target account
    # ------------------------------------------------------------------------
    $accounts = @(Get-CimInstance -ClassName Win32_UserAccount -Filter 'LocalAccount=True' |
        Where-Object { -not $_.Disabled } |
        Sort-Object Name)

    if (-not $TargetUser) {
        Write-Host ''
        Write-Host 'Windows accounts on this PC:' -ForegroundColor Cyan
        foreach ($a in $accounts) {
            Write-Host ('  - ' + $a.Name)
        }
        Write-Host ''
        $entered = Read-Host ('Account to limit [' + $env:USERNAME + ']')
        if ([string]::IsNullOrWhiteSpace($entered)) { $entered = $env:USERNAME }
        $TargetUser = $entered.Trim()
    }

    $account = $accounts | Where-Object { $_.Name -eq $TargetUser } | Select-Object -First 1
    if (-not $account) {
        throw ("The Windows account '" + $TargetUser + "' was not found on this PC. Create the account first, then run the installer again.")
    }

    $targetName = $account.Name
    $targetSid  = $account.SID

    # ------------------------------------------------------------------------
    # Ask for the daily limit
    # ------------------------------------------------------------------------
    if (-not $PSBoundParameters.ContainsKey('Minutes')) {
        $entered = Read-Host 'Daily limit in minutes [90]'
        if ([string]::IsNullOrWhiteSpace($entered)) { $entered = '90' }
        $parsed = 0
        if (-not [int]::TryParse($entered.Trim(), [ref]$parsed)) {
            throw 'The daily limit must be a whole number of minutes (for example 90).'
        }
        $Minutes = $parsed
    }
    if ($Minutes -lt 1 -or $Minutes -gt 1440) {
        throw 'The daily limit must be between 1 and 1440 minutes.'
    }

    # ------------------------------------------------------------------------
    # Resolve profile and output paths
    # ------------------------------------------------------------------------
    $userProfile = Get-CimInstance -ClassName Win32_UserProfile |
        Where-Object { $_.SID -eq $targetSid } |
        Select-Object -First 1

    if ($userProfile -and $userProfile.LocalPath) {
        $profilePath = $userProfile.LocalPath
    } else {
        $profilePath = Join-Path 'C:\Users' $targetName
    }
    if (-not (Test-Path -LiteralPath $profilePath)) {
        throw ("The profile folder for '" + $targetName + "' was not found. Log in to that account once, then run the installer again.")
    }

    $appRoot   = Join-Path $env:PUBLIC 'Documents\DailyTimeMonitor'
    $appDir    = Join-Path $appRoot $targetName
    $htaPath   = Join-Path $appDir 'DailyTimeMonitor.hta'
    $statePath = Join-Path $profilePath 'AppData\Roaming\Microsoft\Windows\DailyRunTimer\state.txt'
    $appId     = 'Daily PC Time Monitor - ' + $targetName
    $taskName  = 'DailyTimeMonitor Watchdog - ' + $targetName
    $allowedSeconds = $Minutes * 60

    $dataRoot     = Join-Path $env:ProgramData 'DailyTimeMonitor'
    $toolsDir     = Join-Path $dataRoot 'Tools'
    $userDataDir  = Join-Path $dataRoot $targetName
    $secureDir    = Join-Path $userDataDir 'secure'
    $bonusPath    = Join-Path $userDataDir 'bonus.txt'
    $helperScriptPath = Join-Path $toolsDir 'ParentHelper.ps1'
    $helperTaskName   = 'DailyTimeMonitor Parent Helper - ' + $targetName

    $versionPath = Join-Path $scriptDir 'VERSION'
    if (-not (Test-Path -LiteralPath $versionPath)) {
        throw ('Version file not found: ' + $versionPath)
    }
    $appVersion = ([IO.File]::ReadAllText($versionPath, [Text.Encoding]::UTF8)).Trim()
    if ([string]::IsNullOrWhiteSpace($appVersion)) {
        throw 'Version file is empty.'
    }
    $updateStatusPath = Join-Path $userDataDir 'update-status.txt'
    $updateDir        = Join-Path $dataRoot 'Update'

    $hh = [string][int][math]::Floor($allowedSeconds / 3600)
    $mm = [string][int][math]::Floor(($allowedSeconds % 3600) / 60)
    $ss = [string]($allowedSeconds % 60)
    $limitText = $hh.PadLeft(2, '0') + ':' + $mm.PadLeft(2, '0') + ':' + $ss.PadLeft(2, '0')

    Write-Step ''
    Write-Step ('Account      : ' + $targetName) 'White'
    Write-Step ('Version      : ' + $appVersion) 'White'
    Write-Step ('Daily limit  : ' + $Minutes + ' minutes (' + $limitText + ')') 'White'
    Write-Step ('App folder   : ' + $appDir) 'White'
    Write-Step ('Timer state  : ' + $statePath) 'White'
    Write-Step ('Watchdog task: ' + $taskName) 'White'
    Write-Step ('Parent data  : ' + $userDataDir) 'White'
    Write-Step ('Helper task  : ' + $helperTaskName) 'White'
    Write-Step ''

    # ------------------------------------------------------------------------
    # Render the HTA from the template
    # ------------------------------------------------------------------------
    $templatePath = Join-Path $scriptDir 'DailyTimeMonitor.template.hta'
    if (-not (Test-Path -LiteralPath $templatePath)) {
        throw ('Template not found: ' + $templatePath)
    }

    $html = [IO.File]::ReadAllText($templatePath, [Text.Encoding]::UTF8)
    $html = $html.Replace('@@TARGET_USER@@', $targetName)
    $html = $html.Replace('@@TARGET_STATE_PATH@@', $statePath)
    $html = $html.Replace('@@ALLOWED_SECONDS@@', [string]$allowedSeconds)
    $html = $html.Replace('@@APP_ID@@', $appId)
    $html = $html.Replace('@@BONUS_PATH@@', $bonusPath)
    $html = $html.Replace('@@HELPER_SCRIPT@@', $helperScriptPath)
    $html = $html.Replace('@@HELPER_TASK@@', $helperTaskName)
    $html = $html.Replace('@@UPDATE_STATUS_PATH@@', $updateStatusPath)
    $html = $html.Replace('@@APP_VERSION@@', $appVersion)

    if ($html -match '@@[A-Z_]+@@') {
        throw 'The template still contains placeholders after rendering. The package may be corrupted.'
    }

    $helperSource = Join-Path $scriptDir 'ParentHelper.ps1'
    if (-not (Test-Path -LiteralPath $helperSource)) {
        throw ('Helper script not found: ' + $helperSource)
    }

    if ($DryRun) {
        $buildDir = Join-Path $scriptDir 'build'
        New-Item -ItemType Directory -Path $buildDir -Force | Out-Null
        $dryPath = Join-Path $buildDir ('DailyTimeMonitor-' + $targetName + '.hta')
        [IO.File]::WriteAllText($dryPath, $html, (New-Object Text.UTF8Encoding($false)))
        Write-Step ('Dry run: wrote ' + $dryPath) 'Green'
        Write-Step 'No task, shortcut or permission changes were made.' 'Green'
        Write-Step ''
        Write-Step ('Log: ' + $logPath)
        exit 0
    }

    # ------------------------------------------------------------------------
    # Deploy files
    # ------------------------------------------------------------------------
    New-Item -ItemType Directory -Path $appDir -Force | Out-Null
    [IO.File]::WriteAllText($htaPath, $html, (New-Object Text.UTF8Encoding($false)))
    Write-Step ('Deployed app  : ' + $htaPath) 'Green'

    New-Item -ItemType Directory -Path $toolsDir -Force | Out-Null
    Copy-Item -LiteralPath $helperSource -Destination $helperScriptPath -Force
    Write-Step ('Helper script : ' + $helperScriptPath) 'Green'

    New-Item -ItemType Directory -Path $userDataDir -Force | Out-Null
    New-Item -ItemType Directory -Path $secureDir -Force | Out-Null
    New-Item -ItemType Directory -Path $updateDir -Force | Out-Null

    # ------------------------------------------------------------------------
    # Parent helper data folders (ProgramData)
    #   root/Tools    : Users read + execute, admins/SYSTEM full control
    #   <User>        : bonus.txt readable by Users, written only by the helper
    #   <User>\secure : admins/SYSTEM only (password hash, lockout state, log)
    # ------------------------------------------------------------------------
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    function Set-AclRule {
        param([string]$Path, [string[]]$Rules, [switch]$Recurse)
        $isDir = Test-Path -LiteralPath $Path -PathType Container
        $result = Invoke-Native $icacls (@($Path, '/inheritance:r', '/grant:r') + $Rules + @('/C'))
        Write-Log ('icacls ' + $Path + ' -> exit ' + $result.ExitCode)
        Write-Log $result.Output
        if ($result.ExitCode -ne 0) {
            throw ('Could not set permissions on ' + $Path)
        }
        if (-not ($Recurse -and $isDir)) { return }
        # Never use icacls /T with (OI)(CI) rules: icacls applies the same
        # inheritance-only ACEs to files and leaves them with an empty DACL
        # (nobody, not even Administrators, can read them afterwards).
        # Apply directory rules to folders and plain rules to files explicitly.
        $fileRules = @($Rules | ForEach-Object { $_ -replace '\(OI\)\(CI\)', '' })
        $dirs = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -Directory -ErrorAction SilentlyContinue)
        foreach ($d in $dirs) {
            $r = Invoke-Native $icacls (@($d.FullName, '/inheritance:r', '/grant:r') + $Rules + @('/C'))
            if ($r.ExitCode -ne 0) {
                Write-Log ('icacls folder failed: ' + $d.FullName + ' -> ' + $r.Output)
            }
        }
        $files = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue)
        foreach ($f in $files) {
            $r = Invoke-Native $icacls (@($f.FullName, '/inheritance:r', '/grant:r') + $fileRules + @('/C'))
            if ($r.ExitCode -ne 0) {
                # Repair files that already have a broken (empty) DACL, then retry.
                $null = Invoke-Native $icacls @($f.FullName, '/reset')
                $r = Invoke-Native $icacls (@($f.FullName, '/inheritance:r', '/grant:r') + $fileRules + @('/C'))
            }
            if ($r.ExitCode -ne 0) {
                Write-Log ('icacls file failed: ' + $f.FullName + ' -> ' + $r.Output)
            }
        }
    }

    Set-AclRule -Path $dataRoot -Rules @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-32-545:(OI)(CI)RX')
    Set-AclRule -Path $toolsDir -Rules @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-32-545:(OI)(CI)RX') -Recurse
    Set-AclRule -Path $helperScriptPath -Rules @('*S-1-5-18:F', '*S-1-5-32-544:F', '*S-1-5-32-545:RX')
    Set-AclRule -Path $userDataDir -Rules @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-32-545:(OI)(CI)RX')
    Set-AclRule -Path $secureDir -Rules @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F') -Recurse
    Set-AclRule -Path $updateDir -Rules @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F') -Recurse
    if (Test-Path -LiteralPath $bonusPath) {
        Set-AclRule -Path $bonusPath -Rules @('*S-1-5-18:F', '*S-1-5-32-544:F', '*S-1-5-32-545:RX')
    }
    if (Test-Path -LiteralPath $updateStatusPath) {
        Set-AclRule -Path $updateStatusPath -Rules @('*S-1-5-18:F', '*S-1-5-32-544:F', '*S-1-5-32-545:RX')
    }

    # Remove leftover update run folders (never the one this script is running from).
    try {
        $scriptDirFull = [IO.Path]::GetFullPath($scriptDir)
        foreach ($stale in @(Get-ChildItem -LiteralPath $updateDir -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'run-*' })) {
            $staleFull = [IO.Path]::GetFullPath($stale.FullName)
            if (-not $scriptDirFull.StartsWith($staleFull, [StringComparison]::OrdinalIgnoreCase)) {
                Remove-Item -LiteralPath $stale.FullName -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    } catch { }
    Write-Step 'Parent helper folders are ready (bonus is admin/SYSTEM-written, password hash is private).' 'Green'

    # ------------------------------------------------------------------------
    # Protect the app folder (read + run for Users, full control for admins)
    # ------------------------------------------------------------------------
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    $aclTargets = @(
        @{ Path = $appRoot; Folder = $true },
        @{ Path = $appDir;  Folder = $true },
        @{ Path = $htaPath; Folder = $false }
    )
    foreach ($t in $aclTargets) {
        if ($t.Folder) {
            $icaclsArgs = @($t.Path, '/inheritance:r', '/grant:r',
                '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-32-545:(OI)(CI)RX', '/C')
        } else {
            $icaclsArgs = @($t.Path, '/inheritance:r', '/grant:r',
                '*S-1-5-18:F', '*S-1-5-32-544:F', '*S-1-5-32-545:RX', '/C')
        }
        $result = Invoke-Native $icacls $icaclsArgs
        Write-Log ('icacls ' + $t.Path + ' -> exit ' + $result.ExitCode)
        Write-Log $result.Output
        if ($result.ExitCode -ne 0) {
            throw ('Could not set permissions on ' + $t.Path)
        }
    }
    Write-Step 'Protected app folder: standard users can run it but cannot edit or delete it.' 'Green'

    # ------------------------------------------------------------------------
    # Desktop and Startup shortcuts
    # ------------------------------------------------------------------------
    $desktop = Join-Path $profilePath 'Desktop'
    $oneDriveDesktop = Join-Path $profilePath 'OneDrive\Desktop'
    if (-not (Test-Path -LiteralPath $desktop) -and (Test-Path -LiteralPath $oneDriveDesktop)) {
        $desktop = $oneDriveDesktop
    }
    $startup = Join-Path $profilePath 'Start Menu\Programs\Startup'

    $wsh = New-Object -ComObject WScript.Shell
    function New-MonitorShortcut {
        param([string]$LinkPath)
        $shortcut = $wsh.CreateShortcut($LinkPath)
        $shortcut.TargetPath = (Join-Path $env:SystemRoot 'System32\mshta.exe')
        $shortcut.Arguments = '"' + $htaPath + '"'
        $shortcut.WorkingDirectory = $appDir
        $shortcut.Description = 'Daily screen time limit for ' + $targetName
        $shortcut.IconLocation = (Join-Path $env:SystemRoot 'System32\timedate.cpl') + ',0'
        $shortcut.Save()
    }

    $desktopLink = Join-Path $desktop 'Daily Time Monitor.lnk'
    New-MonitorShortcut $desktopLink
    Write-Step ('Desktop shortcut: ' + $desktopLink) 'Green'

    if (Test-Path -LiteralPath $startup) {
        $startupLink = Join-Path $startup 'Daily Time Monitor.lnk'
        New-MonitorShortcut $startupLink
        Write-Step ('Startup shortcut: ' + $startupLink) 'Green'
    } else {
        Write-Step ('Startup folder not found for ' + $targetName + '; the watchdog task will still start the app.') 'Yellow'
    }

    # ------------------------------------------------------------------------
    # Watchdog scheduled task (runs hidden, restarts the app every minute)
    # ------------------------------------------------------------------------
    $svc = New-Object -ComObject Schedule.Service
    $svc.Connect()
    $root = $svc.GetFolder('\')

    try {
        $root.DeleteTask($taskName, 0)
        Write-Step ('Removed previous task: ' + $taskName) 'Yellow'
    } catch {
        Write-Log ('No previous task to remove: ' + $_.Exception.Message)
    }

    $taskUser = $env:COMPUTERNAME + '\' + $targetName
    $task = $svc.NewTask(0)
    $task.RegistrationInfo.Author = 'Daily Time Monitor installer'
    $task.RegistrationInfo.Description = ('Admin-protected watchdog: starts the Daily Time Monitor for ' + $targetName + ' at logon and restarts it every minute if it is closed.')
    $task.Principal.UserId = $taskUser
    $task.Principal.LogonType = 3          # Interactive token: no stored password
    $task.Principal.RunLevel = 0
    $task.Settings.Enabled = $true
    $task.Settings.Hidden = $true
    $task.Settings.StartWhenAvailable = $true
    $task.Settings.DisallowStartIfOnBatteries = $false
    $task.Settings.StopIfGoingOnBatteries = $false
    $task.Settings.ExecutionTimeLimit = 'PT0S'
    $task.Settings.MultipleInstances = 2   # IgnoreNew
    $task.Settings.AllowDemandStart = $true

    $trigger = $task.Triggers.Create(9)    # Logon
    $trigger.UserId = $taskUser
    $trigger.Enabled = $true
    $trigger.Repetition.Interval = 'PT1M'
    $trigger.Repetition.StopAtDurationEnd = $false

    $action = $task.Actions.Create(0)      # Exec
    $action.Path = (Join-Path $env:SystemRoot 'System32\mshta.exe')
    $action.Arguments = '"' + $htaPath + '"'
    $action.WorkingDirectory = $appDir

    $registered = $root.RegisterTaskDefinition($taskName, $task, 6, $taskUser, $null, 3)
    Write-Step ('Watchdog task registered: ' + $registered.Path) 'Green'
    Write-Log ('Task state: ' + $registered.State)

    # Stop any existing dashboard for the target account so the newly deployed
    # copy is loaded immediately instead of waiting for the old process to exit.
    try {
        $dashProcs = @(Get-CimInstance Win32_Process -Filter "Name='mshta.exe'" -ErrorAction SilentlyContinue | Where-Object {
            $_.CommandLine -and ($_.CommandLine -like ('*' + $htaPath + '*'))
        })
        $stoppedAny = $false
        foreach ($dp in $dashProcs) {
            $owner = ''
            try {
                $o = Invoke-CimMethod -InputObject $dp -MethodName GetOwner -ErrorAction Stop
                if ($o -and $o.ReturnValue -eq 0) { $owner = [string]$o.User }
            } catch { }
            if ($owner -ieq $targetName) {
                try {
                    Stop-Process -Id $dp.ProcessId -Force -ErrorAction Stop
                    Write-Step ('Stopped previous dashboard process: ' + $dp.ProcessId) 'Yellow'
                    $stoppedAny = $true
                } catch {
                    Write-Log ('Could not stop dashboard process ' + $dp.ProcessId + ': ' + $_.Exception.Message)
                }
            }
        }
        if ($stoppedAny) { Start-Sleep -Milliseconds 500 }
    } catch {
        Write-Log ('Dashboard process cleanup error: ' + $_.Exception.Message)
    }

    # Start it now so an already-signed-in user gets the app immediately.
    $schtasks = Join-Path $env:SystemRoot 'System32\schtasks.exe'
    $runResult = Invoke-Native $schtasks @('/Run', '/TN', $taskName)
    Write-Log ('schtasks /Run -> exit ' + $runResult.ExitCode + ' ' + $runResult.Output)

    # ------------------------------------------------------------------------
    # Parent helper task: runs the password-gated bonus writer as SYSTEM.
    # It has no triggers; the app starts it on demand and only members of the
    # local Users group are allowed to start it (they still need the password).
    # ------------------------------------------------------------------------
    try {
        $root.DeleteTask($helperTaskName, 0)
        Write-Step ('Removed previous helper task: ' + $helperTaskName) 'Yellow'
    } catch {
        Write-Log ('No previous helper task to remove: ' + $_.Exception.Message)
    }

    $helperTask = $svc.NewTask(0)
    $helperTask.RegistrationInfo.Author = 'Daily Time Monitor installer'
    $helperTask.RegistrationInfo.Description = ('Admin-protected helper for Allow More Time requests for ' + $targetName + '. Runs as SYSTEM, has no triggers, and is started on demand by the app.')
    $helperTask.Principal.UserId = 'NT AUTHORITY\SYSTEM'
    $helperTask.Principal.LogonType = 5    # Service account
    $helperTask.Principal.RunLevel = 1     # Highest
    $helperTask.Settings.Enabled = $true
    $helperTask.Settings.Hidden = $true
    $helperTask.Settings.StartWhenAvailable = $true
    $helperTask.Settings.AllowDemandStart = $true
    $helperTask.Settings.DisallowStartIfOnBatteries = $false
    $helperTask.Settings.StopIfGoingOnBatteries = $false
    $helperTask.Settings.ExecutionTimeLimit = 'PT15M'
    $helperTask.Settings.MultipleInstances = 2   # IgnoreNew

    $helperAction = $helperTask.Actions.Create(0)
    $helperAction.Path = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    $helperAction.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $helperScriptPath + '" -Mode AllowDialog -TargetUser "' + $targetName + '"'
    $helperAction.WorkingDirectory = $toolsDir

    $helperSddl = 'D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;FRFX;;;BU)'
    $registeredHelper = $root.RegisterTaskDefinition($helperTaskName, $helperTask, 6, 'NT AUTHORITY\SYSTEM', $null, 5, $helperSddl)
    Write-Step ('Parent helper task registered: ' + $registeredHelper.Path) 'Green'
    Write-Log ('Helper task state: ' + $registeredHelper.State + ' | SDDL=' + $helperSddl)

    # ------------------------------------------------------------------------
    # Optional: remove the old single-user layout from an earlier install
    # (root-level DailyTimeMonitor.hta, its running mshta process, old shortcut)
    # ------------------------------------------------------------------------
    if ($CleanupLegacy) {
        $legacyHta = Join-Path $appRoot 'DailyTimeMonitor.hta'
        try {
            $legacyProcs = @(Get-CimInstance Win32_Process -Filter "Name='mshta.exe'" | Where-Object {
                $_.CommandLine -and ($_.CommandLine -like ('*' + $legacyHta + '*'))
            })
            foreach ($lp in $legacyProcs) {
                try {
                    Stop-Process -Id $lp.ProcessId -Force -ErrorAction Stop
                    Write-Step ('Stopped legacy app process: ' + $lp.ProcessId) 'Yellow'
                } catch {
                    Write-Log ('Could not stop legacy process ' + $lp.ProcessId + ': ' + $_.Exception.Message)
                }
            }
        } catch {
            Write-Log ('Legacy process cleanup error: ' + $_.Exception.Message)
        }
        if (Test-Path -LiteralPath $legacyHta) {
            try {
                Remove-Item -LiteralPath $legacyHta -Force
                Write-Step ('Removed legacy app file: ' + $legacyHta) 'Yellow'
            } catch {
                Write-Log ('Could not remove legacy file: ' + $_.Exception.Message)
            }
        }

        # Other profiles may still have shortcuts pointing at the removed legacy
        # file (for example an administrator's desktop shortcut). Point them at
        # the new per-user copy instead of leaving dead shortcuts behind.
        try {
            $profilesRoot = Split-Path -Parent $profilePath
            $candidateLinks = @()
            foreach ($prof in @(Get-ChildItem -LiteralPath $profilesRoot -Directory -Force -ErrorAction SilentlyContinue)) {
                $candidateLinks += (Join-Path $prof.FullName 'Desktop\Daily Time Monitor.lnk')
                $candidateLinks += (Join-Path $prof.FullName 'OneDrive\Desktop\Daily Time Monitor.lnk')
                $candidateLinks += (Join-Path $prof.FullName 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\Daily Time Monitor.lnk')
            }
            foreach ($lnk in $candidateLinks) {
                if (-not (Test-Path -LiteralPath $lnk)) { continue }
                try {
                    $existing = $wsh.CreateShortcut($lnk)
                    if ($existing.Arguments -like ('*' + $legacyHta + '*') -or $existing.TargetPath -like ('*' + $legacyHta + '*')) {
                        New-MonitorShortcut $lnk
                        Write-Step ('Repointed legacy shortcut: ' + $lnk) 'Yellow'
                    }
                } catch {
                    Write-Log ('Could not update shortcut ' + $lnk + ': ' + $_.Exception.Message)
                }
            }
        } catch {
            Write-Log ('Legacy shortcut cleanup error: ' + $_.Exception.Message)
        }
    }

    # ------------------------------------------------------------------------
    # Require a password when the PC wakes up
    # ------------------------------------------------------------------------
    $powercfg = Join-Path $env:SystemRoot 'System32\powercfg.exe'
    $p1 = Invoke-Native $powercfg @('/SETACVALUEINDEX', 'SCHEME_CURRENT', 'SUB_NONE', 'CONSOLELOCK', '1')
    Write-Log ('powercfg AC -> exit ' + $p1.ExitCode + ' ' + $p1.Output)
    $p2 = Invoke-Native $powercfg @('/SETDCVALUEINDEX', 'SCHEME_CURRENT', 'SUB_NONE', 'CONSOLELOCK', '1')
    Write-Log ('powercfg DC -> exit ' + $p2.ExitCode + ' ' + $p2.Output)
    $null = Invoke-Native $powercfg @('/SETACTIVE', 'SCHEME_CURRENT')
    if ($p1.ExitCode -eq 0 -and $p2.ExitCode -eq 0) {
        Write-Step 'Wake-up sign-in: enabled (Windows will ask for a password after sleep/hibernate).' 'Green'
    } else {
        Write-Step 'Wake-up sign-in: could not be changed automatically. Check Settings > Accounts > Sign-in options > "If you''ve been away, when should Windows require you to sign in again?".' 'Yellow'
    }

    # ------------------------------------------------------------------------
    # Done
    # ------------------------------------------------------------------------
    Write-Step ''
    Write-Step 'Installation finished.' 'Green'
    Write-Step ('Log file: ' + $logPath)
    Write-Step ''
    Write-Step ('Next: sign in as ' + $targetName + '. The app starts by itself, and the watchdog restarts it within a minute if it is closed.') 'Cyan'
    Write-Step ('Allow More Time: open the app, click ALLOW MORE TIME, enter minutes and the parent password.') 'Cyan'
    Write-Step ('Set the parent password from an administrator account: launch the app there and click SET / RESET PASSWORD.') 'Cyan'
} catch {
    $installExitCode = 1
    Write-Step ''
    Write-Step ('ERROR: ' + $_.Exception.Message) 'Red'
    if ($_.ScriptStackTrace) { Write-Log $_.ScriptStackTrace }
} finally {
    if (-not $DryRun -and -not $NoPause) {
        Write-Step ''
        Write-Host 'Press Enter to close this window.'
        Read-Host | Out-Null
    }
}
exit $installExitCode
