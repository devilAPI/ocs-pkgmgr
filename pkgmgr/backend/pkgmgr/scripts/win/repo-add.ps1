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
  registered"). With override=true a pkgmgr-OWNED source is re-registered
  via 'winget source update'. Machine-specific or hand-set-up sources are
  never removed or modified.

  Ownership / override semantics (aligned with repo-add.sh on Linux):
  - winget sources are compared by NAME *and* URL ('winget source list').
  - pkgmgr records every source it added itself (name + url) in
    $PKG_STATE_DIR\sources.json (default
    %ProgramData%\OCSInventory\pkgmgr\state\sources.json).
  - same name + same URL            -> already registered, exit 0
    (untouched, with or without override)
  - same name + different URL, recorded as pkgmgr-owned
                                    -> without override: exit 1
                                       ("re-register/override required");
                                       with override: 'winget source update'
                                       + state file updated
  - same name, NOT recorded as pkgmgr-owned (foreign/ambiguous ownership)
                                    -> never modified, even with override:
                                       same URL logs "foreign" + exit 0,
                                       different URL fails closed (exit 1)
  - 'winget source list' FAILS      -> fail closed (exit 1): the script
                                       never assumes the source is absent
                                       and never adds/updates blindly.
  - the ownership state directory is PREFLIGHTED (directory create +
    probe write + existing state file write-open) BEFORE any source
    add/update, so an unwritable state path stops the run before anything
    is mutated. If the state write STILL fails after the mutation (race,
    disk full, ...), the mutation is rolled back: 'winget source remove'
    for a newly added source, 'winget source update' back to the previous
    URL for an owned update. A failed or unsafe rollback is reported as
    MANUAL INSPECTION REQUIRED - it is never claimed as succeeded, and no
    unrecorded (foreign-looking) source is silently left behind.

  Registers a winget source when it does not exist yet:
    winget source add --name <name> --arg <url> --accept-source-agreements
  The URL is passed as the --arg value ALONE (it is validated to contain no
  whitespace, no leading dash and no quotes, so the unquoted ArgumentList
  join in Start-Process cannot split or inject tokens). extra_args is NOT
  supported on the winget path (arbitrary winget argument injection): it
  is logged as ignored when present.

  Timeouts: every winget call runs under a timeout; on timeout the whole
  PROCESS TREE is killed (taskkill /T /F, Stop-Process as fallback).
  There is NO untimed direct-invocation fallback: when process capture
  itself fails, the call fails closed (exit 1).

  Logging (secure by construction):
  - the log directory ACL is hardened best-effort (SYSTEM + Administrators
    only) and a log file that is a reparse point (pre-planted
    symlink/hardlink) is refused;
  - every log write is wrapped: an unwritable log can never change the
    script's behavior or exit code (console-error fallback);
  - logs go to %ProgramData%\OCSInventory\pkgmgr\logs\repo-add-*.log
    (env PKG_LOG_DIR overrides the log directory, PKG_STATE_DIR the state
    directory - both used by the fixture tests).

  Exit codes (hard contract, aligned with repo-add.sh on Linux):
    0  success (source registered/updated, or already registered)
    1  failure (winget unavailable, winget command failed, source list
       failed, foreign/ambiguous source, ownership state not writable)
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
$BaseDir = $env:ProgramData
if (-not $BaseDir) { $BaseDir = [System.IO.Path]::GetTempPath() }
$LogDir = $env:PKG_LOG_DIR
if (-not $LogDir) {
    $LogDir = Join-Path (Join-Path (Join-Path $BaseDir 'OCSInventory') 'pkgmgr') 'logs'
}
$StateDir = $env:PKG_STATE_DIR
if (-not $StateDir) {
    $StateDir = Join-Path (Join-Path (Join-Path $BaseDir 'OCSInventory') 'pkgmgr') 'state'
}
$script:LogFile = $null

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

function Initialize-Logging {
    # Best-effort secure log setup. Any failure disables file logging
    # (console-error fallback) - logging must never break the script.
    try {
        if (-not (Test-Path -LiteralPath $LogDir)) {
            New-Item -ItemType Directory -Path $LogDir -Force -ErrorAction Stop | Out-Null
        }
        if ($env:OS -eq 'Windows_NT') {
            # Restrict the log directory to SYSTEM + Administrators ONLY when
            # the current DACL is actually unsafe. Running icacls
            # unconditionally on every invocation would silently strip any
            # inherited ACEs an administrator deliberately set.
            try {
                $acl = Get-Acl -LiteralPath $LogDir -ErrorAction Stop
                $writeRights = [Security.AccessControl.FileSystemRights]::Write -bor
                    [Security.AccessControl.FileSystemRights]::Modify -bor
                    [Security.AccessControl.FileSystemRights]::FullControl
                $unsafe = $false
                foreach ($rule in $acl.Access) {
                    # SID match only: Everyone S-1-1-0, Users S-1-5-32-545,
                    # Authenticated Users S-1-5-11 - localized group names
                    # differ per Windows language and must never be matched.
                    $ruleSid = ConvertTo-AclSid -Reference $rule.IdentityReference
                    if ($rule.AccessControlType -eq 'Allow' -and
                        ($rule.FileSystemRights -band $writeRights) -ne 0 -and
                        $ruleSid -match '^(S-1-1-0|S-1-5-32-545|S-1-5-11)$') {
                        $unsafe = $true
                        break
                    }
                }
                if ($unsafe) {
                    & icacls.exe $LogDir /inheritance:r `
                        /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' `
                        2>$null | Out-Null
                }
            } catch { }
        }
        # GUID + CreateNew: unique and TOCTOU-free. CreateNew itself refuses
        # to write through a pre-planted (e.g. reparse point) file.
        $name = 'repo-add-{0:yyyyMMdd-HHmmss}-{1}-{2}.log' -f `
            (Get-Date), $PID, ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $candidate = Join-Path $LogDir $name
        $stream = [System.IO.File]::Open($candidate, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $stream.Dispose()
        $script:LogFile = $candidate
    } catch {
        $script:LogFile = $null
    }
}

function Write-Log {
    param([string]$Message)
    $line = "{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $Message
    if ($script:LogFile) {
        try {
            Add-Content -LiteralPath $script:LogFile -Value $line -ErrorAction Stop
            return
        } catch {
            $script:LogFile = $null   # fall through to console logging
        }
    }
    try { [Console]::Error.WriteLine($line) } catch { }
}

function Exit-BadInput {
    param([string]$Reason)
    Write-Log "FAILURE (bad input): $Reason"
    exit 2
}

function Exit-Failure {
    param([string]$Reason)
    Write-Log "FAILURE: $Reason"
    exit 1
}

Initialize-Logging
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
if ($Url -notmatch '^https?://') {
    Exit-BadInput "repository url must be a plain http(s) url: '$Url'"
}
# extra_args is NOT supported on the winget path: appending it to --arg (or
# to the winget argument list) would allow arbitrary winget argument
# injection from server-controlled data.
if ($ExtraArgs) {
    Write-Log "extra_args ignored for winget"
}
$SourceArg = $Url

Write-Log "name=$Name manager=$Manager arg=$SourceArg"

# ------------------------------------------------------- ownership state
# Sources pkgmgr added itself (name -> url). A same-name source that is
# not recorded here is foreign/ambiguous and is never modified.
$StateFile = Join-Path $StateDir 'sources.json'

function Get-StateMap {
    $map = @{}
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $rawState = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop
            $parsed = $rawState | ConvertFrom-Json -ErrorAction Stop
            if ($parsed -is [pscustomobject]) {
                foreach ($p in $parsed.PSObject.Properties) {
                    $map[$p.Name] = [string]$p.Value
                }
            }
        } catch {
            Write-Log "state file unreadable ($($_.Exception.Message)) - treating ownership as unknown (fail closed)"
        }
    }
    return $map
}

function Set-StateEntry {
    param([string]$SourceName, [string]$SourceUrl)
    try {
        if (-not (Test-Path -LiteralPath $StateDir)) {
            New-Item -ItemType Directory -Path $StateDir -Force -ErrorAction Stop | Out-Null
        }
        $map = Get-StateMap
        $map[$SourceName] = $SourceUrl
        $tmp = Join-Path $StateDir ('sources-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
        $map | ConvertTo-Json | Set-Content -LiteralPath $tmp -ErrorAction Stop
        Move-Item -LiteralPath $tmp -Destination $StateFile -Force -ErrorAction Stop
        return $true
    } catch {
        Write-Log "cannot write the ownership state file: $($_.Exception.Message)"
        return $false
    }
}

function Test-StateWritable {
    # PREFLIGHT: prove the ownership state can be written BEFORE any source
    # mutation. Without this, a state-write failure after 'winget source
    # add/update' would leave a real change recorded nowhere - the next run
    # would see an unrecorded source and treat it as foreign/ambiguous.
    # (Preflight cannot eliminate the race; the post-mutation rollback in
    # the main flow covers what still fails.)
    try {
        if (-not (Test-Path -LiteralPath $StateDir)) {
            New-Item -ItemType Directory -Path $StateDir -Force -ErrorAction Stop | Out-Null
        }
        if (-not (Test-Path -LiteralPath $StateDir -PathType Container)) {
            throw "state path '$StateDir' exists but is not a directory"
        }
        $probe = Join-Path $StateDir ('sources-preflight-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
        'ok' | Set-Content -LiteralPath $probe -ErrorAction Stop
        Remove-Item -LiteralPath $probe -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $StateFile) {
            # the existing state file must be replaceable (Move-Item -Force):
            # open it for writing without truncating anything
            $fs = [System.IO.File]::Open($StateFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write)
            $fs.Close()
        }
        return $true
    } catch {
        Write-Log "ownership state preflight failed ($($_.Exception.Message)) - refusing to mutate any source"
        return $false
    }
}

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
# Log the resolved executable so a per-user execution alias from another
# profile (possible when the agent runs as SYSTEM) is visible in the log.
Write-Log "winget resolved to: $script:WingetExe"

function ConvertTo-TextFromBoundedBuffer {
    param([byte[]]$Buffer, [int]$Count)
    if ($Count -le 0) { return '' }
    # Redirected winget/PowerShell output may be UTF-16LE (with or without a
    # BOM) while modern winget emits UTF-8. Detect before splitting lines so
    # a BOM-less UTF-16 capture cannot garble the source-list parse.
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
    # Bounded, share-safe read of the redirected winget output.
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

function Invoke-WingetBounded {
    # winget under a timeout; output captured for the log. There is NO
    # untimed direct-invocation fallback: when process capture fails the
    # call fails closed. On timeout the whole process TREE is killed.
    param([string[]]$WingetArgs, [int]$TimeoutSec = 120)
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $proc = Start-Process -FilePath $script:WingetExe -ArgumentList $WingetArgs `
            -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $null = $proc.Handle
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            Write-Log "winget timed out after $TimeoutSec seconds - killing the process tree"
            try {
                if ($env:OS -eq 'Windows_NT' -and (Get-Command taskkill.exe -ErrorAction SilentlyContinue)) {
                    & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null
                } else {
                    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                }
            } catch { }
            try { $proc.Kill() } catch { }
            return @{ Code = 124; Output = @("winget timed out after $TimeoutSec seconds") }
        }
        return @{
            Code = $proc.ExitCode
            Output = @((Read-BoundedLines -Path $outFile) + (Read-BoundedLines -Path $errFile))
        }
    } catch {
        # no untimed fallback: fail closed
        Write-Log ("process capture failed (" + $_.Exception.Message + ") - failing closed")
        return @{ Code = 1; Output = @("process capture failed: " + $_.Exception.Message) }
    } finally {
        Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

if (-not $script:WingetExe) {
    Exit-Failure 'winget not found on this machine'
}

# --------------------------------------------------------------------- main
# The source list MUST succeed: never assume a source is absent and never
# add/update blindly when the existing sources cannot be enumerated.
$listResult = Invoke-WingetBounded -WingetArgs @('source', 'list')
if ($listResult.Code -ne 0) {
    Exit-Failure "winget source list failed (exit $($listResult.Code)) - cannot determine existing sources; failing closed (nothing was added or updated)"
}

# parse 'winget source list' (name + arg columns; both are validated
# whitespace-free, so the first two tokens are exact)
$existingUrl = $null
foreach ($line in @($listResult.Output)) {
    $t = "$line".Trim()
    if (-not $t -or $t -match '^-+$') { continue }
    if ($t -match '^([A-Za-z0-9._-]+)\s+(\S+)') {
        if ($matches[1] -ceq 'Name' -and $matches[2] -ceq 'Arg') { continue }  # header
        if ($matches[1] -ceq $Name) { $existingUrl = $matches[2]; break }
    }
}

$state = Get-StateMap
$owned = $state.ContainsKey($Name)

$mutation = ''
$previousUrl = $null
if ($null -ne $existingUrl) {
    if ($owned) {
        if ($existingUrl -ceq $Url) {
            Write-Log "source '$Name' already registered with the same url - leaving the existing configuration untouched"
            exit 0
        }
        if (-not $Override) {
            Exit-Failure "source '$Name' was registered by pkgmgr with a different URL - re-register/override required"
        }
        Write-Log "override requested - updating pkgmgr-owned source '$Name' to the definition url"
        if (-not (Test-StateWritable)) {
            Exit-Failure "ownership state is not writable - refusing to update source '$Name' (nothing was changed)"
        }
        $previousUrl = $existingUrl
        $result = Invoke-WingetBounded -WingetArgs @('source', 'update', '--name', $Name, '--arg', $SourceArg)
        $action = 'source update'
        $mutation = 'update'
    } else {
        # foreign / ambiguous ownership: never modify, even with override
        if ($existingUrl -ceq $Url) {
            Write-Log "source '$Name' exists with the same url but is not recorded as pkgmgr-owned (foreign) - leaving it untouched, even with override"
            exit 0
        }
        Exit-Failure "a foreign source named '$Name' with a different URL exists and pkgmgr cannot prove ownership - refusing to modify it (remove it manually first)"
    }
} else {
    Write-Log "source '$Name' not registered yet - adding"
    if (-not (Test-StateWritable)) {
        Exit-Failure "ownership state is not writable - refusing to add source '$Name' (nothing was changed)"
    }
    $result = Invoke-WingetBounded -WingetArgs @('source', 'add', '--name', $Name, '--arg', $SourceArg, '--accept-source-agreements')
    $action = 'source add'
    $mutation = 'add'
}
foreach ($line in @($result.Output)) { Write-Log "winget: $line" }

if ($result.Code -ne 0) {
    Exit-Failure "winget $action failed (exit $($result.Code))"
}

if (-not (Set-StateEntry -SourceName $Name -SourceUrl $Url)) {
    # TRANSACTION: the source was ALREADY mutated but ownership could not
    # be recorded. Roll the mutation back so the next run does not see an
    # unrecorded (foreign/ambiguous) source. Report rollback failure
    # honestly - never claim a rollback succeeded when it did not.
    if ($mutation -eq 'add') {
        Write-Log "state write failed after source add - rolling back: removing the newly added source '$Name'"
        $rollback = Invoke-WingetBounded -WingetArgs @('source', 'remove', '--name', $Name)
    } else {
        # restore the previous URL - but only if it can be passed back on
        # the command line as safely as the definition URL is validated
        if ($previousUrl -match '\s' -or $previousUrl.StartsWith('-') -or $previousUrl -match '["'']') {
            Exit-Failure "state write failed after source update and the previous url cannot be passed back safely - MANUAL INSPECTION REQUIRED: source '$Name' may be left at the new url without a recorded owner"
        }
        Write-Log "state write failed after source update - rolling back: restoring the previous url '$previousUrl' for source '$Name'"
        $rollback = Invoke-WingetBounded -WingetArgs @('source', 'update', '--name', $Name, '--arg', $previousUrl)
    }
    foreach ($line in @($rollback.Output)) { Write-Log "winget rollback: $line" }
    if ($rollback.Code -ne 0) {
        Exit-Failure "winget $action succeeded but the ownership state file could not be written AND the rollback failed (exit $($rollback.Code)) - MANUAL INSPECTION REQUIRED: source '$Name' may be left registered/updated without a recorded owner"
    }
    Exit-Failure "winget $action succeeded but the ownership state file could not be written - rollback completed (mutation undone); no unrecorded source was left behind"
}

Write-Log "SUCCESS: repository '$Name' registered (winget $action)"
exit 0
