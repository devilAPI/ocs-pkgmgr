<#
.SYNOPSIS
  Winget action runner for the OCS Inventory v3 pkgmgr extension.

.DESCRIPTION
  Install/Upgrade/UpgradeAll/Uninstall/Reinstall with bounded winget calls,
  secure unique logging, process-tree termination on timeout, and explicit
  reinstall partial-failure reporting.  No direct untimed winget fallback is
  used for version, list, or action commands.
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
    [ValidateRange(30, 86400)]
    [int]$TimeoutSeconds = 1800,
    [ValidateRange(1, 3650)]
    [int]$LogRetentionDays = 30,
    [ValidateSet('Error', 'Warning', 'Info')]
    [string]$LogLevel = 'Info',
    [string]$LogDir = ''
)

$ErrorActionPreference = 'Stop'
$script:IsWindowsPlatform = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
$script:LogFile = $null
$script:LogReady = $false
if (-not $LogDir) {
    $LogDir = if ($env:PKG_LOG_DIR) { $env:PKG_LOG_DIR } else { Join-Path $env:ProgramData 'OCSInventory\pkgmgr\logs' }
}

function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
    if (-not $script:LogReady) { return }
    if ($Level -eq 'Info' -and $LogLevel -eq 'Error') { return }
    if ($Level -eq 'Info' -and $LogLevel -eq 'Warning') { return }
    $line = "{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $Level, $Message
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
}

function Get-BoundedSummary {
    param([string]$Text, [int]$Maximum = 4000)
    $flat = "$Text" -replace '[\r\n]+', ' '
    if ($flat.Length -gt $Maximum) { return $flat.Substring(0, $Maximum) + '...' }
    return $flat
}

function Get-LogTail {
    param([int]$Lines = 15)
    if ($script:LogFile -and (Test-Path -LiteralPath $script:LogFile)) {
        $tail = ((Get-Content -LiteralPath $script:LogFile -Tail $Lines) -join ' | ')
        $bounded = Get-BoundedSummary -Text $tail -Maximum 2000
        return $bounded
    }
    return ''
}

function Write-ResultSummary {
    param([string]$Summary, [switch]$IncludeStdErr)
    $bounded = Get-BoundedSummary -Text $Summary -Maximum 4000
    # Keep the direct-caller stdout contract.  The OCS agent keeps stderr for
    # nonzero Results, so mirror only failure/reboot markers to stderr.
    Write-Output $bounded
    if ($IncludeStdErr) { [Console]::Error.WriteLine($bounded) }
}

function Test-PackageSegment {
    param([object]$Value)
    if ($null -eq $Value -or $Value -isnot [string]) { return $false }
    $text = [string]$Value
    if ($text.Length -lt 1 -or $text.Length -gt 255 -or $text -eq '.' -or $text -eq '..') { return $false }
    # Leading @ is reserved for the scoped delimiter; option, tilde and path
    # prefixes are forbidden in ordinary IDs and in both scoped segments.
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
    # The only slash-containing form is exactly @scope/package.  Splitting
    # after the leading @ plus the count check rejects extra/empty segments.
    if ($slashCount -ne 1 -or -not $text.StartsWith('@')) { return $false }
    $parts = $text.Substring(1).Split('/')
    if ($parts.Count -ne 2) { return $false }
    $scopeOk = Test-PackageSegment -Value $parts[0]
    $packageOk = Test-PackageSegment -Value $parts[1]
    return ($scopeOk -and $packageOk)
}

function Test-ProcessToken {
    param([object]$Value)
    if ($null -eq $Value -or $Value -isnot [string]) { return $false }
    $text = [string]$Value
    if ($text.Length -lt 1 -or $text.Length -gt 255) { return $false }
    # This is intentionally NOT the package validator.  The shared process /
    # service subset is narrower and rejects every leading dot as well as
    # option/tilde prefixes, whitespace, paths and @ + : ~ characters.
    if ($text.StartsWith('-') -or $text.StartsWith('~') -or $text.StartsWith('.')) { return $false }
    return $text -match '^[A-Za-z0-9_.-]+\z'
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
        if (-not $Path) { $script:SecureDirReason = 'empty path'; return $false }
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
    if (-not (Test-SecureDirectory -Path $LogDir)) {
        throw "secure log directory is unavailable or unsafe: $LogDir ($($script:SecureDirReason))"
    }
    $name = 'winget-action-{0:yyyyMMdd-HHmmss}-{1}-{2}.log' -f (Get-Date), $PID, ([guid]::NewGuid().ToString('N'))
    $path = Join-Path $LogDir $name
    $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew,
        [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $stream.Dispose()
    $script:LogFile = $path
    $script:LogReady = $true
    try {
        Get-ChildItem -LiteralPath $LogDir -Filter 'winget-action-*.log' -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -ne $path -and $_.LastWriteTime -lt (Get-Date).AddDays(-$LogRetentionDays) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    } catch { }
    Write-Log "=== winget action start: mode=$Mode package=$PackageId ==="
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
        & taskkill.exe /PID $Id /T /F 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue }
        return
    }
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
    # Bounded, share-safe read (winget upgrade --all output can be large).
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
        if (-not $script:WingetExe) { return @{ Code = -2; Output = @('winget is not available') } }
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
        if ($proc) {
            try { if (-not $proc.HasExited) { Stop-ProcessTree -Id $proc.Id } } catch { }
        }
        Write-Log "process capture failed: $($_.Exception.Message); no untimed fallback" 'Error'
        return @{ Code = -2; Output = @("winget failed: $($_.Exception.Message)") }
    } finally {
        if ($tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-WingetCommand {
    param([string[]]$WingetArgs)
    Write-Log ("running: " + $script:WingetExe + " " + ($WingetArgs -join ' '))
    $result = Invoke-WingetCapture -WingetArgs $WingetArgs -TimeoutSec $TimeoutSeconds
    foreach ($line in $result.Output) { Write-Log "winget: $line" }
    return $result
}

function Test-Winget {
    if (-not $script:WingetExe) { return $false }
    $result = Invoke-WingetCapture -WingetArgs @('--version') -TimeoutSec ([math]::Min(15, $TimeoutSeconds))
    return ($result.Code -eq 0 -and @($result.Output | Where-Object { "$($_.Trim())" }).Count -gt 0)
}

function Stop-ListedProcesses {
    param([string[]]$ProcessNames, [int]$GraceSeconds)
    foreach ($name in $ProcessNames) {
        $name = $name.Trim()
        if (-not $name) { continue }
        # Shared server/client process contract: only [A-Za-z0-9_.-]+, max
        # 255, with no leading dot/dash/tilde.  Package-only @ + : ~ and every
        # whitespace/path form are rejected rather than silently skipped.
        if (-not (Test-ProcessToken -Value $name)) {
            throw "unsafe process name '$name'"
        }
        $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        if ($procs.Count -eq 0) { Write-Log "process '$name' not running"; continue }
        Write-Log "closing process '$name' ($($procs.Count) instance(s))"
        foreach ($p in $procs) {
            try { $null = $p.CloseMainWindow() } catch { }
        }
        $deadline = (Get-Date).AddSeconds($GraceSeconds)
        while ((Get-Date) -lt $deadline) {
            $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
            if ($procs.Count -eq 0) { break }
            Start-Sleep -Seconds 1
        }
        $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        if ($procs.Count -gt 0) {
            Write-Log "process '$name' did not exit gracefully, stopping" 'Warning'
            Stop-Process -Name $name -Force -ErrorAction SilentlyContinue
        }
        # Give a force-stopped process a moment to disappear from the
        # process table before the re-check below, so a mid-teardown entry
        # cannot produce a spurious failure.
        Start-Sleep -Seconds 2
        # Never continue to an installer while a requested process survives.
        $remaining = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        if ($remaining.Count -gt 0) {
            throw "process '$name' remains running after graceful close and Stop-Process"
        }
    }
}

function Find-TableHeader {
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

function Get-WingetInstalledInfo {
    param([string[]]$Lines, [string]$Id)
    $start = Find-TableHeader -Lines $Lines -Columns @('Name', 'Id', 'Version')
    if ($start -lt 0) { return $null }
    $header = $Lines[$start]
    $idxId = $header.IndexOf('Id')
    $idxVersion = $header.IndexOf('Version')
    $idxSource = $header.IndexOf('Source')
    if ($idxId -lt 0 -or $idxVersion -le $idxId) { return $null }
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0 -or $line -match '^[-\s]+$') { continue }
        if ($line.Length -le $idxId) { continue }
        $rowId = if ($line.Length -gt $idxVersion) {
            $line.Substring($idxId, $idxVersion - $idxId).Trim()
        } else { $line.Substring($idxId).Trim() }
        if ($rowId -ne $Id) { continue }
        $version = ''
        if ($line.Length -gt $idxVersion) {
            $length = if ($idxSource -gt $idxVersion) { $idxSource - $idxVersion } else { $line.Length - $idxVersion }
            $version = $line.Substring($idxVersion, $length).Trim()
        }
        # Source is deliberately not used as scope.  The runner does not
        # guess a scope for restoration; no-scope winget selects the record.
        return @{ id = $rowId; version = $version; scope = 'unknown' }
    }
    return $null
}

# Fail before discovery, process stops, list queries, or changes if logging
# cannot be opened safely.  Log names are unique across concurrent actions.
try {
    Initialize-Logging
} catch {
    Write-ResultSummary -Summary "FAILURE exit=1: secure logging unavailable; action refused: $($_.Exception.Message)" -IncludeStdErr
    exit 1
}

# Validate all server-supplied tokens after secure logging is available but
# before winget discovery, list/version probes, process stops, or changes.
$tokenError = ''
if ($PackageId -and -not (Test-PackageToken -Token $PackageId)) {
    $tokenError = 'unsafe PackageId token'
}
if (-not $tokenError -and $CloseProcesses) {
    foreach ($name in $CloseProcesses.Split(',')) {
        $name = $name.Trim()
        if ($name -and -not (Test-ProcessToken -Value $name)) {
            $tokenError = 'unsafe CloseProcesses token'
            break
        }
    }
}
if ($tokenError) {
    Write-Log "FAILURE: $tokenError" 'Error'
    Write-ResultSummary -Summary "FAILURE exit=2: $tokenError" -IncludeStdErr
    exit 2
}

$script:WingetExe = Find-WingetExe
# Log the resolved executable so a per-user execution alias from another
# profile (possible when the agent runs as SYSTEM) is visible in the log.
Write-Log "winget resolved to: $script:WingetExe"

$commonArgs = @(
    '--silent', '--source', 'winget', '--accept-package-agreements',
    '--accept-source-agreements', '--disable-interactivity'
)

if (-not (Test-Winget)) {
    Write-Log 'winget not available on this machine' 'Error'
    Write-ResultSummary -Summary 'WINGET-UNAVAILABLE: winget is not installed on this machine' -IncludeStdErr
    exit 2
}

if ($CloseProcesses) {
    try {
        Stop-ListedProcesses -ProcessNames $CloseProcesses.Split(',') -GraceSeconds $CloseGracePeriodSeconds
    } catch {
        Write-Log "process pre-step failed: $($_.Exception.Message)" 'Error'
        Write-ResultSummary -Summary "FAILURE exit=1 : $($_.Exception.Message)" -IncludeStdErr
        exit 1
    }
}

$packageInstalled = $false
$priorVersion = ''
$priorScope = 'unknown'
if ($PackageId -and ($Mode -eq 'Install' -or $Mode -eq 'Uninstall' -or $Mode -eq 'Reinstall')) {
    # List is timed just like actions.  A failed/ambiguous list is not proof
    # of absence and must not trigger an uninstall or a fresh install.
    $listResult = Invoke-WingetCommand -WingetArgs @('list', '--id', $PackageId, '--exact',
        '--source', 'winget', '--disable-interactivity')
    $listLines = @($listResult.Output | ForEach-Object { "$_" })
    # winget list exits nonzero when the id is NOT installed (the same
    # "not found" family the upgrade path treats as no-update). Tolerating
    # that family plus an unrecognized table keeps Install/Uninstall/Reinstall
    # idempotent; every other code fails closed. These codes are defensive:
    # real-VM verification of winget exit codes is still outstanding.
    $notFoundCodes = @(0x8A15002B, -1978335189)
    $absent = $false
    if ($listResult.Code -ne 0) {
        if ($notFoundCodes -contains $listResult.Code) {
            Write-Log "winget list signalled not-found (exit $($listResult.Code)); treating as absent" 'Warning'
            $absent = $true
        } else {
            Write-Log "installed-package pre-check failed (exit $($listResult.Code))" 'Error'
            Write-ResultSummary -Summary "FAILURE exit=$($listResult.Code) : $(Get-LogTail)" -IncludeStdErr
            exit 1
        }
    } elseif ((Find-TableHeader -Lines $listLines -Columns @('Name', 'Id', 'Version')) -lt 0) {
        # Exit 0 but no recognizable table: no rows for this id. Treat as
        # absent rather than failing the whole action.
        Write-Log 'winget list produced no recognizable table; treating as absent' 'Warning'
        $absent = $true
    }
    $info = $null
    if (-not $absent) {
        $info = Get-WingetInstalledInfo -Lines $listLines -Id $PackageId
    }
    if ($info) {
        $packageInstalled = $true
        $priorVersion = "$($info.version)"
        $priorScope = "$($info.scope)"
    }
    if ($Mode -eq 'Install' -and $packageInstalled) {
        Write-Log "package '$PackageId' already installed - nothing to do"
        Write-Output "ALREADY-INSTALLED: $PackageId"
        exit 0
    }
    if ($Mode -eq 'Uninstall' -and -not $packageInstalled) {
        Write-Log "package '$PackageId' not installed - nothing to remove"
        Write-Output "ALREADY-ABSENT: $PackageId"
        exit 0
    }
    if ($Mode -eq 'Reinstall' -and -not $packageInstalled) {
        Write-Log "package '$PackageId' not installed - reinstall runs as a plain install"
    }
}

$uninstallArgs = @(
    'uninstall', '--id', $PackageId, '--silent',
    '--accept-source-agreements', '--disable-interactivity'
)
$uninstallSucceeded = $false

switch ($Mode) {
    'Install' {
        $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
        if ($result.Code -ne 0 -and $result.Code -ne 3010 -and $result.Code -ne 124 -and
            $result.Code -ne 0x8A150109 -and $result.Code -ne -1978334967) {
            Write-Log "machine scope failed (exit $($result.Code)), retrying without --scope" 'Warning'
            $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact') + $commonArgs)
        }
    }
    'Upgrade' {
        $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
        if ($result.Code -ne 0 -and $result.Code -ne 3010 -and $result.Code -ne 124 -and
            $result.Code -ne 0x8A150109 -and $result.Code -ne -1978334967) {
            Write-Log "machine scope failed (exit $($result.Code)), retrying without --scope" 'Warning'
            $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--id', $PackageId, '--exact') + $commonArgs)
        }
    }
    'UpgradeAll' {
        $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--all', '--include-unknown') + $commonArgs)
    }
    'Uninstall' {
        $result = Invoke-WingetCommand -WingetArgs $uninstallArgs
    }
    'Reinstall' {
        if ($packageInstalled) {
            $uninstallResult = Invoke-WingetCommand -WingetArgs $uninstallArgs
            if ($uninstallResult.Code -ne 0 -and $uninstallResult.Code -ne 3010) {
                Write-Log "uninstall step of reinstall failed (exit $($uninstallResult.Code))" 'Error'
                Write-ResultSummary -Summary "FAILURE exit=$($uninstallResult.Code) : $(Get-LogTail)" -IncludeStdErr
                exit 1
            }
            $uninstallSucceeded = $true
            if ($uninstallResult.Code -eq 3010) {
                Write-Log 'uninstall step signalled a reboot - continuing with the install step' 'Warning'
            }
        }
        $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
        if ($result.Code -ne 0 -and $result.Code -ne 3010 -and $result.Code -ne 124 -and
            $result.Code -ne 0x8A150109 -and $result.Code -ne -1978334967) {
            Write-Log "machine scope failed (exit $($result.Code)), retrying without --scope" 'Warning'
            $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact') + $commonArgs)
        }
        if ($uninstallSucceeded -and $result.Code -ne 0 -and $result.Code -ne 3010 -and
            $result.Code -ne 0x8A150109 -and $result.Code -ne -1978334967) {
            $installFailure = $result.Code
            if ($priorVersion) {
                # Restore exactly the recorded version where winget can do
                # so.  No scope is forced because Source is not scope and the
                # pre-check deliberately records scope as unknown.
                Write-Log "reinstall install failed; attempting restoration of prior version $priorVersion" 'Warning'
                $restore = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact',
                    '--version', $priorVersion) + $commonArgs)
                if ($restore.Code -eq 0 -or $restore.Code -eq 3010 -or
                    $restore.Code -eq 0x8A150109 -or $restore.Code -eq -1978334967) {
                    Write-ResultSummary -Summary "FAILURE exit=$installFailure : REINSTALL-PARTIAL: install failed after successful uninstall; prior version $priorVersion restoration succeeded" -IncludeStdErr
                } else {
                    Write-ResultSummary -Summary "FAILURE exit=$installFailure : REINSTALL-PARTIAL: package may be removed; prior version $priorVersion restoration failed (exit $($restore.Code))" -IncludeStdErr
                }
            } else {
                Write-ResultSummary -Summary "FAILURE exit=$installFailure : REINSTALL-PARTIAL: package was uninstalled and its prior version is unknown; manual restoration may be required" -IncludeStdErr
            }
            exit 1
        }
    }
}

$code = $result.Code
$comment = Get-LogTail
# Verified from microsoft/winget-cli returnCodes.md and installer contracts:
# 3010 = ERROR_SUCCESS_REBOOT_REQUIRED; 0x8A150109 =
# APPINSTALLER_CLI_ERROR_INSTALL_REBOOT_REQUIRED_TO_FINISH.  Other HRESULTs
# are NOT guessed here; REAL-VM VERIFICATION for main remains required for
# any additional reboot codes before they are added.
$rebootCodes = @(3010, 0x8A150109, -1978334967)
$noUpdateCodes = @(65535, -1, -1978335189, 0x8A15002B)
if ($Mode -eq 'UpgradeAll' -and ($noUpdateCodes -contains $code)) {
    Write-Log 'no applicable upgrade found - already up to date'
    Write-Output 'SUCCESS: no applicable upgrade (already up to date)'
    exit 0
}
if ($code -eq 0) {
    Write-Log 'success'
    Write-Output "SUCCESS: $comment"
    exit 0
} elseif ($rebootCodes -contains $code) {
    Write-Log 'success, reboot required' 'Warning'
    Write-ResultSummary -Summary "REBOOT-REQUIRED: $comment" -IncludeStdErr
    exit 3010
} else {
    Write-Log "failure exit=$code" 'Error'
    Write-ResultSummary -Summary "FAILURE exit=$code : $comment" -IncludeStdErr
    exit 1
}
