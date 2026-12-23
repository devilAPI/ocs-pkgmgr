<#
.SYNOPSIS
  Winget inventory collector for the OCS Inventory v3 pkgmgr extension (Windows).

.DESCRIPTION
  Collects winget-known installed packages, pending upgrades and the winget
  client version, and prints a JSON ARRAY of rows on stdout - the format the
  v3 Template engine expects for a "JSON" retrieval section (one object per
  inventory item; the agent PUTs them as template_inventory items).

  Each row is one installed package carrying the machine-level winget state
  (repeated per row so a single section carries everything):
  {
    "id": "7zip.7zip",            # winget PackageIdentifier
    "name": "7-Zip",
    "version": "24.08",
    "available_version": "",      # non-empty when an upgrade is available
    "is_upgradable": false,
    "source": "winget",           # package manager source (this provider)
    "manager": "winget",          # package manager (this provider)
    "scope": "machine",
    "pm_available": true,
    "pm_version": "1.30.320",
    "error": ""
  }

  On a machine without winget a single state-only row is printed with
  pm_available=false and the agent still reports it (inventory never
  breaks). See pkgmgr/backend/pkgmgr/ingestion.py for the server side.

  This provider is winget-only: on Windows, winget is the only package
  manager it handles.

  Local scan cache: results are cached for one day to avoid re-scanning at
  every inventory cycle.
#>

[CmdletBinding()]
param(
    [int]$TimeoutSeconds = 120,
    [switch]$NoCache,
    [string]$CacheDir = $(
        $base = if ($env:ProgramData) { $env:ProgramData } else { $env:TEMP }
        if (-not $base) { $base = [System.IO.Path]::GetTempPath() }
        Join-Path $base 'OCSInventory\pkgmgr'
    )
)

$ErrorActionPreference = 'Stop'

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

function Invoke-WingetCapture {
    # Runs winget with stdout/stderr redirected to temp files (never to the
    # console: the agent parses stdout and expects only the JSON array) and
    # enforces a timeout. Falls back to direct invocation when Start-Process
    # is unavailable.
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    $outFile = $null
    $errFile = $null
    try {
        $outFile = [System.IO.Path]::GetTempFileName()
        $errFile = [System.IO.Path]::GetTempFileName()
        $proc = Start-Process -FilePath $script:WingetExe -ArgumentList $WingetArgs -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        # cache the handle: without it ExitCode is null after WaitForExit
        $null = $proc.Handle
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
            return @{ Code = 124; Output = @("winget timed out after $TimeoutSec seconds") }
        }
        return @{ Code = $proc.ExitCode; Output = @((Get-Content $outFile -ErrorAction SilentlyContinue) + (Get-Content $errFile -ErrorAction SilentlyContinue)) }
    } catch {
        try {
            $output = & $script:WingetExe @WingetArgs 2>&1
            return @{ Code = $LASTEXITCODE; Output = @($output) }
        } catch {
            return @{ Code = -1; Output = @("winget failed: $($_.Exception.Message)") }
        }
    } finally {
        if ($outFile) { Remove-Item $outFile -Force -ErrorAction SilentlyContinue }
        if ($errFile) { Remove-Item $errFile -Force -ErrorAction SilentlyContinue }
    }
}

function Get-WingetVersion {
    try {
        if (-not $script:WingetExe) { return $null }
        # bounded so a hung winget cannot stall the whole inventory
        $result = Invoke-WingetCapture -WingetArgs @('--version') -TimeoutSec 15
        if ($result.Code -eq 0) {
            $version = @($result.Output | Where-Object { "$_".Trim() } | Select-Object -First 1)
            if ($version.Count -gt 0) { return "$($version[0])".Trim() }
        }
    } catch { }
    return $null
}

function Find-TableHeader {
    # winget may print warnings (e.g. a failing custom source) before the
    # table; the header is the first line naming all expected columns.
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

function Convert-WingetList {
    param([string[]]$Lines)
    # Parses `winget list` table output (header row, dashed separator, data rows)
    $rows = @()
    if ($Lines.Count -lt 3) { return $rows }
    $start = Find-TableHeader -Lines $Lines -Columns @('Name', 'Id', 'Version')
    if ($start -lt 0) { return $rows }
    $header = $Lines[$start]
    $idxName = $header.IndexOf('Name')
    $idxId = $header.IndexOf('Id')
    $idxVersion = $header.IndexOf('Version')
    $idxSource = $header.IndexOf('Source')
    if ($idxName -lt 0 -or $idxId -lt 0 -or $idxVersion -lt 0) { return $rows }
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0) { continue }
        # skip the dashed separator row right after the header
        if ($line -match '^-+\s*$') { continue }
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
    $start = Find-TableHeader -Lines $Lines -Columns @('Name', 'Id', 'Version', 'Available')
    if ($start -lt 0) { return $rows }
    $header = $Lines[$start]
    $idxName = $header.IndexOf('Name')
    $idxId = $header.IndexOf('Id')
    $idxVersion = $header.IndexOf('Version')
    $idxAvail = $header.IndexOf('Available')
    if ($idxName -lt 0 -or $idxId -lt 0 -or $idxVersion -lt 0 -or $idxAvail -lt 0) { return $rows }
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0) { continue }
        # skip the dashed separator row right after the header
        if ($line -match '^-+\s*$') { continue }
        if ($line.Length -le $idxAvail) { continue }
        $name = $line.Substring(0, $idxId).Trim()
        $id = $line.Substring($idxId, $idxVersion - $idxId).Trim()
        $installed = $line.Substring($idxVersion, $idxAvail - $idxVersion).Trim()
        $installed = ($installed -split '\s+')[0]
        $available = $line.Substring($idxAvail).Trim()
        # trailing source/URL columns may follow the available version
        $available = ($available -split '\s+')[0]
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
            pm_available = $false
            pm_version = ''
            error = 'winget (App Installer) not available'
            installed = @()
            upgrades = @()
        }
    }

    $installed = @()
    $upgrades = @()
    $errorText = ''

    try {
        $listRes = Invoke-WingetCapture -WingetArgs @('list', '--source', 'winget', '--disable-interactivity', '--accept-source-agreements') -TimeoutSec $TimeoutSeconds
        if ($listRes.Code -eq 0) {
            $listLines = @($listRes.Output | ForEach-Object { "$_" })
            if ((Find-TableHeader -Lines $listLines -Columns @('Name', 'Id', 'Version')) -ge 0) {
                $installed = Convert-WingetList -Lines $listLines
            } else {
                # exit 0 but no recognizable table header: a localized (non-
                # English) header or unexpected prose. Zero rows with an
                # EMPTY error would silently report nothing fleet-wide - keep
                # the failure visible instead.
                $errorText = 'winget table header not recognized (unsupported locale?)'
            }
        } elseif ($listRes.Code -eq 124) {
            # timeout: treat as failed scan (empty result set), keep going
            $errorText = "$(@($listRes.Output)[0])"
        } else {
            $errorText = "winget list exit $($listRes.Code)"
        }
    } catch { $errorText = "winget list failed: $($_.Exception.Message)" }

    try {
        $upRes = Invoke-WingetCapture -WingetArgs @('upgrade', '--include-unknown', '--source', 'winget', '--disable-interactivity', '--accept-source-agreements') -TimeoutSec $TimeoutSeconds
        if ($upRes.Code -eq 0) {
            $upgrades = Convert-WingetUpgrade -Lines @($upRes.Output | ForEach-Object { "$_" })
        } elseif ($upRes.Code -eq 124) {
            # timeout: treat as failed scan (empty result set), keep going
            if ($errorText) { $errorText = "$errorText; " }
            $errorText += "$(@($upRes.Output)[0])"
        } else {
            # exit -1 / 65535 (0xffff) already-up-to-date is not an error; others noted
            if ($upRes.Code -ne -1 -and $upRes.Code -ne 65535) {
                if ($errorText) { $errorText = "$errorText; " }
                $errorText += "winget upgrade exit $($upRes.Code)"
            }
        }
    } catch { $errorText = "winget upgrade failed: $($_.Exception.Message)" }

    return @{
        pm_available = $true
        pm_version = $version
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
        # the cache must hold the row-list format; ignore anything else
        if ($age.TotalDays -lt 1 -and $cached -is [array] -and $cached.Count -gt 0) {
            # -InputObject keeps the array shape when it holds a single row
            # (the pipeline operator would unroll it into a bare object)
            ConvertTo-Json -InputObject @($cached) -Depth 5 -Compress
            exit 0
        }
    } catch { }
}

$scan = Invoke-WingetScan

# --- build the row list expected by the template section ----------------------
$state = @{
    pm_available = [bool]$scan.pm_available
    pm_version = "$($scan.pm_version)"
    error = "$($scan.error)"
}

$upgradeById = @{}
foreach ($u in $scan.upgrades) {
    $upgradeById[$u.id] = $u
}

$rows = @()
if ($scan.pm_available) {
    foreach ($entry in $scan.installed) {
        $upgrade = $null
        if ($entry.id -and $upgradeById.ContainsKey($entry.id)) {
            $upgrade = $upgradeById[$entry.id]
        }
        $scope = "$($entry.scope)"
        if ($scope -match 'user') { $scope = 'user' }
        $availVersion = ''
        if ($upgrade) { $availVersion = "$($upgrade.available_version)" }
        $rows += [pscustomobject]@{
            id = "$($entry.id)"
            name = "$($entry.name)"
            version = "$($entry.version)"
            available_version = $availVersion
            is_upgradable = [bool]$upgrade
            source = "winget"
            manager = "winget"
            scope = $scope
            pm_available = $state.pm_available
            pm_version = $state.pm_version
            error = $state.error
        }
    }
    # upgrades for packages not present in the installed list (per-user only etc.)
    $installedIds = @($scan.installed | ForEach-Object { $_.id })
    foreach ($u in $scan.upgrades) {
        if ($installedIds -contains $u.id) { continue }
        $rows += [pscustomobject]@{
            id = "$($u.id)"
            name = "$($u.name)"
            version = "$($u.installed_version)"
            available_version = "$($u.available_version)"
            is_upgradable = $true
            source = "winget"
            manager = "winget"
            scope = ''
            pm_available = $state.pm_available
            pm_version = $state.pm_version
            error = $state.error
        }
    }
}

# machine without winget (or winget machine with no packages): state-only row
if ($rows.Count -eq 0) {
    $rows += [pscustomobject]@{
        id = ''
        name = ''
        version = ''
        available_version = ''
        is_upgradable = $false
        source = "winget"
        manager = "winget"
        scope = ''
        pm_available = $state.pm_available
        pm_version = $state.pm_version
        error = $state.error
    }
}

try {
    if (-not (Test-Path $CacheDir)) { New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null }
    # -InputObject keeps the array shape when there is exactly one row
    # (the pipeline operator would unroll it into a bare object)
    ConvertTo-Json -InputObject @($rows) -Depth 5 | Set-Content -Path $cacheFile -Encoding UTF8
} catch { }

# single-line JSON array on stdout for the template section field
# (-InputObject, not the pipeline: a 1-row array must stay an array)
ConvertTo-Json -InputObject @($rows) -Depth 5 -Compress
exit 0
