<#
    Daily Time Monitor - uninstaller
    --------------------------------
    Removes the watchdog task, the parent helper task, shortcuts, the deployed
    app and the parent helper data (password hash, bonus time, logs) for one
    account. The saved timer state file is left alone; the script prints its path.

    Run it by double-clicking Uninstall.cmd (it will ask for administrator rights).

    Examples:
        Uninstall.cmd
        Uninstall.cmd -TargetUser Kaira
        Uninstall.cmd -TargetUser Kaira -Quiet
#>
[CmdletBinding()]
param(
    [string]$TargetUser,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$logPath = Join-Path $scriptDir 'Uninstall-Result.txt'
try {
    Set-Content -LiteralPath $logPath -Value ("--- Daily Time Monitor uninstall " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + " ---") -Encoding UTF8
} catch {
    $logPath = Join-Path $env:TEMP 'DailyTimeMonitor-Uninstall-Result.txt'
    Set-Content -LiteralPath $logPath -Value ("--- Daily Time Monitor uninstall " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + " ---") -Encoding UTF8
}

function Write-Log { param([string]$Message) Add-Content -LiteralPath $logPath -Value $Message -Encoding UTF8 }
function Write-Step {
    param([string]$Message, [string]$Color = 'Gray')
    Write-Host $Message -ForegroundColor $Color
    Write-Log $Message
}

# ----------------------------------------------------------------------------
# Elevate when needed
# ----------------------------------------------------------------------------
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    Write-Host 'Requesting administrator rights...' -ForegroundColor Yellow
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
    if ($TargetUser) { $argList += @('-TargetUser', ('"' + $TargetUser + '"')) }
    if ($Quiet) { $argList += @('-Quiet') }
    try {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList -Wait
    } catch {
        Write-Host ''
        Write-Host 'Administrator rights were not granted.' -ForegroundColor Red
        Write-Host 'Right-click Uninstall.cmd and choose "Run as administrator".'
        Read-Host 'Press Enter to close'
    }
    exit
}

try {
    $appRoot = Join-Path $env:PUBLIC 'Documents\DailyTimeMonitor'

    # ------------------------------------------------------------------------
    # Pick the account
    # ------------------------------------------------------------------------
    $deployed = @()
    if (Test-Path -LiteralPath $appRoot) {
        $deployed = @(Get-ChildItem -LiteralPath $appRoot -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
    }

    if (-not $TargetUser) {
        if ($deployed.Count -eq 0) {
            Write-Step ('No installed copies were found in ' + $appRoot) 'Yellow'
            exit 0
        }
        Write-Host ''
        Write-Host 'Installed copies:' -ForegroundColor Cyan
        foreach ($d in $deployed) { Write-Host ('  - ' + $d) }
        Write-Host ''
        $TargetUser = (Read-Host 'Account to uninstall').Trim()
    }
    if ([string]::IsNullOrWhiteSpace($TargetUser)) { throw 'No account was entered.' }

    $account = Get-CimInstance -ClassName Win32_UserAccount -Filter 'LocalAccount=True' |
        Where-Object { $_.Name -eq $TargetUser } | Select-Object -First 1
    $targetName = if ($account) { $account.Name } else { $TargetUser }

    $userProfile = $null
    if ($account) {
        $userProfile = Get-CimInstance -ClassName Win32_UserProfile |
            Where-Object { $_.SID -eq $account.SID } | Select-Object -First 1
    }
    $profilePath = if ($userProfile -and $userProfile.LocalPath) { $userProfile.LocalPath } else { Join-Path 'C:\Users' $targetName }

    $appDir   = Join-Path $appRoot $targetName
    $taskName = 'DailyTimeMonitor Watchdog - ' + $targetName
    $helperTaskName = 'DailyTimeMonitor Parent Helper - ' + $targetName
    $dataRoot = Join-Path $env:ProgramData 'DailyTimeMonitor'
    $toolsDir = Join-Path $dataRoot 'Tools'
    $updateDir = Join-Path $dataRoot 'Update'
    $userDataDir = Join-Path $dataRoot $targetName

    Write-Step ''
    Write-Step ('Account      : ' + $targetName) 'White'
    Write-Step ('App folder   : ' + $appDir) 'White'
    Write-Step ('Watchdog task: ' + $taskName) 'White'
    Write-Step ('Helper task  : ' + $helperTaskName) 'White'
    Write-Step ('Parent data  : ' + $userDataDir) 'White'
    Write-Step ''

    # ------------------------------------------------------------------------
    # Scheduled tasks
    # ------------------------------------------------------------------------
    $svc = New-Object -ComObject Schedule.Service
    $svc.Connect()
    $root = $svc.GetFolder('\')
    foreach ($tn in @($taskName, $helperTaskName)) {
        try {
            $root.DeleteTask($tn, 0)
            Write-Step ('Removed task: ' + $tn) 'Green'
        } catch {
            Write-Step ('Task was not registered: ' + $tn) 'Yellow'
        }
    }

    # ------------------------------------------------------------------------
    # Shortcuts
    # ------------------------------------------------------------------------
    $desktop = Join-Path $profilePath 'Desktop'
    $oneDriveDesktop = Join-Path $profilePath 'OneDrive\Desktop'
    if (-not (Test-Path -LiteralPath $desktop) -and (Test-Path -LiteralPath $oneDriveDesktop)) {
        $desktop = $oneDriveDesktop
    }
    $links = @(
        (Join-Path $desktop 'Daily Time Monitor.lnk'),
        (Join-Path $profilePath 'Start Menu\Programs\Startup\Daily Time Monitor.lnk')
    )
    foreach ($link in $links) {
        if (Test-Path -LiteralPath $link) {
            Remove-Item -LiteralPath $link -Force
            Write-Step ('Removed shortcut: ' + $link) 'Green'
        }
    }

    # ------------------------------------------------------------------------
    # Deployed app (take ownership back from the read-only ACL first)
    # ------------------------------------------------------------------------
    $htaPath = Join-Path $appDir 'DailyTimeMonitor.hta'
    try {
        $dashProcs = @(Get-CimInstance Win32_Process -Filter "Name='mshta.exe'" -ErrorAction SilentlyContinue | Where-Object {
            $_.CommandLine -and ($_.CommandLine -like ('*' + $htaPath + '*'))
        })
        foreach ($dp in $dashProcs) {
            $owner = ''
            try {
                $o = Invoke-CimMethod -InputObject $dp -MethodName GetOwner -ErrorAction Stop
                if ($o -and $o.ReturnValue -eq 0) { $owner = [string]$o.User }
            } catch { }
            if ($owner -ieq $targetName) {
                try {
                    Stop-Process -Id $dp.ProcessId -Force -ErrorAction Stop
                    Write-Step ('Stopped dashboard process: ' + $dp.ProcessId) 'Yellow'
                } catch {
                    Write-Step ('Could not stop dashboard process ' + $dp.ProcessId + ': ' + $_.Exception.Message) 'Yellow'
                }
            }
        }
        Start-Sleep -Milliseconds 300
    } catch { }

    if (Test-Path -LiteralPath $appDir) {
        $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & $icacls $appDir /grant '*S-1-5-32-544:(OI)(CI)F' /T /C 2>&1 | Out-Null
        } finally {
            $ErrorActionPreference = $old
        }
        Remove-Item -LiteralPath $appDir -Recurse -Force
        Write-Step ('Removed app folder: ' + $appDir) 'Green'
    } else {
        Write-Step ('App folder was not present: ' + $appDir) 'Yellow'
    }

    if (Test-Path -LiteralPath $appRoot) {
        $remaining = @(Get-ChildItem -LiteralPath $appRoot -Force -ErrorAction SilentlyContinue)
        if ($remaining.Count -eq 0) {
            Remove-Item -LiteralPath $appRoot -Force
            Write-Step ('Removed empty folder: ' + $appRoot) 'Green'
        }
    }

    # ------------------------------------------------------------------------
    # Parent helper data for this account (bonus, password hash, lockout, log)
    # ------------------------------------------------------------------------
    if (Test-Path -LiteralPath $userDataDir) {
        Remove-Item -LiteralPath $userDataDir -Recurse -Force
        Write-Step ('Removed parent data: ' + $userDataDir) 'Green'
    } else {
        Write-Step ('Parent data was not present: ' + $userDataDir) 'Yellow'
    }

    if (Test-Path -LiteralPath $dataRoot) {
        $otherUsers = @(Get-ChildItem -LiteralPath $dataRoot -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'Tools' -and $_.Name -ne 'Update' })
        if ($otherUsers.Count -eq 0) {
            foreach ($shared in @($toolsDir, $updateDir)) {
                if (Test-Path -LiteralPath $shared) {
                    try {
                        Remove-Item -LiteralPath $shared -Recurse -Force
                        Write-Step ('Removed shared folder: ' + $shared) 'Green'
                    } catch {
                        Write-Step ('Could not remove shared folder ' + $shared + ': ' + $_.Exception.Message) 'Yellow'
                    }
                }
            }
            if (Test-Path -LiteralPath $dataRoot) {
                $left = @(Get-ChildItem -LiteralPath $dataRoot -Force -ErrorAction SilentlyContinue)
                if ($left.Count -eq 0) { Remove-Item -LiteralPath $dataRoot -Force }
            }
        }
    }

    $statePath = Join-Path $profilePath 'AppData\Roaming\Microsoft\Windows\DailyRunTimer\state.txt'
    $stateDir = Split-Path -Parent $statePath
    if (Test-Path -LiteralPath $stateDir) {
        Write-Step ''
        Write-Step ('Saved timer state was kept: ' + $stateDir) 'Yellow'
        Write-Step 'Delete that folder if you also want to erase the recorded usage.'
    }

    Write-Step ''
    Write-Step 'Uninstall finished.' 'Green'
    Write-Step ('Log file: ' + $logPath)
} catch {
    Write-Step ''
    Write-Step ('ERROR: ' + $_.Exception.Message) 'Red'
    if ($_.ScriptStackTrace) { Write-Log $_.ScriptStackTrace }
} finally {
    if (-not $Quiet) {
        Write-Host ''
        Write-Host 'Press Enter to close this window.'
        Read-Host | Out-Null
    }
}
