<#
.SYNOPSIS
  Homebrew-on-WSL2 action runner for the OCS Inventory v3 pkgmgr extension
  (Windows), executed by OCS deployment packages.

.DESCRIPTION
  Homebrew has no native Windows support. This runner executes noninteractive
  brew inside the Windows user's default WSL2 distro through bounded wsl.exe
  calls. It is self-contained and compatible with Windows PowerShell 5.1/pwsh7.

INTEGRATION CONTRACT (backend integration is intentionally not done here)
  - Stage this file as C:\ProgramData\OCSInventory\pkgmgr\brew-runner.ps1.
  - Stage brew-collector.ps1 and pkgmgr-collector.ps1 in the same directory.
  - For WIN assets/packages with manager="brew", the backend must explicitly
    select this script in the deployment EXEC command, e.g.:
      powershell -NoProfile -File C:\ProgramData\OCSInventory\pkgmgr\brew-runner.ps1 -Mode Install -PackageId <id>
    Blank-manager Windows jobs REMAIN on the existing winget-only path; they
    must not be routed to brew. There is intentionally no combined runner.
  - The "PkgMgr WIN" template must use pkgmgr-collector.ps1 so winget and brew
    inventory are combined. Bootstrap/template/runner-selection changes are
    left to the main backend integration.
  - WSL distros are per-user: deployment must run in the Windows user context
    owning the default distro. SYSTEM may not be able to access that distro.

MODES
  Install      brew install '<id>'; on "No available formula" retry --cask
  Upgrade      brew upgrade '<id>' (installed casks use --cask)
  UpgradeAll   guarded brew update, then brew upgrade --greedy; blacklisted
               formulae (-UpgradePolicyFile) are pinned for the run and
               unpinned afterwards. A blacklisted cask, or a pin that cannot
               be applied, refuses the upgrade instead of upgrading it.
  Uninstall    brew uninstall '<id>' (installed casks use --cask + retry)
  Reinstall    native brew reinstall '<id>' (casks use --cask + retry); an
               absent package degrades to a plain install. A failed reinstall
               verifies the resulting state and reports an explicit PARTIAL
               failure, including when the package was left uninstalled.

IDEMPOTENCY / MARKERS
  Install of an installed id     -> ALREADY-INSTALLED: <id>, exit 0
  Upgrade with no newer version  -> ALREADY-UP-TO-DATE: <id>, exit 0
  UpgradeAll with nothing old    -> ALREADY-UP-TO-DATE, exit 0
  Uninstall of an absent id      -> ALREADY-ABSENT: <id>, exit 0
  Success                        -> SUCCESS: ..., exit 0
  Brew states a reboot is needed -> REBOOT-REQUIRED: ..., exit 3010
  Operation failure              -> FAILURE exit=N: ..., exit 1
  wsl.exe/WSL/brew unavailable   -> BREW-UNAVAILABLE: ..., exit 2
  Unsafe package/process token   -> FAILURE exit=2: ..., exit 2

  EVERY final marker is written to BOTH stdout and stderr because the core
  Dart agent discards stdout on a nonzero exit. Missing required -PackageId
  remains a usage failure (FAILURE exit=1, process exit 1).

SECURITY / BOUNDS
  - Package ids accept only (1) ordinary slash-free [A-Za-z0-9._+:~@-]
    tokens not starting with '-', '~', '@' or '/' and not '.'/'..', or
    (2) one @scope/package form with exactly one slash and two nonempty
    [A-Za-z0-9._+:~-] segments. Scoped segments cannot start with '-', '~'
    or '@' and cannot be '.'/'..'. Backslashes, arbitrary slashes, absolute
    or relative paths and traversal segments are rejected BEFORE any WSL,
    brew or process call. Valid examples: @scope/pkg, name+test, name:test,
    name~test. Invalid examples: -y, --purge, ~root, ../../tmp/x,
    @../.., @scope/../x, @scope/., /tmp/x, ..\tmp\x.
  - -CloseProcesses uses the shared NARROW process contract, not the broader
    package charset: [A-Za-z0-9_.-] only, max 255, first character a letter,
    digit or underscore (no leading dot/hyphen), and no whitespace, slash,
    backslash, '@', '+', ':' or '~' anywhere. '.' and '..' are rejected, as
    are scoped package forms. Valid: name-test, name_test, name.test. Invalid:
    name+test, name:test, name~test, name@test, .hidden. Every entry is
    validated before any call.
  - Validated values are ALSO single-quoted inside the WSL bash command;
    validation never replaces quoting. Brew stdin is /dev/null and Homebrew
    interactive/auto-update hints are disabled.
  - Process closing happens INSIDE WSL with pkill/pgrep -x exact matching,
    never by injecting a command through package/process input. Linux comm
    names are matched exactly (kernel comm is limited to 15 bytes).
  - Every wsl.exe call has a timeout and process-tree kill; there is NO
    untimed fallback. Output and logs are bounded, and each action uses a
    unique CreateNew log file. Logs older than -LogRetentionDays are purged.

  Default log directory: %ProgramData%\OCSInventory\pkgmgr\logs (or the temp
  directory on non-Windows test hosts). -LogDir is an optional override used
  by the hermetic tests; the backend does not need to pass it.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Install', 'Upgrade', 'UpgradeAll', 'Uninstall', 'Reinstall')]
    [string]$Mode,

    [string]$PackageId = '',

    [string]$CloseProcesses = '',

    [ValidateRange(0, 3600)]
    [int]$CloseGracePeriodSeconds = 30,

    # The backend normally supplies 30..86400. The lower bound of five keeps
    # the timeout path hermetically testable; every call is always bounded.
    [ValidateRange(5, 86400)]
    [int]$TimeoutSeconds = 1800,

    [ValidateRange(1, 3650)]
    [int]$LogRetentionDays = 30,

    [string]$LogDir = '',

    # Staged UpgradeAll policy: one blacklisted package id per line.  Those
    # formulae are pinned for the duration of the action.
    [string]$UpgradePolicyFile = ''
)

$ErrorActionPreference = 'Stop'
$script:LogWriter = $null
$script:LogFile = ''
$script:LogLines = 0
$script:LogBytes = 0
$script:LogTruncated = $false
$script:WslExe = $null

function ConvertTo-BoundedText {
    param([object]$Value, [int]$MaxLength = 500)
    $text = "$Value" -replace '[\r\n]+', ' '
    if ($text.Length -gt $MaxLength) {
        $text = $text.Substring(0, $MaxLength) + '...'
    }
    return $text
}

function Initialize-RunnerLog {
    param([string]$Directory)
    $fallback = Join-Path ([System.IO.Path]::GetTempPath()) 'ocs-pkgmgr-logs'
    $candidates = @($Directory)
    if ($Directory -ne $fallback) { $candidates += $fallback }
    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        try {
            if (-not (Test-Path $candidate)) {
                New-Item -ItemType Directory -Path $candidate -Force | Out-Null
            }
            $name = 'brew-action-{0:yyyyMMdd-HHmmss}-{1}-{2}.log' -f `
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
        # Bound the complete action log as well as each captured command.
        if ($script:LogLines -ge 5000 -or $script:LogBytes -ge 1048576) {
            $script:LogWriter.WriteLine('... <action log truncated> ...')
            $script:LogTruncated = $true
            return
        }
        $script:LogWriter.WriteLine($line)
        $script:LogLines++
        $script:LogBytes += $line.Length + 2
    } catch { }
}

function Close-RunnerLog {
    if ($script:LogWriter) {
        try { $script:LogWriter.Dispose() } catch { }
        $script:LogWriter = $null
    }
}

function Get-LogTail {
    param([int]$Lines = 10)
    if ($script:LogFile -and (Test-Path $script:LogFile)) {
        try {
            $tail = @(Get-Content -Path $script:LogFile -Tail $Lines -ErrorAction SilentlyContinue)
            return ConvertTo-BoundedText ($tail -join ' | ') 500
        } catch { }
    }
    return ''
}

function Write-FinalMarker {
    param([string]$Message)
    $bounded = ConvertTo-BoundedText $Message 1000
    Write-Log $bounded
    [Console]::Out.WriteLine($bounded)
    [Console]::Error.WriteLine($bounded)
}

function Clear-CollectorCache {
    # The brew collector caches its payload for a day; after this action that
    # cache describes the pre-action state, so the next inventory would keep
    # reporting the old version. Drop it instead of waiting out the TTL.
    param([string]$Reason = 'package changed')
    $base = if ($env:ProgramData) { $env:ProgramData } else { $env:TEMP }
    if (-not $base) { $base = [System.IO.Path]::GetTempPath() }
    $cacheDir = if ($env:PKG_CACHE_DIR) { $env:PKG_CACHE_DIR } else { Join-Path $base 'OCSInventory\pkgmgr' }
    $path = Join-Path $cacheDir 'brew-last-scan.json'
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        Write-Log "invalidated the brew collector cache after $Reason ($path)"
    } catch {
        Write-Log "could not invalidate the brew collector cache ${path}: $($_.Exception.Message)" 'Warning'
    }
}

function Finish-Action {
    param([int]$ExitCode, [string]$Message)
    # A successful action - with or without a pending reboot - invalidates the
    # cached scan; a reboot-only completion still changed the machine state.
    if (($ExitCode -eq 0 -and $Message -match '^SUCCESS') -or ($ExitCode -eq 3010 -and $Message -match '^REBOOT-REQUIRED')) {
        Clear-CollectorCache -Reason "$Mode $PackageId"
    }
    Write-FinalMarker -Message $Message
    Close-RunnerLog
    exit $ExitCode
}

function Find-WslExe {
    $exe = Get-Command wsl.exe -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $exe -and $env:SystemRoot) {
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
        # Share-safe bounded read: Get-Content can intermittently return no
        # lines for nested redirected processes while handles are released.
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
    # The ONLY wsl.exe invocation wrapper. No catch path ever re-invokes
    # wsl.exe without a timeout. Double quotes are forbidden in the inner
    # command because Start-Process -ArgumentList is joined on PS 5.1.
    param([string]$Command, [int]$TimeoutSec)
    $outFile = $null
    $errFile = $null
    try {
        if ($Command.IndexOf([char]34) -ge 0) {
            $message = 'internal error: double quote in WSL command'
            return @{ Code = -1; Stdout = @(); Stderr = @($message); Output = @($message); TimedOut = $false }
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
        # Complete redirected-output handling after the timed wait; the
        # parameterless overload prevents nested-redirection read races.
        $proc.WaitForExit()
        $stdout = @(Read-BoundedLines -Path $outFile)
        $stderr = @(Read-BoundedLines -Path $errFile)
        return @{ Code = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr; Output = @($stdout + $stderr); TimedOut = $false }
    } catch {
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

function Test-SafeProcessName {
    # Shared narrow PROCESS contract (not the broader package-id charset):
    # [A-Za-z0-9_.-] only, max 255, and the first character must be a letter,
    # digit or underscore. Thus no leading dot/hyphen, no whitespace, slash,
    # backslash, '@', '+', ':' or '~' anywhere; '.' and '..' are rejected.
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name) -or $Name.Length -gt 255) { return $false }
    if ($Name -eq '.' -or $Name -eq '..') { return $false }
    if ($Name.StartsWith('-') -or $Name.StartsWith('~') -or $Name.StartsWith('.')) { return $false }
    if ($Name.IndexOf([char]47) -ge 0 -or $Name.IndexOf([char]92) -ge 0) { return $false }
    if ($Name -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,254}$') { return $false }
    return $true
}

function Test-SafeProcessList {
    param([string]$List)
    if ([string]::IsNullOrEmpty($List)) { return $true }
    foreach ($entry in $List.Split([char]44)) {
        $name = $entry.Trim()
        if (-not $name) { continue }
        if (-not (Test-SafeProcessName -Name $name)) { return $false }
    }
    return $true
}

function ConvertTo-ShellQuotedToken {
    # Called only after Test-SafePackageId/Test-SafeProcessName, which exclude
    # single quotes. Keeping this quoting is intentional defense in depth.
    param([string]$Value)
    if ($Value.IndexOf([char]39) -ge 0) {
        throw 'single quote in an already validated token'
    }
    return "'$Value'"
}

function ConvertFrom-BrewOutdated {
    param([string[]]$Lines)
    $available = @{}
    foreach ($line in $Lines) {
        if ("$line" -match '^\s*(\S+)\s+\([^)]*->\s*([^\s)]+)\)?') {
            $id = $Matches[1]
            $version = $Matches[2]
            if ($version -match '[0-9]' -and (Test-SafePackageId -Value $id)) {
                $available[$id] = $version
            }
        }
    }
    return $available
}

function Get-BrewInstalledState {
    param([string]$Id)
    $quoted = ConvertTo-ShellQuotedToken $Id
    $formula = Invoke-BrewCapture -BrewArguments "list --versions $quoted" -TimeoutSec $TimeoutSeconds
    $version = ''
    if ($formula.Code -eq 0) {
        foreach ($line in $formula.Stdout) {
            $parts = @("$line".Trim() -split '\s+')
            if ($parts.Count -ge 2 -and $parts[0] -eq $Id) {
                $version = $parts[1]
                break
            }
        }
    }
    if ($version) {
        # Found: the installed state is proven (absence disproven).
        return @{ Installed = $true; Version = $version; IsCask = $false; ProvenAbsent = $true; FormulaCode = $formula.Code; CaskCode = 0 }
    }
    $cask = Invoke-BrewCapture -BrewArguments "list --cask --versions $quoted" -TimeoutSec $TimeoutSeconds
    if ($cask.Code -eq 0) {
        foreach ($line in $cask.Stdout) {
            $parts = @("$line".Trim() -split '\s+')
            if ($parts.Count -ge 2 -and $parts[0] -eq $Id) {
                $version = $parts[1]
                break
            }
        }
    }
    return @{
        Installed = ($version -ne '')
        Version = $version
        IsCask = ($version -ne '')
        # Absence is proven when the probes gave an authoritative answer.
        # brew list exits 0 (found) or 1 (not found / no such keg) for a
        # working brew; only a code > 1 (crash, missing brew, watchdog
        # timeout) means absence could NOT be determined - the caller must
        # then fail closed instead of reporting ALREADY-ABSENT or
        # reinstalling over an existing package.
        ProvenAbsent = (($version -ne '') -or (($formula.Code -eq 0 -or $formula.Code -eq 1) -and ($cask.Code -eq 0 -or $cask.Code -eq 1)))
        FormulaCode = $formula.Code
        CaskCode = $cask.Code
    }
}

function Get-UpgradeBlacklist {
    # One package id per line.  An unreadable policy file must fail closed.
    param([string]$Path)
    if (-not $Path) { return @() }
    if ($Path -notmatch '^[A-Za-z]:\\' -and $Path -notmatch '^/') {
        throw "policy file path is not absolute: $Path"
    }
    if ($Path -match '\.\.') { throw "policy file path contains ..: $Path" }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw "policy file is not a regular file: $Path"
    }
    if ($item.Length -gt 65536) { throw "policy file is larger than 64 KiB: $Path" }
    $ids = @()
    foreach ($line in [System.IO.File]::ReadAllLines($item.FullName)) {
        $token = $line.Trim()
        if (-not $token) { continue }
        $ids += $token
    }
    return $ids
}

function Test-BrewInstalled {
    # Test-BrewInstalled <id> <cask>: returns the raw capture for the listing
    param([string]$Id, [switch]$Cask)
    $quoted = ConvertTo-ShellQuotedToken $Id
    $args = if ($Cask) { "list --cask --versions $quoted" } else { "list --versions $quoted" }
    return Invoke-BrewCapture -BrewArguments $args -TimeoutSec $TimeoutSeconds
}

function Add-BrewExclusions {
    # Pin every installed, blacklisted formula.  Casks cannot be pinned, so a
    # blacklisted cask refuses the action instead of being upgraded silently.
    param([string[]]$Blacklist)
    $script:PinsAdded = @()
    if (-not $Blacklist -or $Blacklist.Count -eq 0) { return $true }
    $pinned = Invoke-BrewCapture -BrewArguments 'list --pinned' -TimeoutSec $TimeoutSeconds
    $pinnedIds = @()
    if ($pinned.Code -eq 0) {
        $pinnedIds = @($pinned.Stdout | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    } else {
        Write-Log "blacklist: cannot read the current brew pins (exit $($pinned.Code)) - refusing the upgrade" 'Error'
        return $false
    }
    foreach ($id in $Blacklist) {
        $asCask = Test-BrewInstalled -Id $id -Cask
        if ($asCask.Code -eq 0) {
            $caskName = @($asCask.Stdout | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
            if ($caskName.Count -gt 0 -and ($caskName -join ' ').Contains($id)) {
                Write-Log "blacklist: brew cask $id cannot be pinned - refusing the brew upgrade" 'Error'
                return $false
            }
        }
        $asFormula = Test-BrewInstalled -Id $id
        $formulaLine = @($asFormula.Stdout | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
        $isInstalled = $false
        foreach ($line in $formulaLine) {
            if (($line -split '\s+')[0] -eq $id) { $isInstalled = $true; break }
        }
        if (-not $isInstalled) {
            Write-Log "blacklist: $id is not an installed brew formula - nothing to protect"
            continue
        }
        $alreadyPinned = $false
        foreach ($line in $pinnedIds) {
            if (($line -split '\s+')[0] -eq $id) { $alreadyPinned = $true; break }
        }
        if ($alreadyPinned) {
            Write-Log "blacklist: formula $id is already pinned - leaving that pin in place"
            continue
        }
        $quoted = ConvertTo-ShellQuotedToken $id
        $result = Invoke-BrewCapture -BrewArguments "pin $quoted" -TimeoutSec $TimeoutSeconds
        if ($result.Code -ne 0) {
            Write-Log "blacklist: brew pin $id failed (exit $($result.Code)) - refusing the brew upgrade" 'Error'
            Remove-BrewExclusions | Out-Null
            return $false
        }
        Write-Log "blacklist: pinned formula $id for this action"
        $script:PinsAdded += $id
    }
    return $true
}

function Remove-BrewExclusions {
    if (-not $script:PinsAdded -or $script:PinsAdded.Count -eq 0) { return }
    foreach ($id in @($script:PinsAdded)) {
        $quoted = ConvertTo-ShellQuotedToken $id
        $result = Invoke-BrewCapture -BrewArguments "unpin $quoted" -TimeoutSec $TimeoutSeconds
        if ($result.Code -eq 0) {
            Write-Log "blacklist: unpinned formula $id"
        } else {
            Write-Log "blacklist: warning - could not unpin $id (exit $($result.Code)); run 'brew unpin $id' manually" 'Warning'
        }
    }
    $script:PinsAdded = @()
}

function Test-BrewOutputMatches {
    param($Result, [string]$Pattern)
    $text = @($Result.Output) -join "`n"
    return [regex]::IsMatch($text, $Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Invoke-InstallWithCaskFallback {
    param([string]$Id)
    $quoted = ConvertTo-ShellQuotedToken $Id
    $result = Invoke-BrewCapture -BrewArguments "install $quoted" -TimeoutSec $TimeoutSeconds
    if ($result.Code -ne 0 -and (Test-BrewOutputMatches $result 'No available formula')) {
        Write-Log 'formula install failed with No available formula; retrying as cask' 'Warning'
        $result = Invoke-BrewCapture -BrewArguments "install --cask $quoted" -TimeoutSec $TimeoutSeconds
    }
    return $result
}

function Stop-WslProcesses {
    param([string]$List)
    if (-not $List) { return }
    foreach ($entry in $List.Split([char]44)) {
        $name = $entry.Trim()
        if (-not $name) { continue }
        # Re-validate at the point of use as defense in depth. Main already
        # rejects the complete list before the first manager/process call.
        if (-not (Test-SafeProcessName -Name $name)) {
            Finish-Action 2 "FAILURE exit=2: unsafe process name rejected"
        }
        $quoted = ConvertTo-ShellQuotedToken $name
        $grace = $CloseGracePeriodSeconds
        $command = "pkill -TERM -x -- $quoted 2>/dev/null; i=0; while [ `$i -lt $grace ]; do " +
            "pgrep -x -- $quoted >/dev/null 2>&1 || exit 0; sleep 1; i=`$((i + 1)); done; " +
            "pkill -KILL -x -- $quoted 2>/dev/null; sleep 1; " +
            # Verify after KILL: a surviving process (permissions, D state)
            # must fail the action, never silently let the installer proceed.
            "if pgrep -x -- $quoted >/dev/null 2>&1; then exit 1; fi; exit 0"
        $closeTimeout = [Math]::Min($TimeoutSeconds, [Math]::Max(5, $grace + 15))
        Write-Log "closing WSL process '$name' (grace ${grace}s, timeout ${closeTimeout}s)"
        $result = Invoke-WslCapture -Command $command -TimeoutSec $closeTimeout
        foreach ($line in $result.Output) { Write-Log "process close: $line" }
        if ($result.Code -ne 0) {
            Finish-Action 1 "FAILURE exit=$($result.Code): could not close process '$name' inside WSL : $(Get-LogTail)"
        }
    }
}

# --- main ---------------------------------------------------------------------
if ($LogDir) {
    Initialize-RunnerLog -Directory $LogDir
} elseif ($env:ProgramData) {
    Initialize-RunnerLog -Directory (Join-Path $env:ProgramData 'OCSInventory\pkgmgr\logs')
} else {
    Initialize-RunnerLog -Directory (Join-Path ([System.IO.Path]::GetTempPath()) 'ocs-pkgmgr-logs')
}

try {
    Write-Log "=== brew WSL action start: mode=$Mode package=$PackageId pid=$PID ==="
    try {
        Get-ChildItem -Path (Split-Path -Parent $script:LogFile) -Filter 'brew-action-*.log' `
            -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -ne $script:LogFile -and $_.LastWriteTime -lt (Get-Date).AddDays(-$LogRetentionDays) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    } catch { }

    # Validation precedes Find-WslExe, every brew call and every process call.
    if ($Mode -ne 'UpgradeAll' -and [string]::IsNullOrEmpty($PackageId)) {
        Finish-Action 1 "FAILURE exit=1: -PackageId is required for mode $Mode"
    }
    if ($PackageId -and -not (Test-SafePackageId -Value $PackageId)) {
        Write-Log 'unsafe package id rejected (ordinary token or one @scope/package form only)' 'Error'
        Finish-Action 2 'FAILURE exit=2: unsafe package id (option, tilde, backslash or path form rejected)'
    }
    if (-not (Test-SafeProcessList -List $CloseProcesses)) {
        Write-Log 'unsafe close-process entry rejected' 'Error'
        Finish-Action 2 'FAILURE exit=2: unsafe process name (option, tilde, slash or backslash form rejected)'
    }

    $script:WslExe = Find-WslExe
    if (-not $script:WslExe) {
        Finish-Action 2 'BREW-UNAVAILABLE: wsl.exe not found; WSL2 is not installed or not on PATH'
    }
    $probeTimeout = [Math]::Min(15, $TimeoutSeconds)
    $probe = Invoke-WslCapture -Command 'true' -TimeoutSec $probeTimeout
    Write-Log "WSL probe exit $($probe.Code): $($probe.Output -join ' | ')"
    if ($probe.Code -ne 0) {
        $detail = ConvertTo-BoundedText (@($probe.Output | Select-Object -First 1)) 240
        Finish-Action 2 "BREW-UNAVAILABLE: WSL distro not usable (exit $($probe.Code)): $detail"
    }
    $brewPath = Invoke-WslCapture -Command 'command -v brew' -TimeoutSec $probeTimeout
    Write-Log "brew path probe exit $($brewPath.Code): stdout=$($brewPath.Stdout -join ' | ') stderr=$($brewPath.Stderr -join ' | ')"
    $pathLine = @($brewPath.Stdout | Where-Object { "$($_.Trim())" } | Select-Object -First 1)
    if ($brewPath.Code -ne 0 -or $pathLine.Count -eq 0) {
        Finish-Action 2 'BREW-UNAVAILABLE: brew not found inside the default WSL distro login shell'
    }
    $version = Invoke-BrewCapture -BrewArguments '--version' -TimeoutSec $TimeoutSeconds
    if ($version.Code -ne 0) {
        Finish-Action 2 "BREW-UNAVAILABLE: brew --version failed (exit $($version.Code))"
    }

    Stop-WslProcesses -List $CloseProcesses

    $installed = @{ Installed = $false; Version = ''; IsCask = $false; ProvenAbsent = $true }
    if ($Mode -ne 'UpgradeAll') {
        $installed = Get-BrewInstalledState -Id $PackageId
        if (-not $installed.ProvenAbsent) {
            # Fail closed: both list probes errored, so absence cannot be
            # proven. Acting anyway could skip a real uninstall or
            # reinstall over an existing package.
            Finish-Action 1 "FAILURE exit=1: cannot prove the installed state of '$PackageId' (brew list probes failed) : $(Get-LogTail)"
        }
    }

    # UpgradeAll blacklist: parse it before pinning or upgrading anything.  A
    # policy file that cannot be read fails closed.
    $script:UpgradeBlacklist = @()
    $script:PinsAdded = @()
    if ($UpgradePolicyFile) {
        if ($Mode -ne 'UpgradeAll') {
            Write-Log "ignoring -UpgradePolicyFile for mode $Mode (UpgradeAll only)"
        } else {
            try {
                $script:UpgradeBlacklist = @(Get-UpgradeBlacklist -Path $UpgradePolicyFile)
            } catch {
                Finish-Action 1 "FAILURE exit=1 : policy: $($_.Exception.Message)"
            }
            Write-Log "policy: $($script:UpgradeBlacklist.Count) blacklisted package id(s) from $UpgradePolicyFile"
        }
    }

    switch ($Mode) {
        'Install' {
            if ($installed.Installed) {
                Finish-Action 0 "ALREADY-INSTALLED: $PackageId"
            }
            $result = Invoke-InstallWithCaskFallback -Id $PackageId
        }
        'Upgrade' {
            if (-not $installed.Installed) {
                Finish-Action 1 "FAILURE exit=1: package '$PackageId' is not installed"
            }
            $quoted = ConvertTo-ShellQuotedToken $PackageId
            $outdatedArgs = if ($installed.IsCask) { "outdated --verbose --cask $quoted" } else { "outdated --verbose $quoted" }
            $outdated = Invoke-BrewCapture -BrewArguments $outdatedArgs -TimeoutSec $TimeoutSeconds
            if ($outdated.Code -eq 0 -or $outdated.Code -eq 1) {
                $available = ConvertFrom-BrewOutdated -Lines $outdated.Stdout
                if (-not $available.ContainsKey($PackageId)) {
                    Finish-Action 0 "ALREADY-UP-TO-DATE: $PackageId"
                }
            } else {
                Write-Log "outdated pre-check failed (exit $($outdated.Code)); running upgrade anyway" 'Warning'
            }
            if ($installed.IsCask) {
                $result = Invoke-BrewCapture -BrewArguments "upgrade --cask $quoted" -TimeoutSec $TimeoutSeconds
            } else {
                $result = Invoke-BrewCapture -BrewArguments "upgrade $quoted" -TimeoutSec $TimeoutSeconds
                if ($result.Code -ne 0 -and (Test-BrewOutputMatches $result 'No available formula')) {
                    $result = Invoke-BrewCapture -BrewArguments "upgrade --cask $quoted" -TimeoutSec $TimeoutSeconds
                }
            }
        }
        'UpgradeAll' {
            $outdated = Invoke-BrewCapture -BrewArguments 'outdated --greedy' -TimeoutSec $TimeoutSeconds
            $outdatedLines = @($outdated.Stdout | Where-Object { "$($_.Trim())" })
            if ($outdated.Code -eq 0 -and $outdatedLines.Count -eq 0) {
                Finish-Action 0 'ALREADY-UP-TO-DATE'
            }
            # Blacklisted formulae must be pinned before brew updates anything.
            $pinsReady = Add-BrewExclusions -Blacklist $script:UpgradeBlacklist
            try {
                if (-not $pinsReady) {
                    Finish-Action 1 "FAILURE exit=1 : blacklisted packages cannot be protected: $(Get-LogTail)"
                }
                $update = Invoke-BrewCapture -BrewArguments 'update' -TimeoutSec $TimeoutSeconds
                if ($update.Code -ne 0) {
                    Write-Log "brew update failed (exit $($update.Code)); non-fatal, continuing" 'Warning'
                }
                $result = Invoke-BrewCapture -BrewArguments 'upgrade --greedy' -TimeoutSec $TimeoutSeconds
            } finally {
                Remove-BrewExclusions
            }
        }
        'Uninstall' {
            if (-not $installed.Installed) {
                Finish-Action 0 "ALREADY-ABSENT: $PackageId"
            }
            $quoted = ConvertTo-ShellQuotedToken $PackageId
            if ($installed.IsCask) {
                $result = Invoke-BrewCapture -BrewArguments "uninstall --cask $quoted" -TimeoutSec $TimeoutSeconds
            } else {
                $result = Invoke-BrewCapture -BrewArguments "uninstall $quoted" -TimeoutSec $TimeoutSeconds
                if ($result.Code -ne 0 -and (Test-BrewOutputMatches $result 'No available formula')) {
                    $result = Invoke-BrewCapture -BrewArguments "uninstall --cask $quoted" -TimeoutSec $TimeoutSeconds
                }
            }
        }
        'Reinstall' {
            $quoted = ConvertTo-ShellQuotedToken $PackageId
            if (-not $installed.Installed) {
                Write-Log "package '$PackageId' is not installed; reinstall runs as a plain install"
                $result = Invoke-InstallWithCaskFallback -Id $PackageId
            } elseif ($installed.IsCask) {
                $result = Invoke-BrewCapture -BrewArguments "reinstall --cask $quoted" -TimeoutSec $TimeoutSeconds
            } else {
                $result = Invoke-BrewCapture -BrewArguments "reinstall $quoted" -TimeoutSec $TimeoutSeconds
                if ($result.Code -ne 0 -and (Test-BrewOutputMatches $result 'No available formula')) {
                    $result = Invoke-BrewCapture -BrewArguments "reinstall --cask $quoted" -TimeoutSec $TimeoutSeconds
                }
            }
            if ($result.Code -ne 0) {
                # Native brew reinstall can remove the old keg and then fail
                # to install the new one. Never hide that partial state.
                $after = Get-BrewInstalledState -Id $PackageId
                if ($after.Installed) {
                    Finish-Action 1 "FAILURE exit=$($result.Code): partial reinstall failure: package '$PackageId' remains installed at $($after.Version) : $(Get-LogTail)"
                } else {
                    Finish-Action 1 "FAILURE exit=$($result.Code): partial reinstall failure: package '$PackageId' is NOT installed after the failed reinstall : $(Get-LogTail)"
                }
            }
        }
    }

    if ($result.Code -eq 0) {
        $outputText = @($result.Output) -join "`n"
        $rebootPattern = '(reboot|restart)\b[^.\r\n]{0,40}\brequired\b|please\s+(reboot|restart)'
        if ([regex]::IsMatch($outputText, $rebootPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
            Finish-Action 3010 "REBOOT-REQUIRED: brew output states a reboot is required : $(Get-LogTail)"
        }
        if ($Mode -eq 'UpgradeAll') {
            Finish-Action 0 'SUCCESS: brew UpgradeAll completed'
        }
        Finish-Action 0 "SUCCESS: brew $Mode $PackageId completed"
    }
    Finish-Action 1 "FAILURE exit=$($result.Code): $(Get-LogTail)"
} catch {
    Finish-Action 1 "FAILURE exit=1: brew runner exception: $(ConvertTo-BoundedText $_.Exception.Message 300)"
}
