<#
.SYNOPSIS
  Repository registration script for the OCS Inventory v3 pkgmgr extension
  (Windows), executed by OCS deployment packages.

.DESCRIPTION
  A deployment package STOREs this script at
  C:\ProgramData\OCSInventory\pkgmgr\ together with a repository definition
  JSON (pkgmgr-repo-<name>.json) and EXECs it:

    powershell -ExecutionPolicy Bypass -File repo-add.ps1 -DefFile <def.json>

  Definition JSON (same keys on both OS):
    {"name": "myrepo", "manager": "winget", "url": "https://...",
     "key_url": "", "suite": "", "components": "", "extra_args": "",
     "override": false}

  override (boolean, default false): when the winget source already
  exists, the script leaves it untouched and exits 0 ("already
  registered"). With override=true the source is re-registered via
  'winget source update'. Machine-specific or hand-set-up sources are
  never removed.

  Registers a winget source when it does not exist yet:
    winget source add --name <name> --arg <url> --accept-source-agreements
  When the source already exists, the default is to LEAVE IT UNTOUCHED
  (exit 0); with "override": true in the definition it is updated:
    winget source update --name <name> --arg <url>
  The URL is passed as the --arg value ALONE (it is validated to contain no
  whitespace, no leading dash and no quotes, so the unquoted ArgumentList
  join in Start-Process cannot split or inject tokens). extra_args is NOT
  supported on the winget path (arbitrary winget argument injection): it
  is logged as ignored when present.

  Logs to %ProgramData%\OCSInventory\pkgmgr\logs\repo-add-<timestamp>.log
  (env PKG_LOG_DIR overrides the log directory - used by the fixture tests).

  Exit codes (hard contract, aligned with repo-add.sh on Linux):
    0  success (source registered or updated)
    1  failure (winget unavailable / winget command failed)
    2  bad input (missing definition file, bad JSON, unsafe name,
       manager is not winget, missing/unsafe url)

  PowerShell 5.1 compatible.
#>

[CmdletBinding()]
param(
    [string]$DefFile = ''
)

$ErrorActionPreference = 'Continue'

# ------------------------------------------------------------------- logging
$LogDir = $env:PKG_LOG_DIR
if (-not $LogDir) {
    $base = $env:ProgramData
    if (-not $base) { $base = [System.IO.Path]::GetTempPath() }
    $LogDir = Join-Path (Join-Path (Join-Path $base 'OCSInventory') 'pkgmgr') 'logs'
}
if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}
$LogFile = Join-Path $LogDir ('repo-add-{0:yyyyMMdd-HHmmss}.log' -f (Get-Date))

function Write-Log {
    param([string]$Message)
    $line = "{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $Message
    Add-Content -Path $LogFile -Value $line
}

function Exit-BadInput {
    param([string]$Reason)
    Write-Log "FAILURE (bad input): $Reason"
    exit 2
}

Write-Log '=== pkgmgr repo-add start ==='

# ------------------------------------------------------- definition parsing
$DefPath = "$DefFile".Trim()
if (-not $DefPath -or -not (Test-Path -LiteralPath $DefPath)) {
    Exit-BadInput "definition file not found: '$DefFile'"
}

$definition = $null
try {
    $raw = Get-Content -LiteralPath $DefPath -Raw -ErrorAction Stop
    $definition = $raw | ConvertFrom-Json -ErrorAction Stop
} catch {
    Exit-BadInput ("definition file is not valid JSON: " + $_.Exception.Message)
}
if ($null -eq $definition) {
    Exit-BadInput 'definition file is empty'
}

$Name = [string]$definition.name
$Manager = [string]$definition.manager
$Url = ([string]$definition.url).Trim()
$ExtraArgs = ([string]$definition.extra_args).Trim()
$Override = $false
if ($definition.PSObject.Properties['override'] -and $definition.override) {
    $Override = $true
}

# the name is used in winget source registration: only [A-Za-z0-9._-]
if ($Name -notmatch '^[A-Za-z0-9._-]+$') {
    Exit-BadInput "unsafe repository name '$Name' (only [A-Za-z0-9._-] allowed)"
}
if ($Manager -ne 'winget') {
    Exit-BadInput "unsupported manager '$Manager' (Windows supports winget only)"
}
if (-not $Url) {
    Exit-BadInput 'repository url is missing'
}
# the URL goes into the winget --arg value, which Start-Process joins into
# the command line WITHOUT quoting: whitespace would split tokens, a leading
# dash would read as a winget option, quotes would break the join. Reject
# all three up front (same idea as the name validation above).
if ($Url -match '\s' -or $Url.StartsWith('-') -or $Url -match '["'']') {
    Exit-BadInput "unsafe repository url '$Url' (no whitespace, no leading dash, no quotes)"
}
# extra_args is NOT supported on the winget path: appending it to --arg (or
# to the winget argument list) would allow arbitrary winget argument
# injection from server-controlled data.
if ($ExtraArgs) {
    Write-Log "extra_args ignored for winget"
}
$SourceArg = $Url

Write-Log "name=$Name manager=$Manager arg=$SourceArg"

# ------------------------------------------------------------- winget calls
function Find-WingetExe {
    # winget (App Installer) is a per-user Store app: its execution alias is
    # not on PATH in service/SYSTEM contexts. Resolve it robustly:
    # 1. PATH, 2. WindowsApps package dir, 3. per-user aliases
    $exe = Get-Command 'winget.exe' -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $exe) {
        try {
            $pkgDir = Get-ChildItem 'C:\Program Files\WindowsApps' `
                -Filter 'Microsoft.DesktopAppInstaller*_x64__*' `
                -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($pkgDir) {
                $candidate = Join-Path $pkgDir.FullName 'winget.exe'
                if (Test-Path -LiteralPath $candidate) { $exe = $candidate }
            }
        } catch { }
    }
    if (-not $exe -and $env:LOCALAPPDATA) {
        $candidate = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path -LiteralPath $candidate) { $exe = $candidate }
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

function Invoke-WingetBounded {
    # winget under a timeout; output captured for the log. Falls back to
    # direct invocation when Start-Process is unavailable.
    param([string[]]$WingetArgs, [int]$TimeoutSec = 120)
    try {
        $outFile = [System.IO.Path]::GetTempFileName()
        $errFile = [System.IO.Path]::GetTempFileName()
        try {
            $proc = Start-Process -FilePath $script:WingetExe -ArgumentList $WingetArgs `
                -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
            $null = $proc.Handle
            if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
                Write-Log "winget timed out after $TimeoutSec seconds, killing process"
                try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
                return @{ Code = 124; Output = @("winget timed out after $TimeoutSec seconds") }
            }
            return @{
                Code = $proc.ExitCode
                Output = @((Get-Content $outFile -ErrorAction SilentlyContinue) + (Get-Content $errFile -ErrorAction SilentlyContinue))
            }
        } finally {
            Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
        }
    } catch {
        Write-Log ("process capture failed (" + $_.Exception.Message + "), falling back to direct invocation")
        $output = & $script:WingetExe @WingetArgs 2>&1
        return @{ Code = $LASTEXITCODE; Output = @($output) }
    }
}

if (-not $script:WingetExe) {
    Write-Log 'FAILURE: winget not found on this machine'
    exit 1
}

# --------------------------------------------------------------------- main
$listResult = Invoke-WingetBounded -WingetArgs @('source', 'list')
$exists = $false
if ($listResult.Code -eq 0) {
    foreach ($line in @($listResult.Output)) {
        if ("$line".Trim() -match ('^' + [regex]::Escape($Name) + '(\s|$)')) {
            $exists = $true
        }
    }
} else {
    Write-Log "winget source list failed (exit $($listResult.Code)) - assuming the source is not registered yet"
}

if ($exists) {
    if (-not $Override) {
        Write-Log "source '$Name' already registered - leaving the existing configuration untouched (override to replace)"
        exit 0
    }
    Write-Log "override requested - source '$Name' already registered, updating"
    $result = Invoke-WingetBounded -WingetArgs @('source', 'update', '--name', $Name, '--arg', $SourceArg)
    $action = 'source update'
} else {
    Write-Log "source '$Name' not registered yet - adding"
    $result = Invoke-WingetBounded -WingetArgs @('source', 'add', '--name', $Name, '--arg', $SourceArg, '--accept-source-agreements')
    $action = 'source add'
}
foreach ($line in @($result.Output)) { Write-Log "winget: $line" }

if ($result.Code -ne 0) {
    Write-Log "FAILURE: winget $action failed (exit $($result.Code))"
    exit 1
}

Write-Log "SUCCESS: repository '$Name' registered (winget $action)"
exit 0
