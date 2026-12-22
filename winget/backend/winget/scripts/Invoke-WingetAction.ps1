<#
.SYNOPSIS
  Winget action runner executed by OCS deployment packages.

.DESCRIPTION
  Modes:
    -Mode Install      -PackageId <id>          winget install
    -Mode Upgrade      -PackageId <id>          winget upgrade <id>
    -Mode UpgradeAll                            winget upgrade --all

  Optional pre-step (-CloseProcesses "PDF24,Teams,..."): graceful close of
  each process (CloseMainWindow), wait for the grace period, then Stop-Process.

  Exit codes / semantics (mapped to the deployment Result comment):
    0    success (or already up to date -> idempotent)
    3010 reboot required
    1    winget failure (comment carries the log tail)
    2    winget unavailable on this machine

  Logs to %ProgramData%\OCSInventory\winget\logs\.

.PARAMETER CloseProcesses
  Comma-separated process names to close before the winget operation.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Install', 'Upgrade', 'UpgradeAll')]
    [string]$Mode,

    [string]$PackageId = '',

    [string]$CloseProcesses = '',

    [int]$CloseGracePeriodSeconds = 30,

    [int]$TimeoutSeconds = 1800,

    [ValidateSet('Error', 'Warning', 'Info')]
    [string]$LogLevel = 'Info'
)

$ErrorActionPreference = 'Continue'
$LogDir = Join-Path $env:ProgramData 'OCSInventory\winget\logs'
if (-not (Test-Path $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}
$LogFile = Join-Path $LogDir ("winget-action-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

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

function Test-Winget {
    try {
        $out = & winget --version 2>$null
        return ($LASTEXITCODE -eq 0 -and $out)
    } catch { return $false }
}

function Invoke-WingetCommand {
    param([string[]]$WingetArgs)
    Write-Log ("running: winget " + ($WingetArgs -join ' '))
    $output = & winget @WingetArgs 2>&1
    $code = $LASTEXITCODE
    foreach ($line in $output) { Write-Log "winget: $line" }
    return @{ Code = $code; Output = $output }
}

# --- main ----------------------------------------------------------------------
$commonArgs = @(
    '--silent',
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
if ($Mode -eq 'Install' -and $PackageId) {
    $installed = & winget list --id $PackageId --exact --disable-interactivity 2>$null
    if ($LASTEXITCODE -eq 0 -and @($installed).Count -gt 2) {
        Write-Log "package '$PackageId' already installed - nothing to do"
        Write-Output "ALREADY-INSTALLED: $PackageId"
        exit 0
    }
}

switch ($Mode) {
    'Install' {
        $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
    }
    'Upgrade' {
        $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
    }
    'UpgradeAll' {
        $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--all', '--include-unknown') + $commonArgs)
    }
}

$code = $result.Code
$comment = Get-LogTail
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
