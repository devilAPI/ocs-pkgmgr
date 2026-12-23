<#
.SYNOPSIS
  Secure the pkgmgr stage, log and state directories after script deployment.

.DESCRIPTION
  Run by the pkgmgr WIN bootstrap package after all STORE actions. The OCS
  agent commonly runs as SYSTEM or a dedicated administrator. Inherited
  BUILTIN\Users write access is removed so another local user cannot replace
  runners or tamper with logs/ownership state. The current agent identity,
  SYSTEM and Administrators receive full control; /T also repairs existing
  files. No other extension directory is touched.

  Non-Windows hosts are used only by hermetic tests: directories are created
  and the Windows ACL step is skipped with a warning.
#>
[CmdletBinding()]
param(
    [string]$StageDir = 'C:\ProgramData\OCSInventory\pkgmgr'
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($StageDir)) {
    throw 'StageDir must not be empty'
}

$logs = Join-Path $StageDir 'logs'
$state = Join-Path $StageDir 'state'
foreach ($directory in @($StageDir, $logs, $state)) {
    if (-not (Test-Path -LiteralPath $directory)) {
        $null = New-Item -ItemType Directory -Path $directory -Force -ErrorAction Stop
    }
    $item = Get-Item -LiteralPath $directory -Force -ErrorAction Stop
    if (-not $item.PSIsContainer -or $item.LinkType -or
        (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "unsafe pkgmgr directory: $directory"
    }
}

if ($env:OS -ne 'Windows_NT') {
    Write-Warning 'non-Windows test host: directory creation verified; ACL hardening skipped'
    exit 0
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
# /T repairs existing scripts/logs/state files as well as future children.
# icacls is called directly (not through Start-Process), so quoted identities
# containing spaces remain one argument on Windows PowerShell 5.1.
& icacls.exe $StageDir /inheritance:r /grant:r `
    "${identity}:(OI)(CI)F" '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' `
    /T | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "icacls failed for $StageDir with exit code $LASTEXITCODE"
}
Write-Output "pkgmgr stage/log/state ACL secured for $identity"
exit 0
