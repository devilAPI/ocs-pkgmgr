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

function Initialize-Logging {
    param([string]$Directory, [string]$Prefix)
    if (-not (Test-SecureDirectory -Path $Directory)) {
        throw "secure log directory is unavailable or unsafe: $Directory ($($script:SecureDirReason))"
    }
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
    # Locale-tolerant column lookup: the earliest case-insensitive position
    # of any localized spelling of a winget table column header.
    param([string]$Header, [string[]]$Synonyms)
    $best = -1
    foreach ($word in $Synonyms) {
        $idx = $Header.IndexOf($word, [System.StringComparison]::OrdinalIgnoreCase)
        if ($idx -ge 0 -and ($best -lt 0 -or $idx -lt $best)) { $best = $idx }
    }
    return $best
}

function Get-HeaderColumnStarts {
    # Structural (locale-independent) column detection: every position where
    # a run of >= 2 spaces is followed by a non-space, plus position 0. Used
    # as a fallback when no localized synonym matches, mirroring the spirit
    # of OpenUEM's approach: never depend on localized display text when a
    # structural property can carry the information instead.
    param([string]$Header)
    $starts = @(0)
    for ($i = 2; $i -lt $Header.Length; $i++) {
        if ($Header[$i] -ne ' ' -and $Header[$i - 1] -eq ' ' -and $Header[$i - 2] -eq ' ') {
            $starts += $i
        }
    }
    return $starts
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
    $rows = @()
    if ($Lines.Count -lt 3) { return $rows }
    $start = Find-TableHeader -Lines $Lines -Columns @('Name', 'Id', 'Version')
    if ($start -lt 0) { return $rows }
    $header = $Lines[$start]
    $idxName = Find-HeaderIndex -Header $header -Synonyms @('Name', 'Nom', 'Nombre')
    $idxId = Find-HeaderIndex -Header $header -Synonyms @('Id', 'Identifiant')
    $idxVersion = Find-HeaderIndex -Header $header -Synonyms @('Version', 'Versi[oó]n')
    $idxSource = Find-HeaderIndex -Header $header -Synonyms @('Source', 'Quelle', 'Origen', 'Origine')
    if ($idxName -lt 0 -or $idxId -lt 0 -or $idxVersion -lt 0) {
        # structural fallback for unknown locales: fixed winget column order
        $starts = @(Get-HeaderColumnStarts -Header $header)
        if ($starts.Count -lt 3) { return $rows }
        $idxName = $starts[0]
        $idxId = $starts[1]
        $idxVersion = $starts[2]
        $idxSource = if ($starts.Count -ge 5) { $starts[$starts.Count - 1] } else { -1 }
    }
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0) { continue }
        if ($line -match '^[-\s]+$') { continue }
        if ($line.Length -lt $idxVersion) { continue }
        $name = $line.Substring(0, $idxId).Trim()
        $id = $line.Substring($idxId, $idxVersion - $idxId).Trim()
        if (-not (Test-PackageToken -Token $id)) {
            $script:InvalidPackageIdCount = $script:InvalidPackageIdCount + 1
            continue
        }
        $rest = $line.Substring($idxVersion)
        $source = ''
        if ($idxSource -ge 0 -and $line.Length -gt $idxSource) {
            $source = $line.Substring($idxSource).Trim()
        }
        $version = if ($idxSource -gt $idxVersion) {
            $line.Substring($idxVersion, $idxSource - $idxVersion).Trim()
        } else { $rest.Trim() }
        $rows += [pscustomobject]@{
            id = $id; name = $name; version = $version
            source = $source; scope = 'unknown'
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
    $idxName = Find-HeaderIndex -Header $header -Synonyms @('Name', 'Nom', 'Nombre')
    $idxId = Find-HeaderIndex -Header $header -Synonyms @('Id', 'Identifiant')
    $idxVersion = Find-HeaderIndex -Header $header -Synonyms @('Version', 'Versi[oó]n')
    $idxAvail = Find-HeaderIndex -Header $header -Synonyms @('Available', 'Verf[uü]gbar', 'Disponible', 'Disponibile', 'Dispon[ií]vel')
    if ($idxName -lt 0 -or $idxId -lt 0 -or $idxVersion -lt 0 -or $idxAvail -lt 0) {
        # structural fallback: upgrade table order Name, Id, Version, Available[, Source]
        $starts = @(Get-HeaderColumnStarts -Header $header)
        if ($starts.Count -lt 4) { return $rows }
        $idxName = $starts[0]
        $idxId = $starts[1]
        $idxVersion = $starts[2]
        $idxAvail = $starts[3]
    }
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0) { continue }
        if ($line -match '^[-\s]+$') { continue }
        if ($line.Length -le $idxAvail) { continue }
        $name = $line.Substring(0, $idxId).Trim()
        $id = $line.Substring($idxId, $idxVersion - $idxId).Trim()
        if (-not (Test-PackageToken -Token $id)) {
            $script:InvalidPackageIdCount = $script:InvalidPackageIdCount + 1
            continue
        }
        $installed = $line.Substring($idxVersion, $idxAvail - $idxVersion).Trim()
        $installed = ($installed -split '\s+')[0]
        $available = $line.Substring($idxAvail).Trim()
        $available = ($available -split '\s+')[0]
        $rows += [pscustomobject]@{
            id = $id; name = $name
            installed_version = $installed
            available_version = $available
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
        if ((Find-TableHeader -Lines $lines -Columns @('Name', 'Id', 'Version')) -lt 0) {
            $meaningful = @($lines | Where-Object { "$($_.Trim())" })
            if ($meaningful.Count -gt 0 -and
                @($meaningful | Where-Object { $_ -notmatch 'No installed package|No package|no applicable|Keine|Aucune|No hay|Nessun|Ning' }).Count -gt 0) {
                $complete = $false
            }
            continue
        }
        foreach ($entry in @(Convert-WingetList -Lines $lines)) {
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

    $listRes = Invoke-WingetCapture -WingetArgs @('list', '--source', 'winget',
        '--disable-interactivity', '--accept-source-agreements') -TimeoutSec $TimeoutSeconds
    if ($listRes.Code -eq 0) {
        $listLines = @($listRes.Output | ForEach-Object { "$_" })
        if ((Find-TableHeader -Lines $listLines -Columns @('Name', 'Id', 'Version')) -ge 0) {
            $installed = @(Convert-WingetList -Lines $listLines)
        } else {
            $errorText = 'winget table header not recognized (unsupported locale?)'
            $cacheable = $false; $partial = $true
        }
    } else {
        $errorText = "winget list exit $($listRes.Code): $(@($listRes.Output)[0])"
        $cacheable = $false; $partial = $true
    }

    $upRes = Invoke-WingetCapture -WingetArgs @('upgrade', '--include-unknown', '--source', 'winget',
        '--disable-interactivity', '--accept-source-agreements') -TimeoutSec $TimeoutSeconds
    $noUpdateCodes = @(65535, -1, -1978335189, 0x8A15002B)
    if ($upRes.Code -eq 0) {
        $upLines = @($upRes.Output | ForEach-Object { "$_" })
        if ((Find-TableHeader -Lines $upLines -Columns @('Name', 'Id', 'Version', 'Available')) -ge 0) {
            $upgrades = @(Convert-WingetUpgrade -Lines $upLines)
        } else {
            $meaningful = @($upLines | Where-Object { "$($_.Trim())" })
            $unrecognized = @($meaningful | Where-Object { $_ -notmatch 'No available upgrade|No applicable|already up.to.date|Keine|Aucune|No hay|Ning' })
            if ($unrecognized.Count -gt 0) {
                if ($errorText) { $errorText += '; ' }
                $errorText += 'winget upgrade output not recognized'
                $cacheable = $false; $partial = $true
            }
        }
    } elseif ($noUpdateCodes -notcontains $upRes.Code) {
        if ($errorText) { $errorText += '; ' }
        $errorText += "winget upgrade exit $($upRes.Code): $(@($upRes.Output)[0])"
        $cacheable = $false; $partial = $true
    }

    $scopeInfo = @{ Map = @{}; Complete = $true; Conflict = $false }
    if ($installed.Count -gt 0) { $scopeInfo = Get-WingetScopeMap }
    if (-not $scopeInfo.Complete -or $scopeInfo.Conflict) {
        # Scope is optional metadata, not inventory availability. Keep valid
        # package/upgrade rows and mark affected entries scope=unknown below.
        Write-Log 'winget installation scope is ambiguous; using scope=unknown metadata' 'Warning'
    }
    foreach ($entry in $installed) {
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
        $age = (Get-Date) - (Get-Item -LiteralPath $cacheFile).LastWriteTime
        if ($age.TotalDays -lt 1 -and (Test-CachePayload -Path $cacheFile)) {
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
            is_upgradable = [bool]$upgrade; source = 'winget'; manager = 'winget'; scope = $scope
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
            source = 'winget'; manager = 'winget'; scope = $scope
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
