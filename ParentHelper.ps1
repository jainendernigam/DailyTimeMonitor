<#
    Daily Time Monitor - parent helper
    ----------------------------------
    Runs in three interactive modes plus two non-interactive test modes:

      AllowDialog       (started on demand by the hidden SYSTEM task when the child
                         clicks ALLOW MORE TIME in the dashboard)
                         Shows a small parent window that asks for extra minutes and
                         the parent password. Passwords are checked against a salted
                         PBKDF2 hash in the protected secure folder and, when correct,
                         the minutes are added to today's bonus.txt.

      SetPasswordDialog (started elevated after the administrator approves the Windows
                         UAC prompt from the dashboard)
                         Shows a small window that sets or resets the parent password.

      Update            (started elevated after the administrator approves the Windows
                         UAC prompt from the dashboard UPDATE button)
                         Downloads the latest package from GitHub, checks it and runs
                         the new Install.ps1. The daily limit, timer state, today's
                         extra time and parent password are preserved.

      Allow             (non-interactive, for testing) -Password <pw> -Minutes <n>
      SetPassword       (non-interactive, for testing) -Password <pw>

    The SYSTEM task runs in session 0, where no window can be shown. AllowDialog
    therefore launches a second copy of itself inside the session where the dashboard
    is running, as SYSTEM, and waits for that window to close. The parent password is
    only ever typed into that SYSTEM-owned window; it is never written to a file that
    the limited account can read.

    Installed under C:\ProgramData\DailyTimeMonitor\Tools (Users: read + execute only).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('AllowDialog', 'SetPasswordDialog', 'Allow', 'SetPassword', 'Update')]
    [string]$Mode,

    [Parameter(Mandatory = $true)]
    [string]$TargetUser,

    [string]$Password,
    [int]$Minutes = 0,
    [string]$DataRoot = (Join-Path $env:ProgramData 'DailyTimeMonitor'),

    # Testing hook: show the Allow window in this session id even when the helper
    # itself is running as SYSTEM in session 0.
    [int]$DialogSessionId = 0,
    [string]$AppMatch = 'DailyTimeMonitor.hta',

    # Testing hook: update from a local ZIP instead of downloading from GitHub.
    [string]$PackageZipPath = ''
)

$ErrorActionPreference = 'Stop'
$DefaultIterations = 60000
$MaxMinutesPerGrant = 1440
$MaxBonusSecondsPerDay = 86400
$MaxFailedAttempts = 5
$LockoutSeconds = 600
$DialogTitle = 'Daily Time Monitor'
$UpdateUrl = 'https://codeload.github.com/jainendernigam/DailyTimeMonitor/zip/refs/heads/main'

# ----------------------------------------------------------------------------
# Paths and small helpers
# ----------------------------------------------------------------------------
function Get-UserPaths {
    param([string]$Root, [string]$User)
    $userDir = Join-Path $Root $User
    [pscustomobject]@{
        Root   = $Root
        User   = $userDir
        Secure = Join-Path $userDir 'secure'
        Bonus  = Join-Path $userDir 'bonus.txt'
        Hash   = Join-Path $userDir 'secure\parent.hash'
        Log    = Join-Path $userDir 'secure\helper.log'
        Lock   = Join-Path $userDir 'secure\lockout.txt'
    }
}

function Write-HelperLog {
    param($Paths, [string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $Paths.Secure)) { return }
        $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $Message
        Add-Content -LiteralPath $Paths.Log -Value $line -Encoding UTF8
    } catch { }
}

function Format-DurationText {
    param([int]$Seconds)
    if ($Seconds -lt 0) { $Seconds = 0 }
    $h = [int][math]::Floor($Seconds / 3600)
    $m = [int][math]::Floor(($Seconds % 3600) / 60)
    $s = [int]($Seconds % 60)
    return ('{0:D2}:{1:D2}:{2:D2}' -f $h, $m, $s)
}

# ----------------------------------------------------------------------------
# Password hashing (PBKDF2-HMAC-SHA1, 16-byte salt, 32-byte key)
# ----------------------------------------------------------------------------
function New-PasswordHash {
    param([string]$Plain, [int]$Iterations = $DefaultIterations)
    $salt = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($salt) } finally { $rng.Dispose() }
    $derive = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Plain, $salt, $Iterations)
    try { $key = $derive.GetBytes(32) } finally { $derive.Dispose() }
    return 'PBKDF2$' + $Iterations + '$' + [Convert]::ToBase64String($salt) + '$' + [Convert]::ToBase64String($key)
}

function Test-PasswordHash {
    param([string]$Plain, [string]$Stored)
    try {
        $parts = $Stored.Trim().Split('$')
        if ($parts.Count -ne 4 -or $parts[0] -ne 'PBKDF2') { return $false }
        $iterations = 0
        if (-not [int]::TryParse($parts[1], [ref]$iterations) -or $iterations -lt 1000) { return $false }
        $salt = [Convert]::FromBase64String($parts[2])
        $expected = [Convert]::FromBase64String($parts[3])
        if ($expected.Length -lt 16) { return $false }
        $derive = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Plain, $salt, $iterations)
        try { $actual = $derive.GetBytes($expected.Length) } finally { $derive.Dispose() }
        if ($actual.Length -ne $expected.Length) { return $false }
        $diff = 0
        for ($i = 0; $i -lt $actual.Length; $i++) {
            $diff = $diff -bor ($actual[$i] -bxor $expected[$i])
        }
        return ($diff -eq 0)
    } catch {
        return $false
    }
}

# ----------------------------------------------------------------------------
# Lockout state (failed attempts | unix time of last failure)
# ----------------------------------------------------------------------------
function Get-LockState {
    param($Paths)
    $fails = 0
    $last = [long]0
    try {
        if (Test-Path -LiteralPath $Paths.Lock) {
            $parts = [IO.File]::ReadAllText($Paths.Lock).Trim().Split('|')
            if ($parts.Count -ge 2) {
                [void][int]::TryParse($parts[0], [ref]$fails)
                [void][long]::TryParse($parts[1], [ref]$last)
            }
        }
    } catch { }
    return [pscustomobject]@{ Fails = $fails; Last = $last }
}

function Set-LockState {
    param($Paths, [int]$Fails, [long]$NowUnix)
    try {
        [IO.File]::WriteAllText($Paths.Lock, ([string]$Fails + '|' + [string]$NowUnix), (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Clear-LockState {
    param($Paths)
    try {
        if (Test-Path -LiteralPath $Paths.Lock) { Remove-Item -LiteralPath $Paths.Lock -Force }
    } catch { }
}

# ----------------------------------------------------------------------------
# Bonus file (UTF-8, no BOM):  line 1 = yyyy-MM-dd, line 2 = extra seconds, line 3 = timestamp
# ----------------------------------------------------------------------------
function Get-TodayBonusSeconds {
    param($Paths, [string]$Today)
    $existing = 0
    try {
        if (Test-Path -LiteralPath $Paths.Bonus) {
            $lines = @([IO.File]::ReadAllLines($Paths.Bonus) | Where-Object { $_.Trim().Length -gt 0 })
            if ($lines.Count -ge 2 -and $lines[0].Trim() -eq $Today) {
                $parsed = 0
                if ([int]::TryParse($lines[1].Trim(), [ref]$parsed) -and $parsed -gt 0) { $existing = $parsed }
            }
        }
    } catch { }
    return $existing
}

function Write-BonusFile {
    param($Paths, [string]$Date, [int]$Seconds)
    $tmp = Join-Path $Paths.User ('bonus.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    $text = $Date + "`r`n" + [string]$Seconds + "`r`n" + (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss') + "`r`n"
    $utf8 = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($tmp, $text, $utf8)
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        try {
            if (Test-Path -LiteralPath $Paths.Bonus) {
                [IO.File]::Replace($tmp, $Paths.Bonus, [NullString]::Value)
            } else {
                [IO.File]::Move($tmp, $Paths.Bonus)
            }
            return
        } catch {
            Start-Sleep -Milliseconds 100
        }
    }
    try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
    [IO.File]::WriteAllText($Paths.Bonus, $text, $utf8)
}

# ----------------------------------------------------------------------------
# Core actions (shared by the dialogs and the non-interactive test modes)
# ----------------------------------------------------------------------------
function Invoke-AllowCore {
    param($Paths, [int]$Minutes, [string]$Plain)

    if ($Minutes -lt 1 -or $Minutes -gt $MaxMinutesPerGrant -or [string]::IsNullOrEmpty($Plain)) {
        return [pscustomobject]@{ Ok = $false; Code = 'BADREQUEST'; AttemptsLeft = 0; LockedFor = 0; NewBonus = 0; Added = 0 }
    }

    $nowUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $lock = Get-LockState $Paths
    if ($lock.Fails -ge $MaxFailedAttempts -and ($nowUnix - $lock.Last) -lt $LockoutSeconds) {
        $wait = [int]($LockoutSeconds - ($nowUnix - $lock.Last))
        Write-HelperLog $Paths ('ALLOW locked (minutes=' + $Minutes + ')')
        return [pscustomobject]@{ Ok = $false; Code = 'LOCKED'; AttemptsLeft = 0; LockedFor = $wait; NewBonus = 0; Added = 0 }
    }
    if (-not (Test-Path -LiteralPath $Paths.Hash)) {
        Write-HelperLog $Paths 'ALLOW rejected: no parent password set'
        return [pscustomobject]@{ Ok = $false; Code = 'NOPASSWORD'; AttemptsLeft = 0; LockedFor = 0; NewBonus = 0; Added = 0 }
    }

    $stored = [IO.File]::ReadAllText($Paths.Hash)
    if (-not (Test-PasswordHash -Plain $Plain -Stored $stored)) {
        $fails = $lock.Fails + 1
        if (($nowUnix - $lock.Last) -ge $LockoutSeconds) { $fails = 1 }
        Set-LockState -Paths $Paths -Fails $fails -NowUnix $nowUnix
        $left = $MaxFailedAttempts - $fails
        if ($left -lt 0) { $left = 0 }
        Write-HelperLog $Paths ('ALLOW bad password fails=' + $fails)
        return [pscustomobject]@{ Ok = $false; Code = 'BADPASSWORD'; AttemptsLeft = $left; LockedFor = 0; NewBonus = 0; Added = 0 }
    }

    Clear-LockState $Paths
    $today = Get-Date -Format 'yyyy-MM-dd'
    $existing = Get-TodayBonusSeconds -Paths $Paths -Today $today
    $added = $Minutes * 60
    $newBonus = $existing + $added
    if ($newBonus -gt $MaxBonusSecondsPerDay) { $newBonus = $MaxBonusSecondsPerDay }
    Write-BonusFile -Paths $Paths -Date $today -Seconds $newBonus
    $actuallyAdded = $newBonus - $existing
    Write-HelperLog $Paths ('ALLOW ok minutes=' + $Minutes + ' bonusToday=' + $newBonus)
    return [pscustomobject]@{ Ok = $true; Code = 'OK'; AttemptsLeft = 0; LockedFor = 0; NewBonus = $newBonus; Added = $actuallyAdded }
}

function Invoke-SetPasswordCore {
    param($Paths, [string]$NewPlain)

    if ([string]::IsNullOrEmpty($NewPlain) -or $NewPlain.Length -lt 4) {
        return [pscustomobject]@{ Ok = $false; Code = 'WEAK' }
    }
    if (-not (Test-Path -LiteralPath $Paths.Secure)) {
        New-Item -ItemType Directory -Path $Paths.Secure -Force | Out-Null
    }
    $hash = New-PasswordHash -Plain $NewPlain
    $tmp = Join-Path $Paths.Secure ('hash.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    [IO.File]::WriteAllText($tmp, $hash, (New-Object Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $Paths.Hash) {
        [IO.File]::Replace($tmp, $Paths.Hash, [NullString]::Value)
    } else {
        [IO.File]::Move($tmp, $Paths.Hash)
    }
    Clear-LockState $Paths
    Write-HelperLog $Paths 'SETPASSWORD ok'
    return [pscustomobject]@{ Ok = $true; Code = 'OK' }
}

# ----------------------------------------------------------------------------
# Self-update helpers (Update mode)
# ----------------------------------------------------------------------------
function Set-UpdateStatus {
    param($Paths, [string]$State, [string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $Paths.User)) { return }
        $clean = ([string]$Message).Replace("`r", ' ').Replace("`n", ' ').Trim()
        if ($clean.Length -gt 600) { $clean = $clean.Substring(0, 600) }
        $text = $State + "`r`n" + (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss') + "`r`n" + $clean + "`r`n"
        $dest = Join-Path $Paths.User 'update-status.txt'
        $tmp = Join-Path $Paths.User ('update-status.' + [Guid]::NewGuid().ToString('N') + '.tmp')
        [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $dest) {
            [IO.File]::Replace($tmp, $dest, [NullString]::Value)
        } else {
            [IO.File]::Move($tmp, $dest)
        }
    } catch { }
}

function Expand-UpdatePackage {
    param([string]$ZipPath, [string]$Destination)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $destFull = [IO.Path]::GetFullPath($Destination)
    if (-not $destFull.EndsWith('\')) { $destFull = $destFull + '\' }
    $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName.Replace('/', '\')
            if ([string]::IsNullOrEmpty($name)) { continue }
            if ($name.StartsWith('\') -or $name -match '^[A-Za-z]:') {
                throw ('Unsafe path in the update package: ' + $entry.FullName)
            }
            $target = [IO.Path]::GetFullPath((Join-Path $destFull $name))
            if (-not $target.StartsWith($destFull, [StringComparison]::OrdinalIgnoreCase)) {
                throw ('Unsafe path in the update package: ' + $entry.FullName)
            }
            if ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\')) {
                if (-not (Test-Path -LiteralPath $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
            } else {
                $parent = Split-Path -Parent $target
                if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
            }
        }
    } finally {
        $zip.Dispose()
    }
}

function Get-InstalledAllowedMinutes {
    param([string]$HtaPath)
    if (-not (Test-Path -LiteralPath $HtaPath)) {
        throw ('The installed dashboard was not found: ' + $HtaPath)
    }
    $text = [IO.File]::ReadAllText($HtaPath, [Text.Encoding]::UTF8)
    $match = [regex]::Match($text, 'allowedSeconds\s*=\s*(\d+)')
    if (-not $match.Success) {
        throw 'Could not read the daily limit from the installed dashboard.'
    }
    $seconds = 0
    if (-not [int]::TryParse($match.Groups[1].Value, [ref]$seconds) -or $seconds -lt 60) {
        throw 'The daily limit in the installed dashboard is invalid.'
    }
    $minutes = [int]($seconds / 60)
    if ($minutes -lt 1) { $minutes = 1 }
    return $minutes
}

function Invoke-UpdateMode {
    param($Paths, [string]$User, [string]$Root, [string]$LocalPackage)

    $mutex = $null
    $hasLock = $false
    $runDir = ''

    try {
        $mutexName = 'Global\DailyTimeMonitorUpdate-' + ($User -replace '[^A-Za-z0-9_.-]', '_')
        $mutex = New-Object System.Threading.Mutex($false, $mutexName)
        try {
            $hasLock = $mutex.WaitOne(0, $false)
        } catch [System.Threading.AbandonedMutexException] {
            $hasLock = $true
        }
        if (-not $hasLock) {
            Write-HelperLog $Paths 'UPDATE skipped: another update is already running'
            return 0
        }

        Set-UpdateStatus -Paths $Paths -State 'RUNNING' -Message 'Checking the installed dashboard and preparing the update...'
        Write-HelperLog $Paths 'UPDATE start'

        $htaPath = Join-Path $env:PUBLIC ('Documents\DailyTimeMonitor\' + $User + '\DailyTimeMonitor.hta')
        $minutes = Get-InstalledAllowedMinutes -HtaPath $htaPath

        $updateRoot = Join-Path $Root 'Update'
        if (-not (Test-Path -LiteralPath $updateRoot)) {
            New-Item -ItemType Directory -Path $updateRoot -Force | Out-Null
        }
        # Remove stale run folders from interrupted updates.
        try {
            foreach ($old in @(Get-ChildItem -LiteralPath $updateRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'run-*' })) {
                try { Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue } catch { }
            }
        } catch { }

        $runDir = Join-Path $updateRoot ('run-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $runDir -Force | Out-Null
        $zipPath = Join-Path $runDir 'package.zip'
        $extractDir = Join-Path $runDir 'pkg'

        if (-not [string]::IsNullOrWhiteSpace($LocalPackage)) {
            Set-UpdateStatus -Paths $Paths -State 'RUNNING' -Message 'Reading the local test package...'
            if (-not (Test-Path -LiteralPath $LocalPackage)) { throw ('Test package not found: ' + $LocalPackage) }
            Copy-Item -LiteralPath $LocalPackage -Destination $zipPath -Force
        } else {
            Set-UpdateStatus -Paths $Paths -State 'RUNNING' -Message 'Downloading the latest version from GitHub...'
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $oldProgress = $ProgressPreference
            $ProgressPreference = 'SilentlyContinue'
            try {
                Invoke-WebRequest -Uri $UpdateUrl -OutFile $zipPath -UseBasicParsing -TimeoutSec 120
            } finally {
                $ProgressPreference = $oldProgress
            }
        }

        Set-UpdateStatus -Paths $Paths -State 'RUNNING' -Message 'Checking the update package...'
        New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
        Expand-UpdatePackage -ZipPath $zipPath -Destination $extractDir

        $topDirs = @(Get-ChildItem -LiteralPath $extractDir -Directory -Force)
        if ($topDirs.Count -eq 1) { $packageRoot = $topDirs[0].FullName } else { $packageRoot = $extractDir }

        foreach ($required in @('Install.ps1', 'DailyTimeMonitor.template.hta', 'ParentHelper.ps1', 'VERSION')) {
            if (-not (Test-Path -LiteralPath (Join-Path $packageRoot $required))) {
                throw ('The update package is missing ' + $required + '.')
            }
        }
        foreach ($psFile in @('Install.ps1', 'ParentHelper.ps1')) {
            $tokens = $null
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path $packageRoot $psFile), [ref]$tokens, [ref]$errors)
            if ($errors -and $errors.Count -gt 0) {
                throw ('The update package contains an invalid ' + $psFile + '.')
            }
        }
        $newVersion = ([IO.File]::ReadAllText((Join-Path $packageRoot 'VERSION'), [Text.Encoding]::UTF8)).Trim()
        if ([string]::IsNullOrWhiteSpace($newVersion)) { throw 'The update package has no version number.' }

        Set-UpdateStatus -Paths $Paths -State 'RUNNING' -Message ('Installing version ' + $newVersion + ' (daily limit kept at ' + $minutes + ' minutes)...')
        Write-HelperLog $Paths ('UPDATE install version=' + $newVersion + ' minutes=' + $minutes)

        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $installScript = Join-Path $packageRoot 'Install.ps1'
        $stdout = Join-Path $runDir 'install-stdout.txt'
        $stderr = Join-Path $runDir 'install-stderr.txt'
        $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $installScript + '" -TargetUser "' + $User + '" -Minutes ' + [string]$minutes + ' -NoPause'
        $proc = Start-Process -FilePath $psExe -ArgumentList $argLine -WorkingDirectory $packageRoot -WindowStyle Hidden -PassThru -Wait -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        $installCode = $proc.ExitCode

        # Keep the installer log for troubleshooting before deleting the temp folder.
        $installLog = Join-Path $packageRoot 'Install-Result.txt'
        try {
            if (Test-Path -LiteralPath $installLog) {
                if (-not (Test-Path -LiteralPath $Paths.Secure)) { New-Item -ItemType Directory -Path $Paths.Secure -Force | Out-Null }
                Copy-Item -LiteralPath $installLog -Destination (Join-Path $Paths.Secure 'update-install.log') -Force
            }
        } catch { }

        if ($installCode -ne 0) {
            $logHint = Join-Path $Root ($User + '\secure\update-install.log')
            throw ('The installer failed (exit ' + $installCode + '). See ' + $logHint + ' for details.')
        }

        # Install.ps1 stops the old target dashboard and starts the new one through the watchdog task.
        Start-Sleep -Seconds 2
        $running = $false
        try {
            $procs = @(Get-CimInstance Win32_Process -Filter "Name='mshta.exe'" -ErrorAction SilentlyContinue)
            foreach ($p in $procs) {
                $cl = [string]$p.CommandLine
                if ($cl -and ($cl -like ('*' + $htaPath + '*'))) {
                    $owner = ''
                    try {
                        $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction Stop
                        if ($o -and $o.ReturnValue -eq 0) { $owner = [string]$o.User }
                    } catch { }
                    if ($owner -ieq $User) { $running = $true; break }
                }
            }
        } catch { }

        if ($running) {
            $finalMessage = 'Version ' + $newVersion + ' is installed and the dashboard was restarted.'
        } else {
            $finalMessage = 'Version ' + $newVersion + ' is installed. The dashboard will start when ' + $User + ' signs in or when the watchdog next runs.'
        }
        Set-UpdateStatus -Paths $Paths -State 'OK' -Message $finalMessage
        Write-HelperLog $Paths ('UPDATE ok version=' + $newVersion)
        return 0
    } catch {
        $errText = $_.Exception.Message
        try { Write-HelperLog $Paths ('UPDATE failed: ' + $errText) } catch { }
        try { Set-UpdateStatus -Paths $Paths -State 'ERR' -Message ('Update failed: ' + $errText) } catch { }
        return 1
    } finally {
        if ($runDir -and (Test-Path -LiteralPath $runDir)) {
            try { Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
        if ($hasLock -and $mutex) {
            try { $mutex.ReleaseMutex() } catch { }
        }
        if ($mutex) {
            try { $mutex.Dispose() } catch { }
        }
    }
}

# ----------------------------------------------------------------------------
# Parent approval window (WinForms)
# ----------------------------------------------------------------------------
function Show-AllowDialog {
    param($Paths, [string]$User)

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $clrText = [System.Drawing.Color]::FromArgb(224, 242, 254)
    $clrLabel = [System.Drawing.Color]::FromArgb(186, 230, 253)
    $clrHead = [System.Drawing.Color]::FromArgb(254, 240, 138)
    $clrInput = [System.Drawing.Color]::FromArgb(6, 18, 42)
    $clrMsg = [System.Drawing.Color]::FromArgb(199, 210, 254)
    $clrErr = [System.Drawing.Color]::FromArgb(252, 165, 165)
    $clrOk = [System.Drawing.Color]::FromArgb(134, 239, 172)

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Screen Time - Parent Approval'
    $form.ClientSize = New-Object System.Drawing.Size(444, 304)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true
    $form.ShowInTaskbar = $true
    $form.BackColor = [System.Drawing.Color]::FromArgb(11, 31, 68)
    $form.ForeColor = $clrText
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 10)

    $lblHead = New-Object System.Windows.Forms.Label
    $lblHead.Text = 'Allow more time for ' + $User
    $lblHead.Location = New-Object System.Drawing.Point(18, 14)
    $lblHead.AutoSize = $true
    $lblHead.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
    $lblHead.ForeColor = $clrHead
    $form.Controls.Add($lblHead)

    $lblSub = New-Object System.Windows.Forms.Label
    $lblSub.Text = 'Extra time is only for today and resets automatically at midnight.'
    $lblSub.Location = New-Object System.Drawing.Point(18, 44)
    $lblSub.AutoSize = $true
    $lblSub.ForeColor = $clrLabel
    $form.Controls.Add($lblSub)

    $lblMin = New-Object System.Windows.Forms.Label
    $lblMin.Text = 'EXTRA MINUTES (1 - 1440)'
    $lblMin.Location = New-Object System.Drawing.Point(18, 78)
    $lblMin.AutoSize = $true
    $lblMin.Font = New-Object System.Drawing.Font('Segoe UI', 8.5, [System.Drawing.FontStyle]::Bold)
    $lblMin.ForeColor = $clrLabel
    $form.Controls.Add($lblMin)

    $txtMin = New-Object System.Windows.Forms.TextBox
    $txtMin.Location = New-Object System.Drawing.Point(18, 98)
    $txtMin.Size = New-Object System.Drawing.Size(110, 28)
    $txtMin.MaxLength = 4
    $txtMin.Font = New-Object System.Drawing.Font('Consolas', 13)
    $txtMin.BackColor = $clrInput
    $txtMin.ForeColor = [System.Drawing.Color]::White
    $txtMin.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $form.Controls.Add($txtMin)

    $lblPw = New-Object System.Windows.Forms.Label
    $lblPw.Text = 'PARENT PASSWORD'
    $lblPw.Location = New-Object System.Drawing.Point(190, 78)
    $lblPw.AutoSize = $true
    $lblPw.Font = New-Object System.Drawing.Font('Segoe UI', 8.5, [System.Drawing.FontStyle]::Bold)
    $lblPw.ForeColor = $clrLabel
    $form.Controls.Add($lblPw)

    $txtPw = New-Object System.Windows.Forms.TextBox
    $txtPw.Location = New-Object System.Drawing.Point(190, 98)
    $txtPw.Size = New-Object System.Drawing.Size(236, 28)
    $txtPw.MaxLength = 128
    $txtPw.UseSystemPasswordChar = $true
    $txtPw.Font = New-Object System.Drawing.Font('Consolas', 13)
    $txtPw.BackColor = $clrInput
    $txtPw.ForeColor = [System.Drawing.Color]::White
    $txtPw.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $form.Controls.Add($txtPw)

    $lblMsg = New-Object System.Windows.Forms.Label
    $lblMsg.Text = ''
    $lblMsg.Location = New-Object System.Drawing.Point(18, 136)
    $lblMsg.Size = New-Object System.Drawing.Size(408, 70)
    $lblMsg.ForeColor = $clrMsg
    $lblMsg.Font = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($lblMsg)

    $lblNote = New-Object System.Windows.Forms.Label
    $lblNote.Text = 'Parent approval only - keep this password private from ' + $User + '.'
    $lblNote.Location = New-Object System.Drawing.Point(18, 224)
    $lblNote.AutoSize = $true
    $lblNote.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
    $lblNote.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
    $form.Controls.Add($lblNote)

    $btnAllow = New-Object System.Windows.Forms.Button
    $btnAllow.Text = 'ALLOW'
    $btnAllow.Location = New-Object System.Drawing.Point(192, 256)
    $btnAllow.Size = New-Object System.Drawing.Size(104, 34)
    $btnAllow.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnAllow.BackColor = [System.Drawing.Color]::FromArgb(22, 163, 74)
    $btnAllow.ForeColor = [System.Drawing.Color]::White
    $btnAllow.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(187, 247, 208)
    $btnAllow.FlatAppearance.BorderSize = 2
    $btnAllow.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($btnAllow)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'CANCEL'
    $btnCancel.Location = New-Object System.Drawing.Point(304, 256)
    $btnCancel.Size = New-Object System.Drawing.Size(122, 34)
    $btnCancel.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnCancel.BackColor = [System.Drawing.Color]::FromArgb(51, 65, 85)
    $btnCancel.ForeColor = [System.Drawing.Color]::White
    $btnCancel.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
    $btnCancel.FlatAppearance.BorderSize = 2
    $btnCancel.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnAllow
    $form.CancelButton = $btnCancel

    if (-not (Test-Path -LiteralPath $Paths.Hash)) {
        $lblMsg.ForeColor = $clrErr
        $lblMsg.Text = 'No parent password is set yet. Sign in with an administrator Windows account, open the dashboard and click SET / RESET PASSWORD first.'
        $btnAllow.Enabled = $false
        $txtMin.Enabled = $false
        $txtPw.Enabled = $false
    }

    $onAllow = {
        $lblMsg.ForeColor = $clrMsg
        $mText = $txtMin.Text.Trim()
        $plain = [string]$txtPw.Text
        $m = 0
        if (-not [int]::TryParse($mText, [ref]$m) -or $m -lt 1 -or $m -gt 1440) {
            $lblMsg.ForeColor = $clrErr
            $lblMsg.Text = 'Enter a whole number of minutes from 1 to 1440.'
            $txtMin.Focus()
            return
        }
        if ([string]::IsNullOrEmpty($plain)) {
            $lblMsg.ForeColor = $clrErr
            $lblMsg.Text = 'Enter the parent password.'
            $txtPw.Focus()
            return
        }
        try {
            $r = Invoke-AllowCore -Paths $Paths -Minutes $m -Plain $plain
        } catch {
            Write-HelperLog $Paths ('ALLOW error: ' + $_.Exception.Message)
            $lblMsg.ForeColor = $clrErr
            $lblMsg.Text = 'Could not add time because of an unexpected error. Try again.'
            return
        }
        switch ($r.Code) {
            'OK' {
                $msg = 'Added ' + (Format-DurationText ([int]$r.Added)) + ' for today.' + "`r`n`r`n" + $User + ' now has ' + (Format-DurationText ([int]$r.NewBonus)) + ' of extra time today. It resets at midnight.'
                [System.Windows.Forms.MessageBox]::Show($form, $msg, 'Time Added', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
                $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
                $form.Close()
            }
            'BADPASSWORD' {
                $txtPw.Text = ''
                $lblMsg.ForeColor = $clrErr
                if ([int]$r.AttemptsLeft -le 0) {
                    $lblMsg.Text = 'Incorrect parent password. Too many wrong attempts - wait 10 minutes before trying again, or reset the password from an administrator account.'
                } else {
                    $lblMsg.Text = 'Incorrect parent password. ' + [string]$r.AttemptsLeft + ' attempt(s) left before a 10-minute lock.'
                }
                $txtPw.Focus()
            }
            'LOCKED' {
                $txtPw.Text = ''
                $mins = [int][math]::Ceiling([double]$r.LockedFor / 60.0)
                if ($mins -lt 1) { $mins = 1 }
                $lblMsg.ForeColor = $clrErr
                $lblMsg.Text = 'Too many wrong attempts. Try again in about ' + [string]$mins + ' minute(s), or reset the password from an administrator account.'
                $txtPw.Focus()
            }
            'NOPASSWORD' {
                $lblMsg.ForeColor = $clrErr
                $lblMsg.Text = 'No parent password is set yet. An administrator must open the dashboard and click SET / RESET PASSWORD first.'
                $btnAllow.Enabled = $false
                $txtMin.Enabled = $false
                $txtPw.Enabled = $false
            }
            'BADREQUEST' {
                $lblMsg.ForeColor = $clrErr
                $lblMsg.Text = 'Enter minutes from 1 to 1440 and the parent password.'
            }
            default {
                $lblMsg.ForeColor = $clrErr
                $lblMsg.Text = 'Could not add time (' + $r.Code + '). Try again.'
            }
        }
    }.GetNewClosure()

    $onCancel = {
        $plain = ''
        $lblMsg.Text = ''
        $txtPw.Text = ''
        $form.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $form.Close()
    }.GetNewClosure()

    $btnAllow.Add_Click($onAllow)
    $btnCancel.Add_Click($onCancel)
    $form.AcceptButton = $btnAllow
    $form.CancelButton = $btnCancel
    $form.Add_Shown({ $form.Activate(); $txtMin.Focus() }.GetNewClosure())

    [void]$form.ShowDialog()
    $form.Dispose()
}

# ----------------------------------------------------------------------------
# Set / Reset parent password window (WinForms)
# ----------------------------------------------------------------------------
function Show-SetPasswordDialog {
    param($Paths, [string]$User)

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $clrText = [System.Drawing.Color]::FromArgb(224, 242, 254)
    $clrLabel = [System.Drawing.Color]::FromArgb(186, 230, 253)
    $clrHead = [System.Drawing.Color]::FromArgb(254, 240, 138)
    $clrInput = [System.Drawing.Color]::FromArgb(6, 18, 42)
    $clrMsg = [System.Drawing.Color]::FromArgb(199, 210, 254)
    $clrErr = [System.Drawing.Color]::FromArgb(252, 165, 165)

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Screen Time - Set Parent Password'
    $form.ClientSize = New-Object System.Drawing.Size(436, 300)
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true
    $form.ShowInTaskbar = $true
    $form.BackColor = [System.Drawing.Color]::FromArgb(11, 31, 68)
    $form.ForeColor = $clrText
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 10)

    $lblHead = New-Object System.Windows.Forms.Label
    $lblHead.Text = 'Set / Reset Parent Password'
    $lblHead.Location = New-Object System.Drawing.Point(18, 14)
    $lblHead.AutoSize = $true
    $lblHead.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
    $lblHead.ForeColor = $clrHead
    $form.Controls.Add($lblHead)

    $lblSub = New-Object System.Windows.Forms.Label
    $lblSub.Text = 'Administrator only. This password unlocks ALLOW MORE TIME for ' + $User + '.'
    $lblSub.Location = New-Object System.Drawing.Point(18, 44)
    $lblSub.Size = New-Object System.Drawing.Size(400, 36)
    $lblSub.ForeColor = $clrLabel
    $form.Controls.Add($lblSub)

    $lblNew = New-Object System.Windows.Forms.Label
    $lblNew.Text = 'NEW PARENT PASSWORD (at least 4 characters)'
    $lblNew.Location = New-Object System.Drawing.Point(18, 88)
    $lblNew.AutoSize = $true
    $lblNew.Font = New-Object System.Drawing.Font('Segoe UI', 8.5, [System.Drawing.FontStyle]::Bold)
    $lblNew.ForeColor = $clrLabel
    $form.Controls.Add($lblNew)

    $txtNew = New-Object System.Windows.Forms.TextBox
    $txtNew.Location = New-Object System.Drawing.Point(18, 108)
    $txtNew.Size = New-Object System.Drawing.Size(400, 28)
    $txtNew.MaxLength = 128
    $txtNew.UseSystemPasswordChar = $true
    $txtNew.Font = New-Object System.Drawing.Font('Consolas', 13)
    $txtNew.BackColor = $clrInput
    $txtNew.ForeColor = [System.Drawing.Color]::White
    $txtNew.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $form.Controls.Add($txtNew)

    $lblConfirm = New-Object System.Windows.Forms.Label
    $lblConfirm.Text = 'CONFIRM NEW PASSWORD'
    $lblConfirm.Location = New-Object System.Drawing.Point(18, 148)
    $lblConfirm.AutoSize = $true
    $lblConfirm.Font = New-Object System.Drawing.Font('Segoe UI', 8.5, [System.Drawing.FontStyle]::Bold)
    $lblConfirm.ForeColor = $clrLabel
    $form.Controls.Add($lblConfirm)

    $txtConfirm = New-Object System.Windows.Forms.TextBox
    $txtConfirm.Location = New-Object System.Drawing.Point(18, 168)
    $txtConfirm.Size = New-Object System.Drawing.Size(400, 28)
    $txtConfirm.MaxLength = 128
    $txtConfirm.UseSystemPasswordChar = $true
    $txtConfirm.Font = New-Object System.Drawing.Font('Consolas', 13)
    $txtConfirm.BackColor = $clrInput
    $txtConfirm.ForeColor = [System.Drawing.Color]::White
    $txtConfirm.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $form.Controls.Add($txtConfirm)

    $lblMsg = New-Object System.Windows.Forms.Label
    $lblMsg.Text = ''
    $lblMsg.Location = New-Object System.Drawing.Point(18, 204)
    $lblMsg.Size = New-Object System.Drawing.Size(400, 40)
    $lblMsg.ForeColor = $clrMsg
    $lblMsg.Font = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($lblMsg)

    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = 'SAVE PASSWORD'
    $btnSave.Location = New-Object System.Drawing.Point(166, 252)
    $btnSave.Size = New-Object System.Drawing.Size(150, 34)
    $btnSave.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnSave.BackColor = [System.Drawing.Color]::FromArgb(29, 78, 216)
    $btnSave.ForeColor = [System.Drawing.Color]::White
    $btnSave.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(147, 197, 253)
    $btnSave.FlatAppearance.BorderSize = 2
    $btnSave.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($btnSave)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'CANCEL'
    $btnCancel.Location = New-Object System.Drawing.Point(324, 252)
    $btnCancel.Size = New-Object System.Drawing.Size(94, 34)
    $btnCancel.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnCancel.BackColor = [System.Drawing.Color]::FromArgb(51, 65, 85)
    $btnCancel.ForeColor = [System.Drawing.Color]::White
    $btnCancel.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
    $btnCancel.FlatAppearance.BorderSize = 2
    $btnCancel.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($btnCancel)

    $onSave = {
        $lblMsg.ForeColor = $clrMsg
        $p1 = [string]$txtNew.Text
        $p2 = [string]$txtConfirm.Text
        if ($p1.Length -lt 4) {
            $lblMsg.ForeColor = $clrErr
            $lblMsg.Text = 'Password must be at least 4 characters.'
            $txtNew.Focus()
            return
        }
        if ($p1 -cne $p2) {
            $lblMsg.ForeColor = $clrErr
            $lblMsg.Text = 'The two passwords do not match.'
            $txtConfirm.Text = ''
            $txtConfirm.Focus()
            return
        }
        try {
            $r = Invoke-SetPasswordCore -Paths $Paths -NewPlain $p1
        } catch {
            Write-HelperLog $Paths ('SETPASSWORD error: ' + $_.Exception.Message)
            $lblMsg.ForeColor = $clrErr
            $lblMsg.Text = 'Could not save the password. Run the installer again.'
            return
        }
        if ($r.Ok) {
            $msg = 'Parent password saved.' + "`r`n`r`n" + 'Use it with ALLOW MORE TIME for ' + $User + '. Extra time granted with it lasts for today only.'
            [System.Windows.Forms.MessageBox]::Show($form, $msg, 'Password Saved', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
            $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $form.Close()
        } else {
            $lblMsg.ForeColor = $clrErr
            $lblMsg.Text = 'Password must be at least 4 characters.'
            $txtNew.Focus()
        }
    }.GetNewClosure()

    $onCancel = {
        $lblMsg.Text = ''
        $txtNew.Text = ''
        $txtConfirm.Text = ''
        $form.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $form.Close()
    }.GetNewClosure()

    $btnSave.Add_Click($onSave)
    $btnCancel.Add_Click($onCancel)
    $form.AcceptButton = $btnSave
    $form.CancelButton = $btnCancel
    $form.Add_Shown({ $form.Activate(); $txtNew.Focus() }.GetNewClosure())

    [void]$form.ShowDialog()
    $form.Dispose()
}

# ----------------------------------------------------------------------------
# Launch a window as SYSTEM inside the session where the dashboard is running
# ----------------------------------------------------------------------------
function Initialize-SessionLauncher {
    if ('Dtm.SessionLauncher' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace Dtm {
    public static class SessionLauncher {
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr ProcessHandle, uint DesiredAccess, out IntPtr TokenHandle);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool DuplicateTokenEx(IntPtr hExistingToken, uint dwDesiredAccess, IntPtr lpTokenAttributes, int ImpersonationLevel, int TokenType, out IntPtr phNewToken);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool SetTokenInformation(IntPtr TokenHandle, int TokenInformationClass, ref uint TokenInformation, int TokenInformationLength);

        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CreateProcessAsUserW(IntPtr hToken, string lpApplicationName, string lpCommandLine, IntPtr lpProcessAttributes, IntPtr lpThreadAttributes, bool bInheritHandles, uint dwCreationFlags, IntPtr lpEnvironment, string lpCurrentDirectory, ref STARTUPINFO lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);

        [DllImport("kernel32.dll")]
        private static extern uint WTSGetActiveConsoleSessionId();

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct STARTUPINFO {
            public int cb;
            public string lpReserved;
            public string lpDesktop;
            public string lpTitle;
            public int dwX;
            public int dwY;
            public int dwXSize;
            public int dwYSize;
            public int dwXCountChars;
            public int dwYCountChars;
            public int dwFillAttribute;
            public int dwFlags;
            public short wShowWindow;
            public short cbReserved2;
            public IntPtr lpReserved2;
            public IntPtr hStdInput;
            public IntPtr hStdOutput;
            public IntPtr hStdError;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_INFORMATION {
            public IntPtr hProcess;
            public IntPtr hThread;
            public int dwProcessId;
            public int dwThreadId;
        }

        public static int ActiveConsoleSessionId() {
            return (int)WTSGetActiveConsoleSessionId();
        }

        public static int Launch(int sessionId, string commandLine, string workingDirectory) {
            IntPtr hToken = IntPtr.Zero;
            IntPtr hDup = IntPtr.Zero;
            try {
                uint access = 0x0001 | 0x0002 | 0x0008 | 0x0100; // ASSIGN_PRIMARY | DUPLICATE | QUERY | ADJUST_SESSIONID
                if (!OpenProcessToken(GetCurrentProcess(), access, out hToken)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "OpenProcessToken failed");
                }
                if (!DuplicateTokenEx(hToken, 0x02000000, IntPtr.Zero, 2, 1, out hDup)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "DuplicateTokenEx failed");
                }
                uint sid = (uint)sessionId;
                if (!SetTokenInformation(hDup, 12, ref sid, 4)) { // TokenSessionId
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "SetTokenInformation(TokenSessionId) failed");
                }
                STARTUPINFO si = new STARTUPINFO();
                si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
                si.lpDesktop = "winsta0\\default";
                PROCESS_INFORMATION pi;
                uint flags = 0x08000000; // CREATE_NO_WINDOW
                if (!CreateProcessAsUserW(hDup, null, commandLine, IntPtr.Zero, IntPtr.Zero, false, flags, IntPtr.Zero, workingDirectory, ref si, out pi)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateProcessAsUser failed");
                }
                CloseHandle(pi.hThread);
                CloseHandle(pi.hProcess);
                return pi.dwProcessId;
            } finally {
                if (hDup != IntPtr.Zero) { CloseHandle(hDup); }
                if (hToken != IntPtr.Zero) { CloseHandle(hToken); }
            }
        }
    }
}
'@
}

function Get-DashboardSessionId {
    param([string]$User, [string]$AppMatch)
    $candidates = @()
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='mshta.exe'" -ErrorAction SilentlyContinue)
        foreach ($p in $procs) {
            $cl = [string]$p.CommandLine
            if ($cl -and ($cl -like ('*' + $AppMatch + '*'))) {
                $owner = ''
                try {
                    $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction Stop
                    if ($o -and $o.ReturnValue -eq 0) { $owner = [string]$o.User }
                } catch { }
                $candidates += [pscustomobject]@{ SessionId = [int]$p.SessionId; Owner = $owner; IsTarget = ($owner -ieq $User) }
            }
        }
    } catch { }
    # Prefer a dashboard running on the active console desktop; then one owned by the
    # limited account; then any matching dashboard. Fall back to the console session.
    $consoleSession = [Dtm.SessionLauncher]::ActiveConsoleSessionId()
    $pick = $candidates | Where-Object { $_.SessionId -eq $consoleSession } | Select-Object -First 1
    if (-not $pick) { $pick = $candidates | Where-Object { $_.IsTarget } | Select-Object -First 1 }
    if (-not $pick) { $pick = $candidates | Select-Object -First 1 }
    if ($pick) { return [int]$pick.SessionId }
    return $consoleSession
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
$exitCode = 0
$paths = Get-UserPaths -Root $DataRoot -User $TargetUser

try {
    switch ($Mode) {
        'Allow' {
            $r = Invoke-AllowCore -Paths $paths -Minutes $Minutes -Plain ([string]$Password)
            if ($r.Ok) {
                Write-Output ('OK|' + $r.NewBonus + '|' + $r.Added)
            } else {
                Write-Output ('ERR|' + $r.Code)
                $exitCode = 2
            }
        }
        'SetPassword' {
            $r = Invoke-SetPasswordCore -Paths $paths -NewPlain ([string]$Password)
            if ($r.Ok) { Write-Output 'OK' } else { Write-Output ('ERR|' + $r.Code); $exitCode = 2 }
        }
        'Update' {
            $exitCode = Invoke-UpdateMode -Paths $paths -User $TargetUser -Root $DataRoot -LocalPackage ([string]$PackageZipPath)
        }
        'SetPasswordDialog' {
            if (-not (Test-Path -LiteralPath $paths.User)) {
                [void][System.Windows.Forms.MessageBox]::Show('The parent helper is not set up for ' + $TargetUser + '. Run the installer again.', $DialogTitle, 'OK', 'Error')
                $exitCode = 1
            } else {
                Show-SetPasswordDialog -Paths $paths -User $TargetUser
            }
        }
        'AllowDialog' {
            if (-not (Test-Path -LiteralPath $paths.User)) { exit 0 }
            Initialize-SessionLauncher
            $currentSession = [int](Get-Process -Id $PID).SessionId
            $targetSession = $DialogSessionId
            if ($targetSession -le 0) { $targetSession = Get-DashboardSessionId -User $TargetUser -AppMatch $AppMatch }

            if ($currentSession -eq 0 -and $targetSession -gt 0 -and $targetSession -ne $currentSession) {
                # SYSTEM task in session 0: open the window inside the user's session and stay alive
                # until it closes, so IgnoreNew on the task prevents a pile-up of windows.
                $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $scriptPath = $PSCommandPath
                $cmd = '"' + $psExe + '" -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $scriptPath + '" -Mode AllowDialog -TargetUser "' + $TargetUser + '" -DataRoot "' + $DataRoot + '" -DialogSessionId ' + $targetSession + ' -AppMatch "' + $AppMatch + '"'
                $childPid = [Dtm.SessionLauncher]::Launch($targetSession, $cmd, (Split-Path -Parent $scriptPath))
                Write-HelperLog $paths ('ALLOW window opened in session ' + $targetSession + ' pid=' + $childPid)
                try { Wait-Process -Id $childPid -ErrorAction Stop } catch { }
            } else {
                Show-AllowDialog -Paths $paths -User $TargetUser
            }
        }
    }
} catch {
    $errText = $_.Exception.Message
    try { Write-HelperLog $paths ('ERROR mode=' + $Mode + ': ' + $errText) } catch { }
    if ($Mode -eq 'Update') {
        try { Set-UpdateStatus -Paths $paths -State 'ERR' -Message ('Update failed: ' + $errText) } catch { }
    }
    if ($Mode -eq 'AllowDialog' -or $Mode -eq 'SetPasswordDialog') {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [void][System.Windows.Forms.MessageBox]::Show('Daily Time Monitor helper error: ' + $errText, $DialogTitle, 'OK', 'Error')
        } catch { }
    } else {
        Write-Output ('ERR|' + $errText)
    }
    $exitCode = 1
}
exit $exitCode
