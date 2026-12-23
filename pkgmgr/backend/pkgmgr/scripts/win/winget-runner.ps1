<#
.SYNOPSIS
  Winget action runner for the OCS Inventory v3 pkgmgr extension (Windows),
  executed by OCS deployment packages.

.DESCRIPTION
  Modes:
    -Mode Install      -PackageId <id>          winget install
    -Mode Upgrade      -PackageId <id>          winget upgrade <id>
    -Mode UpgradeAll                            winget upgrade --all
    -Mode Uninstall    -PackageId <id>          winget uninstall --id <id>
    -Mode Reinstall    -PackageId <id>          winget uninstall followed by
                                               winget install

  Uninstall/Reinstall semantics:
    - Uninstall issues `winget uninstall --id <id> --silent
      --accept-source-agreements --disable-interactivity` WITHOUT --scope:
      winget matches the recorded installation, so per-user packages are
      uninstalled per-user and machine packages machine-wide.
    - Reinstall uninstalls first, then installs with the same flags as the
      Install path (incl. --scope machine with the no-scope retry).
    - Idempotency: Uninstall of a package that is not installed prints
      "ALREADY-ABSENT: <id>" and exits 0; Reinstall of a not-installed
      package skips the uninstall step and runs a plain install.

  Optional pre-step (-CloseProcesses "PDF24,Teams,..."): graceful close of
  each process (CloseMainWindow), wait for the grace period, then Stop-Process.

  Exit codes / semantics (mapped to the deployment Result comment):
    0    success (or already up to date -> idempotent)
    3010 reboot required
    1    winget failure (comment carries the log tail)
    2    winget unavailable on this machine

  This provider is winget-only: on Windows, winget is the only package
  manager it handles.

  Logs to %ProgramData%\OCSInventory\pkgmgr\logs\.

.PARAMETER CloseProcesses
  Comma-separated process names to close before the winget operation.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Install', 'Upgrade', 'UpgradeAll', 'Uninstall', 'Reinstall')]
    [string]$Mode,

    [string]$PackageId = '',

    [string]$CloseProcesses = '',

    [ValidateRange(0, 3600)]
    [int]$CloseGracePeriodSeconds = 30,

    # server-controlled: reject absurd values (0/negative would make
    # WaitForExit throw and fall back to an untimed invocation)
    [ValidateRange(30, 86400)]
    [int]$TimeoutSeconds = 1800,

    [ValidateRange(1, 3650)]
    [int]$LogRetentionDays = 30,

    [ValidateSet('Error', 'Warning', 'Info')]
    [string]$LogLevel = 'Info'
)

$ErrorActionPreference = 'Continue'

function Find-WingetExe {
    # winget (App Installer) is a per-user Store app: its execution alias is
    # not on PATH in service/SYSTEM contexts, and C:\Program Files\WindowsApps
    # cannot be enumerated even by SYSTEM. Resolve it robustly:
    # 1. PATH (interactive sessions)
    # 2. current user's LOCALAPPDATA alias
    # 3. any user profile's WindowsApps alias (exact glob, no enumeration)
    $exe = Get-Command winget.exe -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
    # per-user execution aliases (WindowsApps reparse points) cannot be
    # executed by another account - e.g. the OCS agent service running as
    # SYSTEM ("The file cannot be accessed by the system") - so prefer the
    # real package binary under WindowsApps, which every account can run.
    if (-not $exe) {
        try {
            $pkgDir = Get-ChildItem 'C:\Program Files\WindowsApps' `
                -Filter 'Microsoft.DesktopAppInstaller*_x64__*' `
                -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($pkgDir) {
                $candidate = Join-Path $pkgDir.FullName 'winget.exe'
                if (Test-Path $candidate) { $exe = $candidate }
            }
        } catch { }
    }
    if (-not $exe -and $env:LOCALAPPDATA) {
        $candidate = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path $candidate) { $exe = $candidate }
    }
    if (-not $exe) {
        try {
            $found = Get-Item 'C:\Users\*\AppData\Local\Microsoft\WindowsApps\winget.exe' `
                -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($found) { $exe = $found.FullName }
        } catch { }
    }
    return $exe
}

$script:WingetExe = Find-WingetExe

$LogDir = Join-Path $env:ProgramData 'OCSInventory\pkgmgr\logs'
if (-not (Test-Path $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}
$LogFile = Join-Path $LogDir ("winget-action-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

# purge old action logs; a purge failure must never abort the action
try {
    Get-ChildItem $LogDir -Filter 'winget-action-*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -ne $LogFile -and $_.LastWriteTime -lt (Get-Date).AddDays(-$LogRetentionDays) } |
        Remove-Item -ErrorAction SilentlyContinue
} catch { }

function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
    if ($Level -eq 'Info' -and $LogLevel -eq 'Error') { return }
    if ($Level -eq 'Info' -and $LogLevel -eq 'Warning') { return }
    $line = "{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $Level, $Message
    Add-Content -Path $LogFile -Value $line
}

function Get-LogTail {
    param([int]$Lines = 15)
    if (Test-Path $LogFile) {
        return ((Get-Content $LogFile -Tail $Lines) -join ' | ')
    }
    return ''
}

function Stop-ListedProcesses {
    param([string[]]$ProcessNames, [int]$GraceSeconds)
    foreach ($name in $ProcessNames) {
        $name = $name.Trim()
        if (-not $name) { continue }
        # Get-Process/Stop-Process -Name accept wildcards: a DB-supplied value
        # like "*" would kill every process as SYSTEM. Only plain names are
        # safe - reject anything with wildcard or other non-safe characters.
        if ($name -notmatch '^[A-Za-z0-9_. -]+$') {
            Write-Log "skipping process '$name': name contains unsafe characters (only [A-Za-z0-9_. -] allowed)" 'Warning'
            continue
        }
        $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        if ($procs.Count -eq 0) { Write-Log "process '$name' not running"; continue }
        Write-Log "closing process '$name' ($($procs.Count) instance(s))" 'Info'
        foreach ($p in $procs) {
            try {
                $null = $p.CloseMainWindow()
            } catch { }
        }
        $deadline = (Get-Date).AddSeconds($GraceSeconds)
        while ((Get-Date) -lt $deadline) {
            $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
            if ($procs.Count -eq 0) { break }
            Start-Sleep -Seconds 1
        }
        $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        if ($procs.Count -gt 0) {
            Write-Log "process '$name' did not exit gracefully, stopping" 'Warning'
            Stop-Process -Name $name -Force -ErrorAction SilentlyContinue
        }
    }
}

function Find-TableHeader {
    # winget may print warnings/prose before (or instead of) the table; the
    # header is the first line naming all expected columns. Same approach as
    # the collector's Find-TableHeader.
    param([string[]]$Lines, [string[]]$Columns)
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $misses = 0
        foreach ($col in $Columns) {
            if ($Lines[$i].IndexOf($col) -lt 0) { $misses++ }
        }
        if ($misses -eq 0) { return $i }
    }
    return -1
}

function Test-WingetIdInstalled {
    # Parses `winget list` output: the package is installed only when a DATA
    # row (after the table header) shows the exact package id in the Id
    # column. Line counting is wrong here: winget prints warnings/prose, so
    # an absent package can easily produce >= 3 lines.
    param([string[]]$Lines, [string]$Id)
    $start = Find-TableHeader -Lines $Lines -Columns @('Name', 'Id', 'Version')
    if ($start -lt 0) { return $false }
    $header = $Lines[$start]
    $idxId = $header.IndexOf('Id')
    $idxVersion = $header.IndexOf('Version')
    if ($idxId -lt 0 -or $idxVersion -lt 0 -or $idxVersion -le $idxId) { return $false }
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0) { continue }
        # skip the dashed separator row right after the header
        if ($line -match '^-+\s*$') { continue }
        if ($line.Length -le $idxId) { continue }
        $id = if ($line.Length -gt $idxVersion) {
            $line.Substring($idxId, $idxVersion - $idxId).Trim()
        } else {
            $line.Substring($idxId).Trim()
        }
        if ($id -eq $Id) { return $true }
    }
    return $false
}

function Test-Winget {
    try {
        if (-not $script:WingetExe) { return $false }
        $out = & $script:WingetExe --version 2>$null
        return ($LASTEXITCODE -eq 0 -and "$out")
    } catch { return $false }
}

function Invoke-WingetCapture {
    # Runs winget with output redirected to temp files and enforces a timeout.
    # Falls back to direct invocation when Start-Process is unavailable.
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    try {
        $outFile = [System.IO.Path]::GetTempFileName()
        $errFile = [System.IO.Path]::GetTempFileName()
        try {
            $proc = Start-Process -FilePath $script:WingetExe -ArgumentList $WingetArgs -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
            # cache the handle: without it ExitCode is null after WaitForExit
            $null = $proc.Handle
            if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
                Write-Log "winget timed out after $TimeoutSec seconds, killing process" 'Warning'
                try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
                return @{ Code = 124; Output = @("winget timed out after $TimeoutSec seconds") }
            }
            return @{ Code = $proc.ExitCode; Output = @((Get-Content $outFile -ErrorAction SilentlyContinue) + (Get-Content $errFile -ErrorAction SilentlyContinue)) }
        } finally {
            Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
        }
    } catch {
        Write-Log "process capture failed ($($_.Exception.Message)), falling back to direct invocation" 'Warning'
        $output = & $script:WingetExe @WingetArgs 2>&1
        return @{ Code = $LASTEXITCODE; Output = @($output) }
    }
}

function Invoke-WingetCommand {
    param([string[]]$WingetArgs)
    Write-Log ("running: " + $script:WingetExe + " " + ($WingetArgs -join ' '))
    $result = Invoke-WingetCapture -WingetArgs $WingetArgs -TimeoutSec $TimeoutSeconds
    foreach ($line in $result.Output) { Write-Log "winget: $line" }
    return $result
}

# --- main ----------------------------------------------------------------------
$commonArgs = @(
    '--silent',
    '--source',
    'winget',
    '--accept-package-agreements',
    '--accept-source-agreements',
    '--disable-interactivity'
)

Write-Log "=== winget action start: mode=$Mode package=$PackageId ==="

if (-not (Test-Winget)) {
    Write-Log 'winget not available on this machine' 'Error'
    Write-Output 'WINGET-UNAVAILABLE: winget is not installed on this machine'
    exit 2
}

if ($CloseProcesses) {
    $names = $CloseProcesses.Split(',')
    Stop-ListedProcesses -ProcessNames $names -GraceSeconds $CloseGracePeriodSeconds
}

# Idempotency pre-check: is the target state already present?
$packageInstalled = $false
if ($PackageId -and ($Mode -eq 'Install' -or $Mode -eq 'Uninstall' -or $Mode -eq 'Reinstall')) {
    $installed = & $script:WingetExe list --id $PackageId --exact --source winget --disable-interactivity 2>$null
    # judge the table, not the line count: winget prints warnings/prose, so
    # an absent package can look installed when only lines are counted
    if ($LASTEXITCODE -eq 0 -and (Test-WingetIdInstalled -Lines @($installed | ForEach-Object { "$_" }) -Id $PackageId)) { $packageInstalled = $true }
    if ($Mode -eq 'Install' -and $packageInstalled) {
        Write-Log "package '$PackageId' already installed - nothing to do"
        Write-Output "ALREADY-INSTALLED: $PackageId"
        exit 0
    }
    if ($Mode -eq 'Uninstall' -and -not $packageInstalled) {
        Write-Log "package '$PackageId' not installed - nothing to remove"
        Write-Output "ALREADY-ABSENT: $PackageId"
        exit 0
    }
    if ($Mode -eq 'Reinstall' -and -not $packageInstalled) {
        Write-Log "package '$PackageId' not installed - reinstall runs as a plain install"
    }
}

# winget uninstall invocation (shared by Uninstall and the Reinstall pre-step):
# no --scope - winget matches the recorded installation, so per-user packages
# are uninstalled per-user and machine packages machine-wide.
$uninstallArgs = @(
    'uninstall',
    '--id',
    $PackageId,
    '--silent',
    '--accept-source-agreements',
    '--disable-interactivity'
)

switch ($Mode) {
    'Install' {
        $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
        # per-user-only packages do not support --scope machine: retry as-is
        if ($result.Code -ne 0 -and $result.Code -ne 3010) {
            Write-Log "machine scope failed (exit $($result.Code)), retrying without --scope" 'Warning'
            $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact') + $commonArgs)
        }
    }
    'Upgrade' {
        $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
        if ($result.Code -ne 0 -and $result.Code -ne 3010) {
            Write-Log "machine scope failed (exit $($result.Code)), retrying without --scope" 'Warning'
            $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--id', $PackageId, '--exact') + $commonArgs)
        }
    }
    'UpgradeAll' {
        $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--all', '--include-unknown') + $commonArgs)
    }
    'Uninstall' {
        $result = Invoke-WingetCommand -WingetArgs $uninstallArgs
    }
    'Reinstall' {
        # uninstall first (skipped when the pre-check found nothing installed -
        # reinstall of an absent package is a plain install)
        if ($packageInstalled) {
            $uninstallResult = Invoke-WingetCommand -WingetArgs $uninstallArgs
            if ($uninstallResult.Code -ne 0 -and $uninstallResult.Code -ne 3010) {
                Write-Log "uninstall step of reinstall failed (exit $($uninstallResult.Code))" 'Error'
                Write-Output "FAILURE exit=$($uninstallResult.Code) : $(Get-LogTail)"
                exit 1
            }
            if ($uninstallResult.Code -eq 3010) {
                Write-Log 'uninstall step signalled a reboot - continuing with the install step' 'Warning'
            }
        }
        # install step: same flags as the Install path
        $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
        if ($result.Code -ne 0 -and $result.Code -ne 3010) {
            Write-Log "machine scope failed (exit $($result.Code)), retrying without --scope" 'Warning'
            $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact') + $commonArgs)
        }
    }
}

$code = $result.Code
$comment = Get-LogTail
# winget upgrade --all exits 0xffff when there is nothing to upgrade
if ($Mode -eq 'UpgradeAll' -and ($code -eq 65535 -or $code -eq -1)) {
    Write-Log 'no applicable upgrade found - already up to date'
    Write-Output "SUCCESS: no applicable upgrade (already up to date)"
    exit 0
}
if ($code -eq 0) {
    Write-Log "success"
    Write-Output "SUCCESS: $comment"
    exit 0
}
elseif ($code -eq 3010 -or $code -eq 0x80190010 -or $code -eq -1978335189) {
    Write-Log "success, reboot required" 'Warning'
    Write-Output "REBOOT-REQUIRED: $comment"
    exit 3010
}
else {
    Write-Log "failure exit=$code" 'Error'
    Write-Output "FAILURE exit=$code : $comment"
    exit 1
}
