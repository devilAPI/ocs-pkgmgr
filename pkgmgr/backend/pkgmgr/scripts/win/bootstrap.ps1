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
        # A fresh directory inherits C:\ProgramData's ACEs, which grant
        # BUILTIN\Users create rights on subfolders - the collectors refuse to
        # log into such a directory ("unsafe write ACE for SID S-1-5-32-545")
        # and would report no package data at all.  Harden every directory we
        # create, with SIDs rather than localized group names.
        try {
            $grants = @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
            $currentSid = "$([Security.Principal.WindowsIdentity]::GetCurrent().User)"
            if ($currentSid -notmatch '^(S-1-5-18|S-1-5-32-544)$') {
                $grants += "*$($currentSid):(OI)(CI)M"
            }
            $icaclsArgs = @($directory, '/inheritance:r', '/T', '/C')
            foreach ($grant in $grants) {
                $icaclsArgs += '/grant:r'
                $icaclsArgs += $grant
            }
            $null = & icacls @icaclsArgs 2>&1
        } catch {
            Write-Warning "could not harden ${directory}: $($_.Exception.Message)"
        }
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

function Get-PkgMgrTree {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.LinkType -or (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "reparse point refused: $Path"
    }
    Write-Output $item
    if ($item.PSIsContainer) {
        foreach ($child in [System.IO.Directory]::GetFileSystemEntries($Path)) {
            Get-PkgMgrTree -Path $child
        }
    }
}

function Set-PkgMgrAcl {
    param([System.IO.FileSystemInfo]$Item, [string]$AgentIdentity)
    if ($Item.PSIsContainer) {
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $inheritance = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
            [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    } else {
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $inheritance = [System.Security.AccessControl.InheritanceFlags]::None
    }
    # Explicitly replace inherited rules on every object. This avoids the
    # Windows icacls /T + /inheritance:r behavior that can leave child files
    # with an empty DACL. New children of directories inherit these rules.
    $acl.SetAccessRuleProtection($true, $false)
    $identities = @(
        (New-Object System.Security.Principal.NTAccount($AgentIdentity)),
        (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')),
        (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544'))
    )
    foreach ($principal in $identities) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $principal,
            [System.Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance,
            [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow
        )
        $acl.SetAccessRule($rule)
    }
    $Item.SetAccessControl($acl)
}

# Enumerate and validate the complete tree before changing any ACL.
$items = @(Get-PkgMgrTree -Path $StageDir)
foreach ($item in $items) {
    Set-PkgMgrAcl -Item $item -AgentIdentity $identity
}
Write-Output "pkgmgr stage/log/state ACL secured for $identity ($($items.Count) objects)"
exit 0
