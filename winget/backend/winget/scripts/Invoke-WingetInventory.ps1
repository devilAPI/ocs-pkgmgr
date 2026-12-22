<#
.SYNOPSIS
  Winget inventory collector for the OCS Inventory v3 winget extension.

.DESCRIPTION
  Collects winget-known installed packages, pending upgrades and the winget
  client version, and prints a single JSON object on stdout (consumed by the
  v3 Template section "Winget" -> InventoryField payload).

  The JSON schema (see winget/backend/winget/ingestion.py):
  {
    "winget_available": true/false,
    "winget_version": "1.x.y",
    "error": "",
    "installed": [ { "id","name","version","scope" }, ... ],
    "upgrades": [ { "id","name","installed_version","available_version" }, ... ]
  }

  Idempotent and non-fatal: on a machine without winget it prints
  winget_available=false and exits 0 so inventory is never broken.

.NOTES
  Local scan cache: results are cached in %ProgramData%\OCSInventory\winget\
  for one day to avoid re-scanning at every inventory cycle.
#>

[CmdletBinding()]
param(
    [int]$TimeoutSeconds = 120,
    [switch]$NoCache,
    [string]$CacheDir = $(
        $base = if ($env:ProgramData) { $env:ProgramData } else { $env:TEMP }
        if (-not $base) { $base = [System.IO.Path]::GetTempPath() }
        Join-Path $base 'OCSInventory\winget'
    )
)

$ErrorActionPreference = 'Stop'

function Get-WingetVersion {
    try {
        $out = & winget --version 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) { return "$($out[0])".Trim() }
    } catch { }
    return $null
}

function Convert-WingetList {
    param([string[]]$Lines)
    # Parses `winget list` table output (header row, dashed separator, data rows)
    $rows = @()
    if ($Lines.Count -lt 3) { return $rows }
    $header = $Lines[0]
    $idxName = $header.IndexOf('Name')
    $idxId = $header.IndexOf('Id')
    $idxVersion = $header.IndexOf('Version')
    $idxSource = $header.IndexOf('Source')
    if ($idxName -lt 0 -or $idxId -lt 0 -or $idxVersion -lt 0) { return $rows }
    for ($i = 2; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0) { continue }
        if ($line.Length -lt $idxVersion) { continue }
        $name = $line.Substring(0, $idxId).Trim()
        $id = $line.Substring($idxId, $idxVersion - $idxId).Trim()
        $rest = $line.Substring($idxVersion)
        $source = ''
        if ($idxSource -ge 0 -and $line.Length -gt $idxSource) {
            $source = $line.Substring($idxSource).Trim()
        }
        $version = if ($idxSource -gt $idxVersion) {
            $line.Substring($idxVersion, $idxSource - $idxVersion).Trim()
        } else { $rest.Trim() }
        $rows += [pscustomobject]@{
            id = $id; name = $name; version = $version; scope = $source
        }
    }
    return $rows
}

function Convert-WingetUpgrade {
    param([string[]]$Lines)
    $rows = @()
    if ($Lines.Count -lt 3) { return $rows }
    $header = $Lines[0]
    $idxName = $header.IndexOf('Name')
    $idxId = $header.IndexOf('Id')
    $idxVersion = $header.IndexOf('Version')
    $idxAvail = $header.IndexOf('Available')
    if ($idxName -lt 0 -or $idxId -lt 0 -or $idxVersion -lt 0 -or $idxAvail -lt 0) { return $rows }
    for ($i = 2; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0) { continue }
        if ($line.Length -le $idxAvail) { continue }
        $name = $line.Substring(0, $idxId).Trim()
        $id = $line.Substring($idxId, $idxVersion - $idxId).Trim()
        $installed = $line.Substring($idxVersion, $idxAvail - $idxVersion).Trim()
        $available = $line.Substring($idxAvail).Trim()
        # trailing source/URL columns may follow the available version
        $available = ($available -split '\s{2,}')[0]
        $rows += [pscustomobject]@{
            id = $id; name = $name
            installed_version = $installed
            available_version = $available
        }
    }
    return $rows
}

function Invoke-WingetScan {
    $version = Get-WingetVersion
    if (-not $version) {
        return @{
            winget_available = $false
            winget_version = ''
            error = 'winget (App Installer) not available'
            installed = @()
            upgrades = @()
        }
    }

    $installed = @()
    $upgrades = @()
    $errorText = ''

    try {
        $listRaw = & winget list --disable-interactivity --accept-source-agreements 2>&1
        if ($LASTEXITCODE -eq 0) {
            $installed = Convert-WingetList -Lines @($listRaw | ForEach-Object { "$_" })
        } else {
            $errorText = "winget list exit $LASTEXITCODE"
        }
    } catch { $errorText = "winget list failed: $($_.Exception.Message)" }

    try {
        $upRaw = & winget upgrade --include-unknown --disable-interactivity --accept-source-agreements 2>&1
        if ($LASTEXITCODE -eq 0) {
            $upgrades = Convert-WingetUpgrade -Lines @($upRaw | ForEach-Object { "$_" })
        } else {
            # exit code 0xffff already-up-to-date is not an error; others noted
            if ($LASTEXITCODE -ne -1) { $errorText = "winget upgrade exit $LASTEXITCODE" }
        }
    } catch { $errorText = "winget upgrade failed: $($_.Exception.Message)" }

    return @{
        winget_available = $true
        winget_version = $version
        error = $errorText
        installed = $installed
        upgrades = $upgrades
    }
}

# --- cache handling -----------------------------------------------------------
$cacheFile = Join-Path $CacheDir 'last-scan.json'
if (-not $NoCache -and (Test-Path $cacheFile)) {
    try {
        $cached = Get-Content $cacheFile -Raw | ConvertFrom-Json
        $age = (Get-Date) - (Get-Item $cacheFile).LastWriteTime
        if ($age.TotalDays -lt 1) {
            $cached | ConvertTo-Json -Depth 5 -Compress
            exit 0
        }
    } catch { }
}

$result = Invoke-WingetScan

# per-user packages: winget list reports user-scope installs; flag them
foreach ($entry in $result.installed) {
    if ($entry.scope -and $entry.scope -match 'user') { $entry.scope = 'user' }
}

try {
    if (-not (Test-Path $CacheDir)) { New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null }
    $result | ConvertTo-Json -Depth 5 | Set-Content -Path $cacheFile -Encoding UTF8
} catch { }

# single-line JSON on stdout for the template section field
$result | ConvertTo-Json -Depth 5 -Compress
exit 0
