<#
.SYNOPSIS
  Homebrew-on-WSL2 inventory collector for the OCS Inventory v3 pkgmgr
  extension (Windows).

.DESCRIPTION
  Homebrew has no native Windows support. This provider therefore runs a
  bounded wsl.exe -> bash -lc -> brew pipeline inside the Windows user's
  default WSL distro. It collects installed formulae and casks, pending
  upgrades, the brew version and (when one cheap info call succeeds) formula
  tap origins, then prints ONE single-line JSON array on stdout.

INTEGRATION CONTRACT (backend integration is intentionally not done here)
  - Stage this file as C:\ProgramData\OCSInventory\pkgmgr\brew-collector.ps1.
  - Stage pkgmgr-collector.ps1 and brew-runner.ps1 in the same directory.
  - The "PkgMgr WIN" template section should invoke pkgmgr-collector.ps1,
    which calls winget-collector.ps1 and this script from its own directory.
  - For a WIN asset/package whose manager is "brew", the backend must explicitly
    select C:\ProgramData\OCSInventory\pkgmgr\brew-runner.ps1, not
    winget-runner.ps1. Blank-manager Windows jobs remain winget-only; there
    is no combined runner.
  - Bootstrap/template/runner-selection changes belong to the main backend
    integration; this script only supplies the provider contract below.

ROW CONTRACT (14 fields, in this order)
  id, name, version, available_version, is_upgradable, source, manager,
  scope, pm_available, pm_version, error, manager_available,
  manager_version, manager_error

  manager is always "brew". Package rows use scope="user" because a WSL
  distro and its brew installation belong to one Windows user. source is the
  formula tap (for example homebrew/core), "homebrew" when the optional tap
  lookup is unavailable, or "cask" for casks. In this standalone collector
  legacy pm_* mirrors manager_*; the combined wrapper preserves that
  per-provider state and emits primary-provider (winget) rows first.

  A machine without wsl.exe, a usable WSL distro, or a usable brew emits one
  state-only row with manager_available=false and a bounded error. A usable
  brew with zero packages emits one state-only row with
  manager_available=true. When package rows exist they carry the manager
  state themselves and NO additional state-only row is emitted.

SECURITY / BOUNDS
  - Every WSL invocation goes through Invoke-WslCapture with a timeout and
    process-tree kill. There is deliberately NO direct/untimed fallback.
  - Captured output and log lines are bounded; each run gets a unique log
    file created with CreateNew semantics. Diagnostics never go to stdout.
  - Brew-reported package ids are validated before they can enter inventory:
    ordinary slash-free tokens, or one @scope/package form with exactly one
    slash and safe non-'.'/'..' segments. Leading '-', '~', '@' and all
    backslashes/path traversal forms are rejected.
  - WSL distros are per-user. The OCS agent must execute this collector in
    the same Windows user context that owns the default distro; running as
    SYSTEM may not have access to that user's WSL installation.

  Compatible with Windows PowerShell 5.1 and pwsh 7. No real WSL/brew is
  required by the hermetic fixture suite.
#>

[CmdletBinding()]
param(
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

    [string]$LogDir = ''
)

$ErrorActionPreference = 'Stop'
$script:LogWriter = $null
$script:LogFile = ''
$script:WslExe = $null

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
    $candidates = @($Directory)
    if ($Directory -ne (Join-Path ([System.IO.Path]::GetTempPath()) 'ocs-pkgmgr-logs')) {
        $candidates += Join-Path ([System.IO.Path]::GetTempPath()) 'ocs-pkgmgr-logs'
    }
    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        try {
            if (-not (Test-Path $candidate)) {
                New-Item -ItemType Directory -Path $candidate -Force | Out-Null
            }
            $name = 'brew-collector-{0:yyyyMMdd-HHmmss}-{1}-{2}.log' -f `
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
    if (-not $script:LogWriter) { return }
    try {
        $safe = ConvertTo-BoundedText $Message 1000
        $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $safe
        $script:LogWriter.WriteLine($line)
    } catch { }
}

function Close-CollectorLog {
    if ($script:LogWriter) {
        try { $script:LogWriter.Dispose() } catch { }
        $script:LogWriter = $null
    }
}

function Find-WslExe {
    $exe = Get-Command wsl.exe -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $exe -and $env:SystemRoot) {
        # Sysnative matters for a 32-bit PowerShell on 64-bit Windows.
        foreach ($relative in @('Sysnative\wsl.exe', 'System32\wsl.exe')) {
            $candidate = Join-Path $env:SystemRoot $relative
            if (Test-Path $candidate) { $exe = $candidate; break }
        }
    }
    return $exe
}

function Stop-ProcessTree {
    param([int]$ProcessId, [int]$Depth = 0)
    if ($ProcessId -le 0 -or $Depth -gt 6) { return }
    try {
        $taskkill = Get-Command taskkill.exe -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($taskkill) {
            # /T is the Windows process-tree kill (wsl.exe and its children).
            & $taskkill.Source /PID $ProcessId /T /F 2>$null | Out-Null
        } else {
            # POSIX host used by the hermetic tests: recurse through pgrep
            # before killing the parent. Real Windows always uses taskkill.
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
    # Windows PowerShell and wsl.exe may redirect UTF-16LE (with or without
    # a BOM), while pwsh commonly uses UTF-8. Detect before splitting lines.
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
    if (-not (Test-Path $Path)) { return @() }
    $stream = $null
    try {
        $item = Get-Item $Path
        # Share-safe reads matter for nested redirected processes on pwsh:
        # Get-Content can intermittently return nothing while the writer's
        # handle is still being released. The buffer is always bounded.
        $stream = [System.IO.FileStream]::new(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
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
        $truncated = ($read -gt $MaxBytes -or $item.Length -gt $MaxBytes -or $allLines.Count -gt $MaxLines)
        $lines = @($allLines | Select-Object -First $MaxLines)
        if ($truncated) { $lines += '... <output truncated> ...' }
        return $lines
    } catch {
        return @('... <output unreadable> ...')
    } finally {
        if ($stream) { try { $stream.Dispose() } catch { } }
    }
}

function Invoke-WslCapture {
    # The ONLY wsl.exe invocation wrapper in this script. The inner command
    # is passed as one quoted argument; double quotes are forbidden because
    # Start-Process -ArgumentList is a joined command line on PS 5.1.
    param([string]$Command, [int]$TimeoutSec)
    $outFile = $null
    $errFile = $null
    try {
        if ($Command.IndexOf([char]34) -ge 0) {
            return @{ Code = -1; Stdout = @(); Stderr = @('internal error: double quote in WSL command'); Output = @('internal error: double quote in WSL command'); TimedOut = $false }
        }
        $outFile = [System.IO.Path]::GetTempFileName()
        $errFile = [System.IO.Path]::GetTempFileName()
        $arguments = @('-e', 'bash', '-lc', ('"{0}"' -f $Command))
        $proc = Start-Process -FilePath $script:WslExe -ArgumentList $arguments `
            -PassThru -NoNewWindow -RedirectStandardOutput $outFile `
            -RedirectStandardError $errFile
        $null = $proc.Handle
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            Write-Log "wsl.exe timed out after $TimeoutSec seconds; killing process tree" 'Warning'
            Stop-ProcessTree -ProcessId $proc.Id
            $message = "wsl.exe timed out after $TimeoutSec seconds"
            return @{ Code = 124; Stdout = @(); Stderr = @($message); Output = @($message); TimedOut = $true }
        }
        # Complete redirected-output handling after the timed wait. The
        # parameterless overload is intentional: WaitForExit(timeout) alone
        # can return before nested pwsh redirection has been released.
        $proc.WaitForExit()
        $stdout = @(Read-BoundedLines -Path $outFile)
        $stderr = @(Read-BoundedLines -Path $errFile)
        return @{ Code = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr; Output = @($stdout + $stderr); TimedOut = $false }
    } catch {
        # Fail closed and bounded: never retry without a timeout.
        $message = ConvertTo-BoundedText "wsl.exe invocation failed: $($_.Exception.Message)" 500
        return @{ Code = -1; Stdout = @(); Stderr = @($message); Output = @($message); TimedOut = $false }
    } finally {
        if ($outFile) { Remove-Item $outFile -Force -ErrorAction SilentlyContinue }
        if ($errFile) { Remove-Item $errFile -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-BrewCapture {
    param([string]$BrewArguments, [int]$TimeoutSec)
    $command = 'export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_COLOR=1; brew ' +
        $BrewArguments + ' < /dev/null'
    Write-Log "WSL command: $command"
    $result = Invoke-WslCapture -Command $command -TimeoutSec $TimeoutSec
    foreach ($line in $result.Output) { Write-Log "brew: $line" }
    return $result
}

function Test-SafeScopedSegment {
    param([string]$Segment)
    if ([string]::IsNullOrEmpty($Segment) -or $Segment.Length -gt 255) { return $false }
    if ($Segment -eq '.' -or $Segment -eq '..') { return $false }
    if ($Segment.StartsWith('-') -or $Segment.StartsWith('~') -or
        $Segment.StartsWith('@') -or $Segment.StartsWith('/')) { return $false }
    if ($Segment.IndexOf([char]47) -ge 0 -or $Segment.IndexOf([char]92) -ge 0) { return $false }
    if ($Segment -notmatch '^[A-Za-z0-9._+:~-]+$') { return $false }
    return $true
}

function Test-SafePackageId {
    # Ordinary slash-free token, or exactly one @scope/package form. This
    # blocks option injection, tilde expansion and path traversal while
    # preserving @, +, : and ~ in non-leading positions.
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value) -or $Value.Length -gt 255) { return $false }
    if ($Value.IndexOf([char]92) -ge 0) { return $false }
    if ($Value.IndexOf([char]47) -ge 0) {
        if (-not $Value.StartsWith('@')) { return $false }
        $segments = $Value.Substring(1).Split([char]47)
        if ($segments.Length -ne 2) { return $false }
        foreach ($segment in $segments) {
            if (-not (Test-SafeScopedSegment -Segment $segment)) { return $false }
        }
        return $true
    }
    if ($Value.StartsWith('-') -or $Value.StartsWith('~') -or
        $Value.StartsWith('@') -or $Value.StartsWith('/')) { return $false }
    if ($Value -eq '.' -or $Value -eq '..') { return $false }
    if ($Value -notmatch '^[A-Za-z0-9._+:~@-]+$') { return $false }
    return $true
}

function ConvertFrom-BrewListVersions {
    param([string[]]$Lines, [string]$Source)
    $rows = @()
    foreach ($line in $Lines) {
        $text = "$line".Trim()
        if (-not $text) { continue }
        $parts = @($text -split '\s+')
        if ($parts.Count -lt 2) { continue }
        $id = $parts[0]
        $version = $parts[1]
        # Versions carry a digit; this keeps prose/warning lines out even if
        # a broken brew writes them to stdout. Quoting remains defense in depth.
        if ($version -notmatch '[0-9]') { continue }
        if ($version -notmatch '^[A-Za-z0-9._+,:~-]+$') { continue }
        if (-not (Test-SafePackageId -Value $id)) { continue }
        $rows += [pscustomobject]@{ id = $id; name = $id; version = $version; source = $Source }
    }
    return $rows
}

function ConvertFrom-BrewOutdated {
    param([string[]]$Lines)
    $available = @{}
    foreach ($line in $Lines) {
        # Expected: "name (installed -> available)".
        if ("$line" -match '^\s*(\S+)\s+\([^)]*->\s*([^\s)]+)\)?') {
            $id = $Matches[1]
            $version = $Matches[2]
            if ($version -notmatch '[0-9]') { continue }
            if (-not (Test-SafePackageId -Value $id)) { continue }
            $available[$id] = $version
        }
    }
    return $available
}

function Get-BrewTapMap {
    param([string[]]$Lines)
    $map = @{}
    $text = ($Lines -join "`n").Trim()
    if (-not $text) { return $map }
    try {
        $data = $text | ConvertFrom-Json
        foreach ($formula in @($data.formulae)) {
            if (-not $formula) { continue }
            $name = "$($formula.name)"
            $tap = "$($formula.tap)"
            if ($name -and $tap -and (Test-SafePackageId -Value $name)) {
                $map[$name] = $tap
            }
        }
    } catch {
        Write-Log "brew info JSON unavailable; formulae keep source=homebrew" 'Warning'
    }
    return $map
}

function New-BrewRow {
    param(
        [string]$Id = '',
        [string]$Name = '',
        [string]$Version = '',
        [string]$AvailableVersion = '',
        [bool]$IsUpgradable = $false,
        [string]$Source = '',
        [string]$Scope = '',
        [hashtable]$State
    )
    return [pscustomobject][ordered]@{
        id = ConvertTo-BoundedText $Id 255
        name = ConvertTo-BoundedText $Name 255
        version = ConvertTo-BoundedText $Version 128
        available_version = ConvertTo-BoundedText $AvailableVersion 128
        is_upgradable = [bool]$IsUpgradable
        source = ConvertTo-BoundedText $Source 64
        manager = 'brew'
        scope = ConvertTo-BoundedText $Scope 16
        pm_available = [bool]$State.Available
        pm_version = ConvertTo-BoundedText $State.Version 128
        error = ConvertTo-BoundedText $State.Error 500
        manager_available = [bool]$State.Available
        manager_version = ConvertTo-BoundedText $State.Version 128
        manager_error = ConvertTo-BoundedText $State.Error 500
    }
}

function New-UnavailableScan {
    param([string]$ErrorText)
    return @{
        Available = $false
        Version = ''
        Error = (ConvertTo-BoundedText $ErrorText 500)
        Rows = @()
    }
}

function Invoke-BrewScan {
    if (-not $script:WslExe) {
        return New-UnavailableScan 'wsl.exe not found: WSL2 is not installed or not available on PATH'
    }

    $probeTimeout = [Math]::Min(15, $TimeoutSeconds)
    $probe = Invoke-WslCapture -Command 'true' -TimeoutSec $probeTimeout
    Write-Log "WSL probe exit $($probe.Code): $($probe.Output -join ' | ')"
    if ($probe.Code -ne 0) {
        $detail = ConvertTo-BoundedText (@($probe.Output | Select-Object -First 1)) 240
        return New-UnavailableScan "WSL distro not usable (wsl.exe exit $($probe.Code)): $detail"
    }

    $brewPath = Invoke-WslCapture -Command 'command -v brew' -TimeoutSec $probeTimeout
    Write-Log "brew path probe exit $($brewPath.Code): stdout=$($brewPath.Stdout -join ' | ') stderr=$($brewPath.Stderr -join ' | ')"
    $pathLine = @($brewPath.Stdout | Where-Object { "$($_.Trim())" } | Select-Object -First 1)
    if ($brewPath.Code -ne 0 -or $pathLine.Count -eq 0) {
        return New-UnavailableScan 'brew not found inside the default WSL distro login shell'
    }

    $versionResult = Invoke-BrewCapture -BrewArguments '--version' -TimeoutSec $TimeoutSeconds
    if ($versionResult.Code -ne 0) {
        $detail = ConvertTo-BoundedText (@($versionResult.Output | Select-Object -First 1)) 240
        return New-UnavailableScan "brew --version failed (exit $($versionResult.Code)): $detail"
    }
    $versionLine = @($versionResult.Stdout | Where-Object { "$($_.Trim())" } | Select-Object -First 1)
    if ($versionLine.Count -eq 0) {
        return New-UnavailableScan 'brew --version produced no version output'
    }
    $brewVersion = ConvertTo-BoundedText $versionLine[0] 128
    $errors = @()
    $rows = @()

    # Optional per-formula tap origin: one bounded call. Failure is logged and
    # degrades to source=homebrew; it never makes the manager unavailable.
    $tapMap = @{}
    $info = Invoke-BrewCapture -BrewArguments 'info --json=v2 --installed' -TimeoutSec $TimeoutSeconds
    if ($info.Code -eq 0) {
        $tapMap = Get-BrewTapMap -Lines $info.Stdout
    } else {
        Write-Log "brew info --json=v2 --installed failed (exit $($info.Code)); tap lookup skipped" 'Warning'
    }

    $available = @{}
    $outdated = Invoke-BrewCapture -BrewArguments 'outdated --verbose --greedy' -TimeoutSec $TimeoutSeconds
    if ($outdated.Code -eq 0 -or $outdated.Code -eq 1) {
        $available = ConvertFrom-BrewOutdated -Lines $outdated.Stdout
    } else {
        $errors += "brew outdated failed (exit $($outdated.Code))"
    }

    $formulae = Invoke-BrewCapture -BrewArguments 'list --versions' -TimeoutSec $TimeoutSeconds
    if ($formulae.Code -eq 0) {
        foreach ($entry in @(ConvertFrom-BrewListVersions -Lines $formulae.Stdout -Source 'homebrew')) {
            $source = 'homebrew'
            if ($tapMap.ContainsKey($entry.id)) { $source = "$($tapMap[$entry.id])" }
            $rows += [pscustomobject]@{
                id = $entry.id; name = $entry.name; version = $entry.version; source = $source
            }
        }
    } else {
        $errors += "brew list --versions failed (exit $($formulae.Code))"
    }

    $casks = Invoke-BrewCapture -BrewArguments 'list --cask --versions' -TimeoutSec $TimeoutSeconds
    if ($casks.Code -eq 0) {
        foreach ($entry in @(ConvertFrom-BrewListVersions -Lines $casks.Stdout -Source 'cask')) {
            $rows += [pscustomobject]@{
                id = $entry.id; name = $entry.name; version = $entry.version; source = 'cask'
            }
        }
    } else {
        $errors += "brew list --cask --versions failed (exit $($casks.Code))"
    }

    $state = @{
        Available = $true
        Version = $brewVersion
        Error = (ConvertTo-BoundedText ($errors -join '; ') 500)
    }
    $outputRows = @()
    foreach ($entry in $rows) {
        $upgradeVersion = ''
        if ($available.ContainsKey($entry.id)) { $upgradeVersion = "$($available[$entry.id])" }
        $outputRows += New-BrewRow -Id $entry.id -Name $entry.name -Version $entry.version `
            -AvailableVersion $upgradeVersion -IsUpgradable ($upgradeVersion -ne '') `
            -Source $entry.source -Scope 'user' -State $state
    }
    return @{
        Available = $true
        Version = $brewVersion
        Error = $state.Error
        Rows = $outputRows
    }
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
    # Same contract as the winget collector: the cache is only read from and
    # written to a directory that is not a reparse point, is owned by a
    # trusted identity, and grants no world/group write access.
    param([string]$Path)
    $script:SecureDirReason = ''
    try {
        if (-not $Path) { $script:SecureDirReason = 'empty path'; return $false }
        if (-not (Test-Path -LiteralPath $Path)) {
            $null = New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop
        }
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop
        if (-not $item.PSIsContainer) { $script:SecureDirReason = 'not a directory'; return $false }
        if ($item.LinkType) { $script:SecureDirReason = "link type $($item.LinkType)"; return $false }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { $script:SecureDirReason = 'reparse point'; return $false }
        if ($env:OS -eq 'Windows_NT') {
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
    # See the winget collector: a directory created under C:\ProgramData
    # inherits BUILTIN\Users write rights, which makes Test-SecureDirectory
    # refuse it and the scan cache silently useless.  Drop the inheritance and
    # grant only trusted SIDs, then re-test.  Safe to run repeatedly.
    param([string]$Path)
    if ($env:OS -ne 'Windows_NT') { return $false }
    try {
        $currentSid = "$([Security.Principal.WindowsIdentity]::GetCurrent().User)"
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

function Read-ScanCache {
    param([string]$Path)
    if ($NoCache -or -not (Test-Path $Path)) { return $null }
    try {
        # Replay only from a secure directory and never through a reparse
        # point (pre-planted symlink/hardlink): a poisoned cache file must
        # not be able to falsify brew inventory.
        if (-not (Test-SecureDirectory -Path (Split-Path -Parent $Path))) {
            Write-Log "cache directory unsafe; cache ignored: $Path" 'Warning'
            return $null
        }
        $item = Get-Item $Path
        if ($item.LinkType) {
            Write-Log "cache file is a reparse point; cache ignored: $Path" 'Warning'
            return $null
        }
        if (((Get-Date) - $item.LastWriteTime).TotalDays -ge 1 -or $item.Length -gt 1048576) {
            return $null
        }
        $raw = Get-Content -Path $Path -Raw
        if ("$raw".TrimStart().StartsWith('[') -eq $false) { return $null }
        $parsed = $raw | ConvertFrom-Json
        if (@($parsed).Count -eq 0) { return $null }
        # Revalidate rows before replay, mirroring the winget collector's
        # Test-CachePayload: ids must satisfy the safe-id contract and the
        # row must belong to this provider.
        foreach ($row in @($parsed)) {
            if ("$($row.manager)" -ne 'brew') { return $null }
            $rowId = "$($row.id)"
            if ($rowId -and -not (Test-SafePackageId -Value $rowId)) { return $null }
        }
        # Re-serialize with -InputObject so a one-row cache remains an array.
        return ConvertTo-Json -InputObject @($parsed) -Depth 5 -Compress
    } catch {
        return $null
    }
}

function Write-ScanCache {
    param([string]$Path, [string]$Json)
    try {
        $directory = Split-Path -Parent $Path
        if (-not (Test-SecureDirectory -Path $directory)) {
            # an inherited ACE is the normal case on a fresh install, not a
            # hostile directory: harden it once and retry
            $reason = $script:SecureDirReason
            if (-not (Repair-SecureDirectoryAcl -Path $directory)) {
                Write-Log "cache directory unsafe or unwritable; cache write skipped: $directory ($reason)" 'Warning'
                return
            }
            Write-Log "hardened the cache directory $directory (was: $reason)" 'Info'
        }
        if ((Test-Path -LiteralPath $Path) -and (Get-Item -LiteralPath $Path).LinkType) {
            Write-Log "cache file is a reparse point; cache write skipped: $Path" 'Warning'
            return
        }
        if ($directory -and -not (Test-Path $directory)) {
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
        }
        Set-Content -Path $Path -Value $Json -Encoding UTF8
    } catch {
        Write-Log "cache write failed: $($_.Exception.Message)" 'Warning'
    }
}

# --- main ---------------------------------------------------------------------
if ($LogDir) {
    Initialize-CollectorLog -Directory $LogDir
} else {
    Initialize-CollectorLog -Directory (Join-Path $CacheDir 'logs')
}
$script:WslExe = Find-WslExe
Write-Log "=== brew WSL collector start (pid $PID) ==="
Write-Log "wsl.exe: $script:WslExe; cache: $CacheDir; timeout: ${TimeoutSeconds}s"
$cacheFile = Join-Path $CacheDir 'brew-last-scan.json'
$json = $null

try {
    $json = Read-ScanCache -Path $cacheFile
    if ($json) {
        Write-Log 'cache hit: emitting cached brew scan'
    } else {
        $scan = Invoke-BrewScan
        $rows = @($scan.Rows)
        $state = @{
            Available = [bool]$scan.Available
            Version = "$($scan.Version)"
            Error = "$($scan.Error)"
        }
        if ($rows.Count -eq 0) {
            # The only state row: absent manager, or usable manager with no
            # packages. Package rows above already carry valid manager state.
            $rows = @(New-BrewRow -State $state)
        }
        $json = ConvertTo-Json -InputObject @($rows) -Depth 5 -Compress
        Write-ScanCache -Path $cacheFile -Json $json
    }
} catch {
    $state = @{
        Available = $false
        Version = ''
        Error = (ConvertTo-BoundedText "brew collector failed: $($_.Exception.Message)" 500)
    }
    $rows = @(New-BrewRow -State $state)
    $json = ConvertTo-Json -InputObject @($rows) -Depth 5 -Compress
    Write-Log "collector exception: $($_.Exception.Message)" 'Error'
}

if (-not $json) {
    $state = @{ Available = $false; Version = ''; Error = 'brew collector produced no result' }
    $json = ConvertTo-Json -InputObject @(New-BrewRow -State $state) -Depth 5 -Compress
}

# stdout carries only this single-line JSON array.
[Console]::Out.WriteLine($json)
Write-Log '=== brew WSL collector done ==='
Close-CollectorLog
exit 0
