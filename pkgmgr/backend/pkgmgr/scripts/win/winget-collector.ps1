<#
.SYNOPSIS
  Winget inventory collector for the OCS Inventory v3 pkgmgr extension.

.DESCRIPTION
  Emits one JSON array on stdout.  Every winget invocation is captured and
  bounded; diagnostics go to a uniquely named, securely opened log.  The
  legacy pm_* fields are retained and manager_* fields describe this row's
  provider for rolling upgrades.  Winget's Source column is a package source,
  not an installation scope; scope is determined with separate --scope
  machine/user list queries or reported as unknown.
#>

[CmdletBinding()]
param(
    [ValidateRange(1, 86400)]
    [int]$TimeoutSeconds = 120,
    [switch]$NoCache,
    # Windows never persists the Microsoft Store source agreements for the
    # LocalSystem account, so probing that source can only fail there.  This
    # switch skips it entirely (winget-repo packages are inventoried either way).
    [switch]$NoStoreSource,
    [string]$CacheDir = $(
        $base = if ($env:ProgramData) { $env:ProgramData } else { $env:TEMP }
        if (-not $base) { $base = [System.IO.Path]::GetTempPath() }
        Join-Path $base 'OCSInventory\pkgmgr'
    ),
    [string]$LogDir = ''
)

$ErrorActionPreference = 'Stop'
$script:IsWindowsPlatform = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
$script:LogFile = $null
$script:LogReady = $false
$script:InvalidPackageIdCount = 0
# Set by Convert-WingetList / Convert-WingetUpgrade so callers can tell a
# genuinely empty table (header found, zero rows) from output that could not
# be parsed at all. Kept ASCII-only on purpose: this file is UTF-8 without BOM
# and Windows PowerShell 5.1 decodes it with the ANSI code page, so non-ASCII
# literals here would be corrupted before they could ever match winget output.
$script:LastTableHeaderIndex = -1
$script:LastTableColumnsResolved = $false
# winget-repo and Microsoft Store packages live in separate sources and each
# source reports only its own actionable package id, so both are inventoried.
$script:WingetSources = @('winget', 'msstore')
if ($NoStoreSource) { $script:WingetSources = @('winget') }
# The Store source prints its terms of transaction and geographic-region
# notice whenever the acceptance is not persisted for this account.
$script:SourceAgreementPattern = 'requires that you view|Terms of Transaction|microsoft-store-terms-of-transaction|geographic region|Vereinbarungen|Nutzungsbedingungen|geografische Region|Conditions d.utilisation|Termini di transazione|Condiciones de uso'
$script:AgreementsConfirmed = $false
# "Nothing to report" exit codes from `winget list/upgrade`: a machine with no
# package from a source, or no applicable upgrade, is not an error. Both are
# listed in their signed and unsigned form so a 32/64-bit int mismatch cannot
# turn them into failures:
#   0x8A150014 / -1978335212  APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND
#   0x8A15002B / -1978335189  APPINSTALLER_CLI_ERROR_UPDATE_NOT_APPLICABLE
$script:NoAppsFoundCodes = @(0x8A15002B, -1978335189, 0x8A150014, -1978335212)
$script:NoTableNoisePattern = 'No installed package|No package|no applicable|No available upgrade|already up.to.date|Kein|Aucun|Aucune|No hay|No se |Nessun|Non ci sono|Ning|Nenhum|Geen|Brak|Niczego|Yok|Yukseltme|Nincs|Ingen|Ei paiv|requires that you view|Terms of Transaction|microsoft-store-terms-of-transaction|geographic region|Vereinbarungen|Nutzungsbedingungen|geografische Region|Conditions d.utilisation|Termini di transazione|Condiciones de uso'
if (-not $LogDir) {
    $LogDir = if ($env:PKG_LOG_DIR) { $env:PKG_LOG_DIR } else { Join-Path $CacheDir 'logs' }
}

function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
    if (-not $script:LogReady) { return }
    $line = "{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $Level, $Message
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
}

function ConvertTo-AclSid {
    # Resolve an IdentityReference or owner to its locale-independent SID
    # string. Localized group names ("VORDEFINIERT\Administratoren",
    # "BUILTIN\Users", ...) differ per Windows language and must never be
    # matched as text. Get-Acl can return the Owner (and references) as a
    # PLAIN STRING on some hosts, where .Translate() does not exist - those
    # are re-resolved through NTAccount. Untranslatable references fall
    # back to raw text (and fail the caller's SID checks, never a name match).
    param($Reference)
    try {
        if ($Reference -is [Security.Principal.SecurityIdentifier]) {
            return "$Reference"
        }
        if ($Reference -is [System.Security.Principal.NTAccount]) {
            return "$($Reference.Translate([Security.Principal.SecurityIdentifier]))"
        }
        # plain string (Get-Acl owner on some hosts / test environments)
        $account = New-Object System.Security.Principal.NTAccount("$Reference")
        return "$($account.Translate([Security.Principal.SecurityIdentifier]))"
    } catch {
        return "$Reference"
    }
}

function Test-SecureDirectory {
    # $script:SecureDirReason records WHY a directory was refused so error
    # messages can name the exact failing condition instead of a generic
    # "unavailable or unsafe".
    param([string]$Path)
    $script:SecureDirReason = ''
    try {
        if (-not (Test-Path -LiteralPath $Path)) {
            $null = New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop
        }
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop
        if (-not $item.PSIsContainer) { $script:SecureDirReason = 'not a directory'; return $false }
        if ($item.LinkType) { $script:SecureDirReason = "link type $($item.LinkType)"; return $false }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { $script:SecureDirReason = 'reparse point'; return $false }
        if ($script:IsWindowsPlatform) {
            $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
            # Locale-independent ownership proof via well-known SIDs:
            # S-1-5-18 (SYSTEM), S-1-5-32-544 (Administrators). Matching the
            # localized group NAME fails on non-English Windows and falsely
            # refuses a perfectly hardened directory.
            $currentSid = "$([Security.Principal.WindowsIdentity]::GetCurrent().User)"
            $ownerSid = ConvertTo-AclSid -Reference $acl.Owner
            if ($ownerSid -ne $currentSid -and $ownerSid -notmatch '^(S-1-5-18|S-1-5-32-544)$') {
                $script:SecureDirReason = "owner SID $ownerSid (current $currentSid)"
                return $false
            }
            $writeRights = [Security.AccessControl.FileSystemRights]::Write -bor
                [Security.AccessControl.FileSystemRights]::Modify -bor
                [Security.AccessControl.FileSystemRights]::FullControl
            foreach ($rule in $acl.Access) {
                # SID match only: Everyone S-1-1-0, Users S-1-5-32-545,
                # Authenticated Users S-1-5-11. Name matching misses localized
                # groups (e.g. "VORDEFINIERT\Benutzer") on non-English systems.
                $ruleSid = ConvertTo-AclSid -Reference $rule.IdentityReference
                if ($rule.AccessControlType -eq 'Allow' -and
                    ($rule.FileSystemRights -band $writeRights) -ne 0 -and
                    $ruleSid -match '^(S-1-1-0|S-1-5-32-545|S-1-5-11)$') {
                    $script:SecureDirReason = "unsafe write ACE for SID $ruleSid"
                    return $false
                }
            }
        }
        return $true
    } catch {
        $script:SecureDirReason = "exception: $($_.Exception.Message)"
        return $false
    }
}

function Repair-SecureDirectoryAcl {
    # A freshly created directory inherits its parent's ACEs, and
    # C:\ProgramData grants BUILTIN\Users "create files/folders" on
    # subdirectories.  Test-SecureDirectory therefore refused the log
    # directory on every machine where the pkgmgr tree was created by the
    # deployment engine or the bootstrap (symptom: "unsafe write ACE for SID
    # S-1-5-32-545").  Removing the inheritance and granting only SYSTEM,
    # Administrators and the scanning account is the fix, and it is safe to
    # run repeatedly.
    param([string]$Path)
    if (-not $script:IsWindowsPlatform) { return $false }
    try {
        $currentSid = "$([Security.Principal.WindowsIdentity]::GetCurrent().User)"
        # SIDs, never localized names: this must also work on a German box.
        $grants = @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
        if ($currentSid -notmatch '^(S-1-5-18|S-1-5-32-544)$') {
            $grants += "*$($currentSid):(OI)(CI)M"
        }
        $arguments = @($Path, '/inheritance:r', '/T', '/C')
        foreach ($grant in $grants) {
            $arguments += '/grant:r'
            $arguments += $grant
        }
        $null = & icacls @arguments 2>&1
        if ($LASTEXITCODE -ne 0) { return $false }
        return (Test-SecureDirectory -Path $Path)
    } catch {
        return $false
    }
}

function Get-SecureLogDirectory {
    # Resolve a directory the collector may log into.  The configured one is
    # repaired first (see Repair-SecureDirectoryAcl); if that is impossible a
    # freshly created, hardened subdirectory next to it is used instead, so an
    # inherited ACE can never turn into "no package data at all".
    param([string]$Directory, [string]$Prefix)
    if (Test-SecureDirectory -Path $Directory) { return $Directory }
    $reason = $script:SecureDirReason
    if (Repair-SecureDirectoryAcl -Path $Directory) {
        Write-Host "pkgmgr: hardened the log directory $Directory (was: $reason)"
        return $Directory
    }
    try {
        $fallback = Join-Path ([System.IO.Path]::GetTempPath()) ("ocs-pkgmgr-logs-" + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $fallback -Force -ErrorAction Stop
        if (Repair-SecureDirectoryAcl -Path $fallback) {
            Write-Host "pkgmgr: $Directory is unusable ($reason); logging to $fallback instead"
            return $fallback
        }
    } catch {
        # fall through to the explicit failure below
    }
    $hint = "fix: icacls `"$Directory`" /inheritance:r /grant:r `"*S-1-5-18:(OI)(CI)F`" `"*S-1-5-32-544:(OI)(CI)F`""
    throw "secure log directory is unavailable or unsafe: $Directory ($reason) and no hardened fallback could be created; $hint"
}

function Initialize-Logging {
    param([string]$Directory, [string]$Prefix)
    # Repairing an inherited ACE is normal on a fresh install, so this only
    # fails when the directory is genuinely hostile.
    $Directory = Get-SecureLogDirectory -Directory $Directory -Prefix $Prefix
    $name = '{0}-{1:yyyyMMdd-HHmmss}-{2}-{3}.log' -f $Prefix, (Get-Date), $PID, ([guid]::NewGuid().ToString('N'))
    $path = Join-Path $Directory $name
    $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew,
        [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $stream.Dispose()
    $script:LogFile = $path
    $script:LogReady = $true
    Write-Log "=== winget collector start (pid $PID) ==="
}

function New-CaptureDirectory {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('ocs-pkgmgr-capture-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $path -ErrorAction Stop
    if (-not (Test-SecureDirectory -Path $path)) { throw "unsafe capture directory: $path" }
    return $path
}

function Stop-ProcessTree {
    param([int]$Id)
    if ($script:IsWindowsPlatform) {
        # taskkill /T is required: stopping only winget.exe leaves the actual
        # installer child alive and able to continue changing the machine.
        & taskkill.exe /PID $Id /T /F 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue
        }
        return
    }
    # POSIX is used by the hermetic tests.  Build a parent/child map and kill
    # descendants before the parent; Windows uses taskkill above.
    $rows = @(& ps -eo pid=,ppid= 2>$null)
    $children = @{}
    foreach ($row in $rows) {
        $parts = ("$row" -split '\s+') | Where-Object { $_ }
        if ($parts.Count -ge 2) {
            $ppid = [int]$parts[1]
            if (-not $children.ContainsKey($ppid)) { $children[$ppid] = @() }
            $children[$ppid] += [int]$parts[0]
        }
    }
    $visit = {
        param([int]$Parent)
        foreach ($child in @($children[$Parent])) {
            & $visit $child
            Stop-Process -Id $child -Force -ErrorAction SilentlyContinue
        }
    }
    & $visit $Id
    Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue
}

function Find-WingetExe {
    $exe = Get-Command winget.exe -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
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

function ConvertTo-TextFromBoundedBuffer {
    param([byte[]]$Buffer, [int]$Count)
    if ($Count -le 0) { return '' }
    # Redirected winget/PowerShell output may be UTF-16LE (with or without a
    # BOM) while modern winget emits UTF-8. Detect before splitting lines so
    # a BOM-less UTF-16 capture cannot garble the table parse.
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
    param([string]$Path, [int]$MaxLines = 5000, [int]$MaxBytes = 262144)
    # Bounded, share-safe read (a large installed list must not be slurped).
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
        $lines = @($allLines | Select-Object -First $MaxLines)
        if ($read -gt $MaxBytes -or $allLines.Count -gt $MaxLines) {
            $lines += '... <output truncated> ...'
        }
        return $lines
    } catch {
        return @()
    } finally {
        if ($stream) { try { $stream.Dispose() } catch { } }
    }
}

function Invoke-WingetCapture {
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    $tempDir = $null
    $proc = $null
    try {
        if (-not $script:WingetExe) {
            return @{ Code = -2; Output = @('winget is not available') }
        }
        $tempDir = New-CaptureDirectory
        $outFile = Join-Path $tempDir 'stdout.txt'
        $errFile = Join-Path $tempDir 'stderr.txt'
        $null = [System.IO.File]::Open($outFile, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
        $null = [System.IO.File]::Open($errFile, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
        $proc = Start-Process -FilePath $script:WingetExe -ArgumentList $WingetArgs `
            -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $null = $proc.Handle
        if (-not $proc.WaitForExit([math]::Max(1, $TimeoutSec) * 1000)) {
            Write-Log "winget timed out after $TimeoutSec seconds; killing installer tree" 'Warning'
            Stop-ProcessTree -Id $proc.Id
            $null = $proc.WaitForExit(5000)
            $lines = @((Read-BoundedLines -Path $outFile) + (Read-BoundedLines -Path $errFile))
            return @{ Code = 124; Output = @($lines + "winget timed out after $TimeoutSec seconds") }
        }
        $null = $proc.WaitForExit()
        $lines = @((Read-BoundedLines -Path $outFile) + (Read-BoundedLines -Path $errFile))
        return @{ Code = $proc.ExitCode; Output = $lines }
    } catch {
        # There is deliberately no direct & winget fallback: it would be
        # untimed and could leave an installer running after a failure.
        if ($proc) {
            try { if (-not $proc.HasExited) { Stop-ProcessTree -Id $proc.Id } } catch { }
        }
        Write-Log "process capture failed: $($_.Exception.Message); no untimed fallback" 'Error'
        return @{ Code = -2; Output = @("winget failed: $($_.Exception.Message)") }
    } finally {
        if ($tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Get-WingetVersion {
    if (-not $script:WingetExe) { return $null }
    $result = Invoke-WingetCapture -WingetArgs @('--version') -TimeoutSec ([math]::Min(15, $TimeoutSeconds))
    if ($result.Code -eq 0) {
        $version = @($result.Output | Where-Object { "$($_.ToString().Trim())" } | Select-Object -First 1)
        if ($version.Count -gt 0) { return "$($version[0])".Trim() }
    }
    return $null
}

function Find-TableHeader {
    # Case-insensitive: localized winget output prints e.g. German "ID"
    # instead of "Id", which a case-sensitive IndexOf would never find.
    param([string[]]$Lines, [string[]]$Columns)
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $misses = 0
        foreach ($col in $Columns) {
            if ($Lines[$i].IndexOf($col, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { $misses++ }
        }
        if ($misses -eq 0) { return $i }
    }
    return -1
}

function Find-HeaderIndex {
    # Locale-tolerant column lookup: the earliest case-insensitive position of
    # any spelling of a winget table column header.
    # Synonyms must stay pure ASCII. This script ships as UTF-8 without BOM and
    # Windows PowerShell 5.1 decodes it with the ANSI code page, so a literal
    # like 'Verfuegbar' typed with an umlaut would be corrupted at parse time
    # and could never match. Non-Latin locales are covered structurally below.
    param([string]$Header, [string[]]$Synonyms)
    if (-not $Header) { return -1 }
    $best = -1
    foreach ($word in $Synonyms) {
        if (-not $word) { continue }
        $idx = $Header.IndexOf($word, [System.StringComparison]::OrdinalIgnoreCase)
        if ($idx -ge 0 -and ($best -lt 0 -or $idx -lt $best)) { $best = $idx }
    }
    return $best
}

function Get-DashOnlyLineIndex {
    # winget prints a dashed rule directly under every table header. The rule
    # is pure punctuation, so it is the one locale-independent anchor in the
    # output: German "ID/Verfuegbar/Quelle", Japanese or Cyrillic headers all
    # sit right above it. Returns the rule's line index, or -1.
    param([string[]]$Lines)
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $text = "$($Lines[$i])".Trim()
        if ($text.Length -lt 3) { continue }
        if ($text -match '^[-\u2010-\u2015\u2500-\u257F]+$') { return $i }
    }
    return -1
}

function Get-TableHeaderIndex {
    # The table header is the nearest non-empty line above the dashed rule.
    param([string[]]$Lines)
    $rule = Get-DashOnlyLineIndex -Lines $Lines
    if ($rule -lt 1) { return -1 }
    for ($i = $rule - 1; $i -ge 0; $i--) {
        if ("$($Lines[$i])".Trim()) { return $i }
    }
    return -1
}

function Find-WingetTableHeader {
    # Locale-independent detection first (dashed-rule anchor), then the English
    # keyword search as a legacy fallback for output printed without a rule.
    param([string[]]$Lines)
    $idx = Get-TableHeaderIndex -Lines $Lines
    if ($idx -ge 0) { return $idx }
    return Find-TableHeader -Lines $Lines -Columns @('Name', 'Id', 'Version')
}

function Resolve-NoTableMeaning {
    # No dashed rule means winget printed no table at all.  With exit code 0
    # that is normally a one-line "nothing found" notice in the console
    # language (German: "Kein installiertes Paket gefunden ..."), which must
    # not be reported as a parse failure - and must not poison the scan cache.
    # Only output that still looks tabular is a genuine parse failure.
    param([string[]]$Lines)
    $meaningful = @($Lines | ForEach-Object { "$_" } | Where-Object { "$($_.Trim())" })
    $unrecognized = @($meaningful | Where-Object { $_ -notmatch $script:NoTableNoisePattern })
    if ($unrecognized.Count -eq 0) {
        return @{ Empty = $true; Detail = '' }
    }
    # A table is recognised by ALIGNMENT (>= 2 spaces between columns), never
    # by line count: msstore's agreements preamble is three prose lines with
    # single spaces only and must not be mistaken for a table.
    $columnish = @($unrecognized | Where-Object { $_ -match '\S\s{2,}\S' })
    $looksTabular = $columnish.Count -ge 2
    return @{ Empty = (-not $looksTabular); Detail = "$($unrecognized[0])" }
}

function Get-HeaderColumnStarts {
    # Structural, locale-independent column detection: the first non-space,
    # then every position where a run of >= MinGap spaces is followed by a
    # non-space. Mirrors OpenUEM's rule of never depending on localized text
    # when a structural property can carry the information; winget's column
    # order (Name, Id, Version[, Available][, Source]) is stable upstream.
    param([string]$Header, [int]$MinGap = 2)
    $starts = @()
    if (-not $Header) { return $starts }
    $first = 0
    while ($first -lt $Header.Length -and $Header[$first] -eq ' ') { $first++ }
    if ($first -ge $Header.Length) { return $starts }
    $starts += $first
    for ($i = $first + 1; $i -lt $Header.Length; $i++) {
        if ($Header[$i] -eq ' ') { continue }
        $gap = 0
        $p = $i - 1
        while ($p -ge 0 -and $Header[$p] -eq ' ') { $gap++; $p-- }
        if ($gap -ge $MinGap) { $starts += $i }
    }
    return $starts
}

function Get-HeaderStarts {
    # Column starts for any locale: prefer real column gaps (>= 2 spaces) and
    # fall back to single-space gaps for locales whose headers are packed.
    param([string]$Header, [int]$MinColumns = 3)
    $starts = @(Get-HeaderColumnStarts -Header $Header -MinGap 2)
    if ($starts.Count -lt $MinColumns) {
        $starts = @(Get-HeaderColumnStarts -Header $Header -MinGap 1)
    }
    return $starts
}

function Get-DataLineCount {
    param([string[]]$Lines, [int]$DataStart)
    $count = 0
    for ($i = $DataStart; $i -lt $Lines.Count; $i++) {
        $line = "$($Lines[$i])"
        if (-not $line.Trim()) { continue }
        if ($line -match '^[-\s]+$') { continue }
        $count++
    }
    return $count
}

function Measure-IdColumnHits {
    # Scores a candidate layout by how many data rows carry a syntactically
    # valid package id in the proposed Id column.
    param([string[]]$Lines, [int]$DataStart, [int]$IdStart, [int]$IdEnd)
    if ($IdEnd -le $IdStart) { return 0 }
    $hits = 0
    for ($i = $DataStart; $i -lt $Lines.Count; $i++) {
        $line = "$($Lines[$i])"
        if (-not $line.Trim()) { continue }
        if ($line -match '^[-\s]+$') { continue }
        if ($line.Length -lt $IdEnd) { continue }
        if (Test-PackageToken -Token $line.Substring($IdStart, $IdEnd - $IdStart).Trim()) { $hits++ }
    }
    return $hits
}

function Resolve-TableColumns {
    # Chooses the Name/Id/Version columns for an arbitrary locale. Candidates
    # are the ASCII synonyms and the structural split; the layout that yields
    # the most valid package ids wins, so a wrong guess can never silently
    # produce garbage rows - it fails loudly instead.
    param(
        [string]$Header,
        [string[]]$Lines,
        [int]$DataStart,
        [string[]]$NameSynonyms,
        [string[]]$IdSynonyms,
        [string[]]$VersionSynonyms
    )
    $candidates = @()
    $synName = Find-HeaderIndex -Header $Header -Synonyms $NameSynonyms
    $synId = Find-HeaderIndex -Header $Header -Synonyms $IdSynonyms
    $synVersion = Find-HeaderIndex -Header $Header -Synonyms $VersionSynonyms
    if ($synName -ge 0 -and $synId -gt $synName -and $synVersion -gt $synId) {
        $candidates += , @($synName, $synId, $synVersion)
    }
    $starts = @(Get-HeaderStarts -Header $Header -MinColumns 3)
    if ($starts.Count -ge 3 -and $starts[1] -gt $starts[0] -and $starts[2] -gt $starts[1]) {
        $candidates += , @($starts[0], $starts[1], $starts[2])
    }
    if ($candidates.Count -eq 0) { return $null }
    if ((Get-DataLineCount -Lines $Lines -DataStart $DataStart) -eq 0) {
        # Header-only table (nothing installed / nothing to upgrade): the
        # layout cannot be scored, so take the first candidate.
        return [pscustomobject]@{
            Name = $candidates[0][0]; Id = $candidates[0][1]; Version = $candidates[0][2]
        }
    }
    $best = $null
    $bestHits = 0
    foreach ($candidate in $candidates) {
        $hits = Measure-IdColumnHits -Lines $Lines -DataStart $DataStart -IdStart $candidate[1] -IdEnd $candidate[2]
        if ($hits -gt $bestHits) { $bestHits = $hits; $best = $candidate }
    }
    if (-not $best) { return $null }
    return [pscustomobject]@{
        Name = $best[0]; Id = $best[1]; Version = $best[2]
    }
}

function Test-PackageSegment {
    param([object]$Value)
    if ($null -eq $Value -or $Value -isnot [string]) { return $false }
    $text = [string]$Value
    if ($text.Length -lt 1 -or $text.Length -gt 255 -or $text -eq '.' -or $text -eq '..') { return $false }
    if ($text.StartsWith('-') -or $text.StartsWith('~') -or
        $text.StartsWith('/') -or $text.StartsWith('@')) { return $false }
    return $text -match '^[A-Za-z0-9._+:~@-]+\z'
}

function Test-PackageToken {
    param([object]$Token)
    if ($null -eq $Token -or $Token -isnot [string]) { return $false }
    $text = [string]$Token
    if ($text.Length -lt 1 -or $text.Length -gt 255 -or $text.Contains('\')) { return $false }
    $slashCount = @($text.ToCharArray() | Where-Object { $_ -eq '/' }).Count
    if ($slashCount -eq 0) { return Test-PackageSegment -Value $text }
    if ($slashCount -ne 1 -or -not $text.StartsWith('@')) { return $false }
    $parts = $text.Substring(1).Split('/')
    if ($parts.Count -ne 2) { return $false }
    $scopeOk = Test-PackageSegment -Value $parts[0]
    $packageOk = Test-PackageSegment -Value $parts[1]
    return ($scopeOk -and $packageOk)
}

function Convert-WingetList {
    param([string[]]$Lines)
    $script:LastTableHeaderIndex = -1
    $script:LastTableColumnsResolved = $false
    $rows = @()
    if ($Lines.Count -lt 2) { return $rows }
    $start = Find-WingetTableHeader -Lines $Lines
    if ($start -lt 0) { return $rows }
    $script:LastTableHeaderIndex = $start
    $header = $Lines[$start]
    $cols = Resolve-TableColumns -Header $header -Lines $Lines -DataStart ($start + 1) `
        -NameSynonyms @('Name', 'Nom', 'Nombre', 'Nome', 'Naam', 'Namn', 'Nazwa', 'Nev', 'Nimi', 'Ad') `
        -IdSynonyms @('Id', 'Identifiant', 'Identificador', 'Identyfikator', 'Kennung') `
        -VersionSynonyms @('Vers')
    if (-not $cols) { return $rows }
    $script:LastTableColumnsResolved = $true
    $idxName = $cols.Name
    $idxId = $cols.Id
    $idxVersion = $cols.Version
    $idxSource = -1
    $starts = @(Get-HeaderStarts -Header $header -MinColumns 3)
    if ($starts.Count -ge 5 -and $starts[$starts.Count - 1] -gt $idxVersion) {
        $idxSource = $starts[$starts.Count - 1]
    }
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0) { continue }
        if ($line -match '^[-\s]+$') { continue }
        if ($line.Length -le $idxVersion) { continue }
        $name = $line.Substring(0, $idxId).Trim()
        $id = $line.Substring($idxId, $idxVersion - $idxId).Trim()
        if (-not (Test-PackageToken -Token $id)) {
            $script:InvalidPackageIdCount = $script:InvalidPackageIdCount + 1
            continue
        }
        # A version never contains whitespace, so the first token after the
        # version column is the installed version for every locale. The
        # remaining columns (Available, Source) are optional and may be absent.
        $rest = @($line.Substring($idxVersion).Trim() -split '\s+' | Where-Object { $_ })
        $version = ''
        if ($rest.Count -ge 1) { $version = "$($rest[0])" }
        $source = ''
        if ($idxSource -ge 0 -and $idxSource -lt $line.Length) {
            $sourceTokens = @($line.Substring($idxSource).Trim() -split '\s+' | Where-Object { $_ })
            if ($sourceTokens.Count -ge 1) { $source = "$($sourceTokens[0])" }
        }
        if (-not $source -and $rest.Count -ge 2) {
            # No Source column in this header: winget sources are the only
            # tokens that can end a list row.
            $last = "$($rest[$rest.Count - 1])"
            if ($last -eq 'winget' -or $last -eq 'msstore') { $source = $last }
        }
        $rows += [pscustomobject]@{
            id = $id; name = $name; version = $version
            source = $source; scope = 'unknown'
        }
    }
    return $rows
}

function Convert-WingetUpgrade {
    param([string[]]$Lines)
    $script:LastTableHeaderIndex = -1
    $script:LastTableColumnsResolved = $false
    $rows = @()
    if ($Lines.Count -lt 2) { return $rows }
    $start = Find-WingetTableHeader -Lines $Lines
    if ($start -lt 0) { return $rows }
    $script:LastTableHeaderIndex = $start
    $header = $Lines[$start]
    $cols = Resolve-TableColumns -Header $header -Lines $Lines -DataStart ($start + 1) `
        -NameSynonyms @('Name', 'Nom', 'Nombre', 'Nome', 'Naam', 'Namn', 'Nazwa', 'Nev', 'Nimi', 'Ad') `
        -IdSynonyms @('Id', 'Identifiant', 'Identificador', 'Identyfikator', 'Kennung') `
        -VersionSynonyms @('Vers')
    if (-not $cols) { return $rows }
    # The Available column is the next column after Version; winget keeps the
    # order Name, Id, Version, Available[, Source] in every locale.
    $idxAvail = -1
    $starts = @(Get-HeaderStarts -Header $header -MinColumns 4)
    if ($starts.Count -ge 4 -and $starts[3] -gt $cols.Version) {
        $idxAvail = $starts[3]
    } else {
        $idxAvail = Find-HeaderIndex -Header $header -Synonyms @('Avail', 'Verf', 'Disponib', 'Dostup')
    }
    if ($idxAvail -le $cols.Version) { return $rows }
    $script:LastTableColumnsResolved = $true
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0) { continue }
        if ($line -match '^[-\s]+$') { continue }
        if ($line.Length -le $idxAvail) { continue }
        $name = $line.Substring(0, $cols.Id).Trim()
        $id = $line.Substring($cols.Id, $cols.Version - $cols.Id).Trim()
        if (-not (Test-PackageToken -Token $id)) {
            $script:InvalidPackageIdCount = $script:InvalidPackageIdCount + 1
            continue
        }
        $installed = ($line.Substring($cols.Version, $idxAvail - $cols.Version).Trim() -split '\s+')[0]
        $availableTokens = @($line.Substring($idxAvail).Trim() -split '\s+' | Where-Object { $_ })
        $available = ''
        if ($availableTokens.Count -ge 1) { $available = "$($availableTokens[0])" }
        # The owning source is the last token of an upgrade row when present.
        $source = ''
        if ($availableTokens.Count -ge 2) {
            $last = "$($availableTokens[$availableTokens.Count - 1])"
            if ($last -eq 'winget' -or $last -eq 'msstore') { $source = $last }
        }
        $rows += [pscustomobject]@{
            id = $id; name = $name
            installed_version = $installed
            available_version = $available
            source = $source
        }
    }
    return $rows
}

function Get-WingetScopeMap {
    $map = @{}
    $complete = $true
    $conflict = $false
    foreach ($scope in @('machine', 'user')) {
        $result = Invoke-WingetCapture -WingetArgs @('list', '--scope', $scope, '--source', 'winget',
            '--disable-interactivity', '--accept-source-agreements') -TimeoutSec $TimeoutSeconds
        if ($result.Code -ne 0) {
            $complete = $false
            continue
        }
        $lines = @($result.Output | ForEach-Object { "$_" })
        $probe = @(Convert-WingetList -Lines $lines)
        if ($script:LastTableHeaderIndex -lt 0) {
            $meaning = Resolve-NoTableMeaning -Lines $lines
            if (-not $meaning.Empty) {
                $complete = $false
            } elseif ($meaning.Detail) {
                # A one-line "nothing found" notice is informational only.
                Write-Log "winget list --scope $scope reported: $($meaning.Detail)"
            }
            continue
        }
        if (-not $script:LastTableColumnsResolved) { $complete = $false; continue }
        foreach ($entry in $probe) {
            if (-not $entry.id) { continue }
            if ($map.ContainsKey($entry.id) -and $map[$entry.id] -ne $scope) {
                $map[$entry.id] = 'unknown'
                $conflict = $true
            } elseif (-not $map.ContainsKey($entry.id)) {
                $map[$entry.id] = $scope
            }
        }
    }
    return @{ Map = $map; Complete = $complete; Conflict = $conflict }
}

function Confirm-WingetSourceAgreements {
    # Windows records the Microsoft Store source acceptance per user and never
    # for LocalSystem, so --accept-source-agreements does not persist it across
    # runs.  `winget source update` is the one automatic way to push it, so try
    # exactly once per scan and report the outcome instead of failing the scan.
    $result = Invoke-WingetCapture -WingetArgs @('source', 'update',
        '--accept-source-agreements', '--disable-interactivity') `
        -TimeoutSec ([math]::Min(120, $TimeoutSeconds))
    if ($result.Code -eq 0) {
        Write-Log 'winget source agreements accepted (winget source update)'
        return $true
    }
    Write-Log ("winget source agreements could not be accepted automatically (exit " +
        "$($result.Code)): $(@($result.Output)[0])") 'Warning'
    return $false
}

function Get-WingetListProbe {
    # One `winget list` probe for a single source. An empty source is not an
    # error (APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND), and output that
    # cannot be parsed is reported instead of silently yielding no rows.
    param([string]$Source)
    $result = Invoke-WingetCapture -WingetArgs @('list', '--source', $Source,
        '--disable-interactivity', '--accept-source-agreements') -TimeoutSec $TimeoutSeconds
    $probe = @{ Rows = @(); Ok = $true; Error = ''; Agreements = $false }
    if ($result.Code -eq 0) {
        $lines = @($result.Output | ForEach-Object { "$_" })
        $probe.Agreements = [bool](@($lines | Where-Object { $_ -match $script:SourceAgreementPattern }).Count -gt 0)
        $probe.Rows = @(Convert-WingetList -Lines $lines)
        if ($script:LastTableHeaderIndex -lt 0) {
            $meaning = Resolve-NoTableMeaning -Lines $lines
            if (-not $meaning.Empty) {
                $probe.Ok = $false
                $probe.Error = ("winget list ($Source) table header not recognized " +
                    "(unsupported locale?): $($meaning.Detail)")
            } elseif ($meaning.Detail) {
                # Source has nothing installed: a notice, not a parse failure.
                Write-Log "winget list --source $Source reported: $($meaning.Detail)"
            }
        } elseif (-not $script:LastTableColumnsResolved) {
            $probe.Ok = $false
            $probe.Error = "winget list ($Source) columns not resolved (unsupported locale?)"
        }
    } elseif ($script:NoAppsFoundCodes -notcontains $result.Code) {
        $probe.Ok = $false
        $probe.Error = "winget list ($Source) exit $($result.Code): $(@($result.Output)[0])"
    }
    return $probe
}

function Invoke-WingetScan {
    $script:InvalidPackageIdCount = 0
    $version = Get-WingetVersion
    if (-not $version) {
        return @{
            pm_available = $false; pm_version = ''; error = 'winget (App Installer) not available'
            installed = @(); upgrades = @(); scopeMap = @{}
            cacheable = $false; partial = $true
        }
    }
    $installed = @()
    $upgrades = @()
    $errorText = ''
    $cacheable = $true
    $partial = $false

    $merged = New-Object System.Collections.ArrayList
    $mergedIds = @{}
    foreach ($source in $script:WingetSources) {
        $countBefore = $script:InvalidPackageIdCount
        $probe = Get-WingetListProbe -Source $source
        if ($probe.Agreements -and -not $script:AgreementsConfirmed) {
            # One acceptance attempt, then one re-probe: a source that needs an
            # interactive acceptance must not turn into a repeated prompt storm.
            $script:AgreementsConfirmed = Confirm-WingetSourceAgreements
            if ($script:AgreementsConfirmed) { $probe = Get-WingetListProbe -Source $source }
        }
        if ($probe.Agreements) {
            Write-Log ("source '$source' requires its terms to be accepted interactively " +
                '(Windows does not persist that acceptance for the LocalSystem account); ' +
                "packages from this source are skipped - accept once as the interactive user " +
                'or run this collector with -NoStoreSource') 'Warning'
        }
        if (-not $probe.Ok) {
            if ($errorText) { $errorText += '; ' }
            $errorText += $probe.Error
            $cacheable = $false; $partial = $true
        }
        foreach ($row in $probe.Rows) {
            if (-not $row.id -or $mergedIds.ContainsKey($row.id)) { continue }
            $mergedIds[$row.id] = $true
            $row.source = $source
            [void]$merged.Add($row)
        }
        $skipped = $script:InvalidPackageIdCount - $countBefore
        if ($source -ne 'winget') {
            # A secondary source can legitimately report entries that carry no
            # actionable id (MSIX or ARP paths). Those rows are skipped, not a
            # parse failure; only the primary source stays fail-closed.
            $script:InvalidPackageIdCount = $countBefore
            if ($skipped -gt 0) {
                Write-Log "$skipped row(s) from source '$source' had no actionable package id; skipped" 'Warning'
            }
        }
    }
    $installed = @($merged)

    $countBeforeUpgrade = $script:InvalidPackageIdCount
    # Unrestricted by source: this is the set of packages winget can actually
    # upgrade, whether or not winget installed them and whichever shop owns
    # them. Rows without an actionable id are dropped below.
    $upRes = Invoke-WingetCapture -WingetArgs @('upgrade', '--include-unknown',
        '--disable-interactivity', '--accept-source-agreements') -TimeoutSec $TimeoutSeconds
    $noUpdateCodes = @(65535, -1, -1978335189, 0x8A15002B)
    if ($upRes.Code -eq 0) {
        $upLines = @($upRes.Output | ForEach-Object { "$_" })
        $upgrades = @(Convert-WingetUpgrade -Lines $upLines)
        if ($script:LastTableHeaderIndex -ge 0 -and -not $script:LastTableColumnsResolved) {
            if ($errorText) { $errorText += '; ' }
            $errorText += 'winget upgrade columns not resolved (unsupported locale?)'
            $cacheable = $false; $partial = $true
        } elseif ($script:LastTableHeaderIndex -lt 0) {
            # No table at all: either "nothing to upgrade" or unparseable output.
            $meaning = Resolve-NoTableMeaning -Lines $upLines
            if (-not $meaning.Empty) {
                if ($errorText) { $errorText += '; ' }
                $errorText += "winget upgrade output not recognized: $($meaning.Detail)"
                $cacheable = $false; $partial = $true
            } elseif ($meaning.Detail) {
                Write-Log "winget upgrade reported: $($meaning.Detail)"
            }
        }
    } elseif ($noUpdateCodes -notcontains $upRes.Code) {
        if ($errorText) { $errorText += '; ' }
        $errorText += "winget upgrade exit $($upRes.Code): $(@($upRes.Output)[0])"
        $cacheable = $false; $partial = $true
    }
    $skippedUpgrade = $script:InvalidPackageIdCount - $countBeforeUpgrade
    $script:InvalidPackageIdCount = $countBeforeUpgrade
    if ($skippedUpgrade -gt 0) {
        Write-Log "$skippedUpgrade upgrade row(s) had no actionable package id; skipped" 'Warning'
    }

    $scopeInfo = @{ Map = @{}; Complete = $true; Conflict = $false }
    if ($installed.Count -gt 0) { $scopeInfo = Get-WingetScopeMap }
    if (-not $scopeInfo.Complete -or $scopeInfo.Conflict) {
        # Scope is optional metadata, not inventory availability. Keep valid
        # package/upgrade rows and mark affected entries scope=unknown below.
        Write-Log 'winget installation scope is ambiguous; using scope=unknown metadata' 'Warning'
    }
    foreach ($entry in $installed) {
        # Store packages are per-user by construction and the scope probe only
        # covers the winget-repo source, so do not warn for them.
        if ("$($entry.source)" -eq 'msstore') { continue }
        if (-not $scopeInfo.Map.ContainsKey($entry.id)) {
            Write-Log "winget scope unknown for $($entry.id); using scope=unknown metadata" 'Warning'
        }
    }
    if ($script:InvalidPackageIdCount -gt 0) {
        if ($errorText) { $errorText += '; ' }
        $errorText += 'winget returned an unsafe package id; scan is ambiguous'
        $cacheable = $false; $partial = $true
    }

    return @{
        pm_available = $true; pm_version = $version; error = $errorText
        installed = $installed; upgrades = $upgrades; scopeMap = $scopeInfo.Map
        cacheable = $cacheable; partial = $partial
    }
}

function Test-CachePayload {
    param([string]$Path)
    try {
        $cached = @(Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
        if ($cached.Count -eq 0) { return $false }
        foreach ($row in $cached) {
            if ("$($row.error)" -or "$($row.manager_error)") { return $false }
            if ($null -eq $row.id -or $row.id -isnot [string]) { return $false }
            if ($row.id -and -not (Test-PackageToken -Token $row.id)) { return $false }
            # A version is a single token. Whitespace here means the payload
            # came from a parser that read a column range spanning two columns
            # (the installed version plus the available one), which must never
            # be replayed from cache.
            if ("$($row.version)" -match '\s') { return $false }
            if ("$($row.available_version)" -match '\s') { return $false }
        }
        $represented = @($cached | Where-Object { $_.manager -eq 'winget' })
        if ($represented.Count -eq 0) { return $false }
        $valid = @($represented | Where-Object {
            $null -ne $_.manager_available -and $null -ne $_.manager_version -and $null -ne $_.manager_error
        })
        return ($valid.Count -gt 0)
    } catch { return $false }
}

function New-StateRow {
    param($Scan)
    return [pscustomobject]@{
        id = ''; name = ''; version = ''; available_version = ''
        is_upgradable = $false; source = 'winget'; manager = 'winget'; scope = ''
        pm_available = [bool]$Scan.pm_available; pm_version = "$($Scan.pm_version)"
        error = "$($Scan.error)"; manager_available = [bool]$Scan.pm_available
        manager_version = "$($Scan.pm_version)"; manager_error = "$($Scan.error)"
    }
}

# Logging is initialized before discovery, cache writes, or any winget call.
try {
    Initialize-Logging -Directory $LogDir -Prefix 'winget-collector'
} catch {
    $scan = @{ pm_available = $false; pm_version = ''; error = "secure logging unavailable; scan refused: $($_.Exception.Message)" }
    ConvertTo-Json -InputObject @((New-StateRow -Scan $scan)) -Depth 6 -Compress
    exit 0
}

$script:WingetExe = Find-WingetExe
# Log the resolved executable so a per-user execution alias from another
# profile (possible when the agent runs as SYSTEM) is visible in the log.
Write-Log "winget resolved to: $script:WingetExe"
$cacheFile = Join-Path $CacheDir 'last-scan.json'
# The cache is only replayed from a secure directory: an unverified cache
# path (reparse point, user-writable directory) must not feed inventory.
if (-not (Test-SecureDirectory -Path $CacheDir)) {
    Write-Log "cache directory unsafe or unwritable; cache ignored: $CacheDir" 'Warning'
} elseif (-not $NoCache -and (Test-Path -LiteralPath $cacheFile)) {
    try {
        $cacheFileItem = Get-Item -LiteralPath $cacheFile
        $age = (Get-Date) - $cacheFileItem.LastWriteTime
        # A payload written by an older parser must never be replayed after an
        # upgrade: it can carry pre-fix rows (for example "1.0.0   1.1.0" in
        # the installed-version field) and would shadow the fixed parser for a
        # day. Deployment rewrites this script, so its timestamp marks the
        # parser generation.
        $cacheStale = $false
        $scriptPath = "$($MyInvocation.MyCommand.Path)"
        if ($scriptPath -and (Test-Path -LiteralPath $scriptPath) -and
            (Get-Item -LiteralPath $scriptPath).LastWriteTime -gt $cacheFileItem.LastWriteTime) {
            $cacheStale = $true
        }
        if ($cacheStale) {
            Write-Log 'cache predates the current collector script; re-scanning' 'Info'
        } elseif ($age.TotalDays -lt 1 -and (Test-CachePayload -Path $cacheFile)) {
            $cached = @(Get-Content -LiteralPath $cacheFile -Raw | ConvertFrom-Json)
            ConvertTo-Json -InputObject @($cached) -Depth 6 -Compress
            exit 0
        }
    } catch { Write-Log "ignoring invalid cache: $($_.Exception.Message)" 'Warning' }
}

try {
    $scan = Invoke-WingetScan
    $upgradeById = @{}
    foreach ($u in $scan.upgrades) { $upgradeById[$u.id] = $u }
    $rows = @()
    foreach ($entry in $scan.installed) {
        $upgrade = $null
        if ($entry.id -and $upgradeById.ContainsKey($entry.id)) { $upgrade = $upgradeById[$entry.id] }
        $scope = if ($scan.scopeMap.ContainsKey($entry.id)) { "$($scan.scopeMap[$entry.id])" } else { 'unknown' }
        $rows += [pscustomobject]@{
            id = "$($entry.id)"; name = "$($entry.name)"; version = "$($entry.version)"
            available_version = $(if ($upgrade) { "$($upgrade.available_version)" } else { '' })
            is_upgradable = [bool]$upgrade; source = "$(if ("$($entry.source)" -eq 'msstore') { 'msstore' } else { 'winget' })"
            manager = 'winget'; scope = $scope
            pm_available = [bool]$scan.pm_available; pm_version = "$($scan.pm_version)"; error = "$($scan.error)"
            manager_available = [bool]$scan.pm_available; manager_version = "$($scan.pm_version)"
            manager_error = "$($scan.error)"
        }
    }
    $installedIds = @($scan.installed | ForEach-Object { $_.id })
    foreach ($u in $scan.upgrades) {
        if ($installedIds -contains $u.id) { continue }
        $scope = if ($scan.scopeMap.ContainsKey($u.id)) { "$($scan.scopeMap[$u.id])" } else { 'unknown' }
        $rows += [pscustomobject]@{
            id = "$($u.id)"; name = "$($u.name)"; version = "$($u.installed_version)"
            available_version = "$($u.available_version)"; is_upgradable = $true
            source = "$(if ("$($u.source)" -eq 'msstore') { 'msstore' } else { 'winget' })"
            manager = 'winget'; scope = $scope
            pm_available = [bool]$scan.pm_available; pm_version = "$($scan.pm_version)"; error = "$($scan.error)"
            manager_available = [bool]$scan.pm_available; manager_version = "$($scan.pm_version)"
            manager_error = "$($scan.error)"
        }
    }
    # Package rows carry manager_* state.  Add a state-only row only when
    # this provider has no package rows, avoiding redundant provider states.
    if ($rows.Count -eq 0) { $rows += New-StateRow -Scan $scan }

    if ($scan.cacheable -and -not $scan.partial -and [string]::IsNullOrEmpty([string]$scan.error)) {
        if (-not (Test-SecureDirectory -Path $CacheDir)) { throw "unsafe cache directory: $CacheDir" }
        $tempFile = Join-Path $CacheDir ('.last-scan-' + [guid]::NewGuid().ToString('N') + '.tmp')
        try {
            $stream = [System.IO.File]::Open($tempFile, [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $stream.Dispose()
            ConvertTo-Json -InputObject @($rows) -Depth 6 | Set-Content -LiteralPath $tempFile -Encoding UTF8
            Move-Item -LiteralPath $tempFile -Destination $cacheFile -Force -ErrorAction Stop
        } finally {
            if (Test-Path -LiteralPath $tempFile) { Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue }
        }
    } else {
        Write-Log 'scan failed, partial, or ambiguous - result intentionally not cached' 'Warning'
    }
    ConvertTo-Json -InputObject @($rows) -Depth 6 -Compress
    exit 0
} catch {
    Write-Log "collector failed: $($_.Exception.Message)" 'Error'
    $scan = @{ pm_available = $false; pm_version = ''; error = "collector failed; scan not cached: $($_.Exception.Message)" }
    ConvertTo-Json -InputObject @((New-StateRow -Scan $scan)) -Depth 6 -Compress
    exit 0
}
