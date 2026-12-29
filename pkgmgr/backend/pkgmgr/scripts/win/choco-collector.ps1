<#
.SYNOPSIS
  Chocolatey inventory collector for the OCS Inventory v3 pkgmgr extension
  (Windows).

.DESCRIPTION
  Collects the Chocolatey packages installed on this machine, the version each
  one would upgrade to, and the pinned state, and emits ONE single-line JSON
  array for the "PkgMgr WIN" template section.  STDOUT CARRIES ONLY THAT
  ARRAY; every diagnostic goes to a unique log file.

ROW CONTRACT (identical to every other provider)
  Every row has exactly these 14 fields, in this order:
    id, name, version, available_version, is_upgradable, source, manager,
    scope, pm_available, pm_version, error, manager_available,
    manager_version, manager_error

  - source is always "chocolatey".
  - A Chocolatey-PINNED package is never upgradable: Chocolatey itself skips
    pinned packages in "choco upgrade all", so the collector reports
    is_upgradable=false, an empty available_version and a per-row note in
    "error" (the note deliberately does NOT go into manager_error, which would
    mark the whole provider scan incomplete and block the server's pruning).
  - A machine without a usable Chocolatey install emits ONE state-only row
    (empty id) with manager_available=false and an explaining error.  Scanning
    never breaks inventory.

DETECTION
  The stub in C:\ProgramData\chocolatey\bin\choco.exe may exist without a
  working installation (a half-removed Chocolatey, a shim without its
  chocolateyInstall).  Detection therefore probes "choco --version" and treats
  a non-zero exit or empty output as manager_available=false.

ELEVATION
  Inventory is a read: no admin rights are required and none are requested.
  When a read is refused (for example a locked-down Chocolatey), the failure is
  reported as an error on the affected rows instead of failing the scan.

BOUNDS / COMPATIBILITY
  Every Chocolatey invocation runs as a bounded process with a timeout and a
  process-tree kill; there is no untimed fallback.  The result is cached once
  per day in <CacheDir>\choco-last-scan.json; -NoCache forces a fresh scan.
  Compatible with Windows PowerShell 5.1 and pwsh 7.
#>

[CmdletBinding()]
param(
    # Per-command timeout for a Chocolatey invocation.
    [ValidateRange(5, 86400)]
    [int]$TimeoutSeconds = 120,

    [switch]$NoCache,

    [string]$CacheDir = $(
        if ($env:ProgramData) {
            Join-Path $env:ProgramData 'OCSInventory\pkgmgr'
        } else {
            Join-Path ([System.IO.Path]::GetTempPath()) 'ocs-pkgmgr'
        }
    ),

    # Explicit binary (tests pass a fake); empty = discover on this machine.
    [string]$ChocoExe = '',

    [string]$LogDir = ''
)

$ErrorActionPreference = 'Stop'
$script:LogWriter = $null
$script:LogFile = ''
$script:LogLines = 0
$script:LogBytes = 0
$script:LogTruncated = $false
$script:ChocoExe = ''
$script:Errors = New-Object System.Collections.ArrayList

function ConvertTo-BoundedText {
    param([object]$Value, [int]$MaxLength = 500)
    $text = "$Value" -replace '[\r\n]+', ' '
    if ($text.Length -gt $MaxLength) {
        $text = $text.Substring(0, $MaxLength) + '...'
    }
    return $text
}

function Initialize-CollectorLog {
    param([string]$Directory)
    $fallback = Join-Path ([System.IO.Path]::GetTempPath()) 'ocs-pkgmgr-logs'
    $candidates = @($Directory, $fallback)
    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        try {
            if (-not (Test-Path $candidate)) {
                New-Item -ItemType Directory -Path $candidate -Force | Out-Null
            }
            $name = 'ocs-pkgmgr-choco-collector-{0:yyyyMMdd-HHmmss}-{1}-{2}.log' -f `
                (Get-Date), $PID, ([guid]::NewGuid().ToString('N').Substring(0, 8))
            $path = Join-Path $candidate $name
            $stream = [System.IO.FileStream]::new(
                $path,
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::Read)
            $script:LogWriter = [System.IO.StreamWriter]::new($stream)
            $script:LogWriter.AutoFlush = $true
            $script:LogFile = $path
            return
        } catch {
            $script:LogWriter = $null
        }
    }
}

function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
    if (-not $script:LogWriter -or $script:LogTruncated) { return }
    try {
        $safe = ConvertTo-BoundedText $Message 1000
        $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $safe
        if ($script:LogLines -ge 5000 -or $script:LogBytes -ge 1048576) {
            $script:LogWriter.WriteLine('... <log truncated> ...')
            $script:LogTruncated = $true
            return
        }
        $script:LogWriter.WriteLine($line)
        $script:LogLines++
        $script:LogBytes += $line.Length + 2
    } catch { }
}

function Close-CollectorLog {
    if ($script:LogWriter) {
        try { $script:LogWriter.Dispose() } catch { }
        $script:LogWriter = $null
    }
}

function Stop-ProcessTree {
    param([int]$ProcessId, [int]$Depth = 0)
    if ($ProcessId -le 0 -or $Depth -gt 6) { return }
    try {
        $taskkill = Get-Command taskkill.exe -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($taskkill) {
            & $taskkill.Source /PID $ProcessId /T /F 2>$null | Out-Null
        } else {
            $pgrep = Get-Command pgrep -ErrorAction SilentlyContinue |
                Select-Object -First 1
            if ($pgrep) {
                $children = @(& $pgrep.Source -P $ProcessId 2>$null)
                foreach ($child in $children) {
                    try { Stop-ProcessTree -ProcessId ([int]"$child") -Depth ($Depth + 1) } catch { }
                }
            }
        }
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    } catch {
        try { Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function ConvertTo-TextFromBoundedBuffer {
    param([byte[]]$Buffer, [int]$Count)
    if ($Count -le 0) { return '' }
    if ($Count -ge 2 -and $Buffer[0] -eq 255 -and $Buffer[1] -eq 254) {
        return [System.Text.Encoding]::Unicode.GetString($Buffer, 2, $Count - 2)
    }
    if ($Count -ge 2 -and $Buffer[0] -eq 254 -and $Buffer[1] -eq 255) {
        return [System.Text.Encoding]::BigEndianUnicode.GetString($Buffer, 2, $Count - 2)
    }
    if ($Count -ge 3 -and $Buffer[0] -eq 239 -and $Buffer[1] -eq 187 -and $Buffer[2] -eq 191) {
        return [System.Text.Encoding]::UTF8.GetString($Buffer, 3, $Count - 3)
    }
    $text = [System.Text.Encoding]::UTF8.GetString($Buffer, 0, $Count)
    if (($Count % 2) -eq 0 -and $text.IndexOf([char]0) -ge 0) {
        $wide = [System.Text.Encoding]::Unicode.GetString($Buffer, 0, $Count)
        if ($wide.IndexOf([char]0) -lt 0) { return $wide }
    }
    return $text
}

function Read-BoundedLines {
    param([string]$Path, [int]$MaxLines = 20000, [int]$MaxBytes = 2097152)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $stream = $null
    try {
        $stream = [System.IO.FileStream]::new($Path,
            [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
            ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $buffer = [byte[]]::new($MaxBytes + 1)
        $read = 0
        while ($read -lt $buffer.Length) {
            $count = $stream.Read($buffer, $read, $buffer.Length - $read)
            if ($count -le 0) { break }
            $read += $count
        }
        $stream.Dispose()
        $stream = $null
        if ($read -eq 0) { return @() }
        $text = ConvertTo-TextFromBoundedBuffer -Buffer $buffer -Count $read
        $allLines = @($text -split '\r?\n')
        if ($allLines.Count -gt 0 -and $allLines[$allLines.Count - 1] -eq '') {
            $allLines = @($allLines | Select-Object -First ($allLines.Count - 1))
        }
        return @($allLines | Select-Object -First $MaxLines)
    } catch {
        return @()
    } finally {
        if ($stream) { try { $stream.Dispose() } catch { } }
    }
}

function Find-ChocoExe {
    # A stub in ProgramData\chocolatey\bin may exist without a working
    # installation, so discovery is only a candidate list; Test-Choco decides.
    param([string]$Explicit)
    if ($Explicit) {
        if (Test-Path -LiteralPath $Explicit) { return (Get-Item -LiteralPath $Explicit).FullName }
        return ''
    }
    $command = Get-Command choco.exe -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
    if ($command) { return $command }
    # $env:ProgramData is normally always set; build the candidate list without
    # Join-Path so an unset variable cannot abort the scan.
    $candidates = @('C:\ProgramData\chocolatey\bin\choco.exe')
    if ($env:ProgramData) { $candidates = @((Join-Path $env:ProgramData 'chocolatey\bin\choco.exe')) + $candidates }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return (Get-Item -LiteralPath $candidate).FullName
        }
    }
    return ''
}

function Invoke-ChocoCapture {
    param([string[]]$ChocoArgs, [int]$TimeoutSec)
    $tempDir = $null
    $proc = $null
    try {
        if (-not $script:ChocoExe) {
            return @{ Code = -2; Output = @('chocolatey is not available') }
        }
        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) `
            ('ocs-pkgmgr-choco-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $tempDir -Force
        $outFile = Join-Path $tempDir 'stdout.txt'
        $errFile = Join-Path $tempDir 'stderr.txt'
        $null = [System.IO.File]::Open($outFile, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
        $null = [System.IO.File]::Open($errFile, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
        $proc = Start-Process -FilePath $script:ChocoExe -ArgumentList $ChocoArgs `
            -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $null = $proc.Handle
        if (-not $proc.WaitForExit([math]::Max(1, $TimeoutSec) * 1000)) {
            Write-Log "choco $($ChocoArgs -join ' ') timed out after $TimeoutSec seconds; killing process tree" 'Warning'
            Stop-ProcessTree -ProcessId $proc.Id
            $null = $proc.WaitForExit(5000)
            $lines = @((Read-BoundedLines -Path $outFile) + (Read-BoundedLines -Path $errFile))
            return @{ Code = 124; Output = @($lines + "choco timed out after $TimeoutSec seconds") }
        }
        $null = $proc.WaitForExit()
        $lines = @((Read-BoundedLines -Path $outFile) + (Read-BoundedLines -Path $errFile))
        return @{ Code = $proc.ExitCode; Output = $lines }
    } catch {
        if ($proc) {
            try { if (-not $proc.HasExited) { Stop-ProcessTree -ProcessId $proc.Id } } catch { }
        }
        return @{ Code = -2; Output = @("choco failed: $($_.Exception.Message)") }
    } finally {
        if ($tempDir) {
            try { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

function Add-CollectorError {
    param([string]$Message)
    $bounded = ConvertTo-BoundedText $Message 500
    Write-Log $bounded 'Error'
    if (-not $script:Errors.Contains($bounded)) { [void]$script:Errors.Add($bounded) }
}

function Test-ChocoPackageSegment {
    # Shared package-token contract with the other providers.
    param([object]$Value)
    if ($null -eq $Value -or $Value -isnot [string]) { return $false }
    $text = [string]$Value
    if ($text.Length -lt 1 -or $text.Length -gt 255 -or $text -eq '.' -or $text -eq '..') { return $false }
    if ($text.StartsWith('-') -or $text.StartsWith('~') -or
        $text.StartsWith('/') -or $text.StartsWith('@')) { return $false }
    return $text -match '^[A-Za-z0-9._+:~@-]+\z'
}

function ConvertFrom-ChocoList {
    # "choco list -r" -> "name|version" per line.  A duplicated id (a package
    # listed twice by a broken shim) keeps its first position and the last
    # version, so one package never becomes two inventory rows.
    param([string[]]$Lines)
    $versions = [ordered]@{}
    foreach ($line in @($Lines)) {
        $text = "$line".Trim()
        if (-not $text -or $text -match '^\d+\s+packages? installed') { continue }
        if ($text.IndexOf('|') -lt 0) { continue }
        $parts = $text.Split('|')
        if ($parts.Count -lt 2) { continue }
        $id = $parts[0].Trim()
        $version = $parts[1].Trim()
        if (-not (Test-ChocoPackageSegment -Value $id)) { continue }
        if (-not $version) { continue }
        $versions[$id] = $version
    }
    $rows = @()
    foreach ($id in $versions.Keys) {
        $rows += [pscustomobject]@{ id = $id; version = $versions[$id] }
    }
    return $rows
}

function ConvertFrom-ChocoOutdated {
    # "choco outdated -r" -> "name|current|available|pinned"
    param([string[]]$Lines)
    $map = @{}
    foreach ($line in @($Lines)) {
        $text = "$line".Trim()
        if (-not $text -or $text.IndexOf('|') -lt 0) { continue }
        $parts = $text.Split('|')
        if ($parts.Count -lt 3) { continue }
        $id = $parts[0].Trim()
        $available = $parts[2].Trim()
        $pinned = $false
        if ($parts.Count -ge 4) {
            $pinned = ("$($parts[3])".Trim() -eq 'true')
        }
        if (-not (Test-ChocoPackageSegment -Value $id)) { continue }
        $map[$id] = [pscustomobject]@{
            current = "$($parts[1])".Trim()
            available = $available
            pinned = $pinned
        }
    }
    return $map
}

function New-ChocoRow {
    param(
        [string]$Id, [string]$Name, [string]$Version, [string]$AvailableVersion,
        [bool]$Upgradable, [string]$RowError, [bool]$ManagerAvailable,
        [string]$ManagerVersion, [string]$ManagerError
    )
    return [pscustomobject][ordered]@{
        id = ConvertTo-BoundedText $Id 255
        name = ConvertTo-BoundedText $Name 255
        version = ConvertTo-BoundedText $Version 128
        available_version = ConvertTo-BoundedText $AvailableVersion 128
        is_upgradable = [bool]$Upgradable
        source = 'chocolatey'
        manager = 'choco'
        scope = 'machine'
        pm_available = [bool]$ManagerAvailable
        pm_version = ConvertTo-BoundedText $ManagerVersion 128
        error = ConvertTo-BoundedText $RowError 500
        manager_available = [bool]$ManagerAvailable
        manager_version = ConvertTo-BoundedText $ManagerVersion 128
        manager_error = ConvertTo-BoundedText $ManagerError 500
    }
}

function Get-CachePath {
    param([string]$Directory)
    if (-not $Directory) { return '' }
    return (Join-Path $Directory 'choco-last-scan.json')
}

function Read-UsableCache {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $item = Get-Item -LiteralPath $Path -Force
        if ($item.Length -le 0) { return '' }
        if ((Get-Date) - $item.LastWriteTime -gt [timespan]::FromHours(24)) { return '' }
        $text = [System.IO.File]::ReadAllText($item.FullName).Trim()
        if (-not $text.StartsWith('[')) { return '' }
        $parsed = @($text | ConvertFrom-Json)
        if ($parsed.Count -eq 0) { return '' }
        # Only a complete, error-free scan is authoritative.
        foreach ($row in $parsed) {
            if ("$($row.manager_error)") { return '' }
        }
        return $text
    } catch {
        return ''
    }
}

function Write-ScanCache {
    param([string]$Path, [string]$Json)
    if (-not $Path) { return }
    try {
        $directory = Split-Path -Parent $Path
        if ($directory -and -not (Test-Path $directory)) {
            $null = New-Item -ItemType Directory -Path $directory -Force
        }
        $temp = "$Path.tmp-$PID"
        [System.IO.File]::WriteAllText($temp, $Json)
        Move-Item -LiteralPath $temp -Destination $Path -Force
        Write-Log "scan result cached to $Path"
    } catch {
        Write-Log "warning: cannot write cache file $($Path): $($_.Exception.Message)" 'Warning'
        try { Remove-Item -LiteralPath "$Path.tmp-$PID" -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Write-Result {
    param($Rows)
    $json = ConvertTo-Json -InputObject @($Rows) -Depth 5 -Compress
    [Console]::Out.WriteLine($json)
    return $json
}

# --- main --------------------------------------------------------------------
if ($LogDir) {
    Initialize-CollectorLog -Directory $LogDir
} else {
    Initialize-CollectorLog -Directory (Join-Path $CacheDir 'logs')
}
Write-Log "=== choco collector start (pid $PID) ==="

$cachePath = Get-CachePath -Directory $CacheDir
if (-not $NoCache) {
    $cached = Read-UsableCache -Path $cachePath
    if ($cached) {
        Write-Log "cache hit: printing cached content verbatim"
        [Console]::Out.WriteLine($cached)
        Close-CollectorLog
        exit 0
    }
}

$script:ChocoExe = Find-ChocoExe -Explicit $ChocoExe
Write-Log "choco resolved to: '$($script:ChocoExe)'"
if (-not $script:ChocoExe) {
    # The ProgramData stub may exist without a working installation, so an
    # absent binary is a normal, non-error state.
    Write-Log 'chocolatey is not installed on this machine'
    $stateRow = New-ChocoRow -Id '' -Name '' -Version '' -AvailableVersion '' -Upgradable $false `
        -RowError '' -ManagerAvailable $false -ManagerVersion '' -ManagerError ''
    $null = Write-Result -Rows @($stateRow)
    Close-CollectorLog
    exit 0
}

$versionResult = Invoke-ChocoCapture -ChocoArgs @('--version') -TimeoutSec ([math]::Min(60, $TimeoutSeconds))
foreach ($line in $versionResult.Output) { Write-Log "choco: $line" }
$chocoVersion = ''
foreach ($line in @($versionResult.Output)) {
    $text = "$line".Trim()
    if ($text -match '^[0-9]+\.[0-9]') { $chocoVersion = $text; break }
}
if ($versionResult.Code -ne 0 -or -not $chocoVersion) {
    # A stub without a working install: never an inventory error.
    $reason = "chocolatey is not usable: 'choco --version' failed (exit $($versionResult.Code))"
    Write-Log $reason 'Warning'
    $stateRow = New-ChocoRow -Id '' -Name '' -Version '' -AvailableVersion '' -Upgradable $false `
        -RowError $reason -ManagerAvailable $false -ManagerVersion '' -ManagerError $reason
    $null = Write-Result -Rows @($stateRow)
    Close-CollectorLog
    exit 0
}
Write-Log "choco version: $chocoVersion"

$installed = @()
$listResult = Invoke-ChocoCapture -ChocoArgs @('list', '-r', '--no-color') -TimeoutSec $TimeoutSeconds
foreach ($line in $listResult.Output) { Write-Log "choco: $line" }
if ($listResult.Code -ne 0) {
    Add-CollectorError "choco list failed (exit $($listResult.Code)); the installed set is unknown"
} else {
    $installed = @(ConvertFrom-ChocoList -Lines $listResult.Output)
    Write-Log "installed packages parsed: $($installed.Count)"
}

$outdated = @{}
$outdatedResult = Invoke-ChocoCapture -ChocoArgs @('outdated', '-r', '--no-color') -TimeoutSec $TimeoutSeconds
foreach ($line in $outdatedResult.Output) { Write-Log "choco: $line" }
if ($outdatedResult.Code -ne 0) {
    # Never invent an available version: the rows stay not upgradable.
    Add-CollectorError "choco outdated failed (exit $($outdatedResult.Code)); available versions unknown"
} else {
    $outdated = ConvertFrom-ChocoOutdated -Lines $outdatedResult.Output
    Write-Log "outdated packages parsed: $($outdated.Count)"
}

$managerError = ($script:Errors -join '; ')
$rows = @()
foreach ($package in $installed) {
    $available = ''
    $upgradable = $false
    $rowError = ''
    $entry = $outdated[$package.id]
    if ($entry) {
        if ($entry.pinned) {
            # Chocolatey skips pinned packages in 'upgrade all'; reporting it as
            # upgradable would create an action that can never succeed.
            Write-Log "choco: $($package.id) is pinned - reporting it as not upgradable"
            $rowError = 'pinned in Chocolatey - not upgradable until it is unpinned'
        } else {
            $available = $entry.available
            $upgradable = [bool]$available
        }
    }
    $rows += New-ChocoRow -Id $package.id -Name $package.id -Version $package.version `
        -AvailableVersion $available -Upgradable $upgradable -RowError $rowError `
        -ManagerAvailable $true -ManagerVersion $chocoVersion -ManagerError $managerError
}

if ($rows.Count -eq 0) {
    # Complete scan with no packages, or an unreadable machine: one state row.
    $rows = @(New-ChocoRow -Id '' -Name '' -Version '' -AvailableVersion '' -Upgradable $false `
        -RowError '' -ManagerAvailable $true -ManagerVersion $chocoVersion -ManagerError $managerError)
}

$json = Write-Result -Rows $rows
if (-not $managerError) {
    Write-ScanCache -Path $cachePath -Json $json
} else {
    Write-Log 'scan partial - result intentionally not cached' 'Warning'
}
Write-Log "=== choco collector done: $($rows.Count) rows ==="
Close-CollectorLog
exit 0
