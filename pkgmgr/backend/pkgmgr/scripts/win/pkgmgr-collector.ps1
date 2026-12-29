<#
.SYNOPSIS
  Combined winget + Homebrew-on-WSL2 inventory collector for the OCS
  Inventory v3 pkgmgr extension (Windows).

.DESCRIPTION
  Invokes the winget, Chocolatey and WSL2 brew collectors as separate,
  bounded PowerShell processes; parses their JSON arrays; and emits ONE
  single-line combined JSON array for the "PkgMgr WIN" template section.  A
  failed provider never suppresses the other providers' rows.  A collector
  that is not staged at all (an older bootstrap) is skipped instead of being
  reported as a broken provider.

INTEGRATION CONTRACT (backend integration is intentionally not done here)
  Stage all of these files together in C:\ProgramData\OCSInventory\pkgmgr:
    winget-collector.ps1   (existing, unchanged)
    pkgmgr-runner.ps1      (existing; also runs -Manager choco)
    choco-collector.ps1    (Chocolatey provider)
    brew-collector.ps1     (new WSL2 provider)
    brew-runner.ps1        (new WSL2 provider)
    pkgmgr-collector.ps1   (this wrapper)

  - Change the "PkgMgr WIN" template section command to invoke:
      powershell -NoProfile -File C:\ProgramData\OCSInventory\pkgmgr\pkgmgr-collector.ps1
    The wrapper resolves both collectors from its own directory, so no
    collector path needs to be embedded in the template command.
  - Bootstrap must STORE the new files alongside the two existing ones.
  - For WIN assets/packages with manager="brew", runner selection must
    explicitly use brew-runner.ps1; winget packages continue to use
    pkgmgr-runner.ps1. Blank-manager Windows jobs remain winget-only, and no
    combined runner is provided.
  - services.py/pkgmgr_setup.py/config.json/template changes are deliberately
    left to the main integration after review.
  - WSL is per-user: SYSTEM may not access the Windows user's default distro.
    Inventory/deployment must run in that user's context; this limitation is
    intentional and is covered by the hermetic source-contract tests.

ROW / STATE CONTRACT
  Every output row has exactly these 14 fields, in this order:
    id, name, version, available_version, is_upgradable, source, manager,
    scope, pm_available, pm_version, error, manager_available,
    manager_version, manager_error

  - Winget rows come FIRST (the primary WIN provider), then Chocolatey rows,
    then brew rows.
  - manager_* is authoritative per-provider state. Existing winget rows have
    only legacy pm_* fields, so the wrapper copies their own pm_* values into
    manager_*. Brew rows already carry 14 fields and keep their own manager_*.
  - Legacy pm_* remains per-row/per-provider and mirrors that row's manager_*
    state. It is NEVER copied from one provider to the other: a brew error
    cannot become a winget error and vice versa. Winget-first ordering means
    legacy consumers that read only row 0 observe the primary provider; if
    winget fails, its synthesized winget state row remains first.
  - If a collector crashes, times out, returns non-zero, or emits unparseable
    JSON, the wrapper adds ONE state-only row for THAT provider with
    manager_available=false and a bounded manager_error/pm_error. The other
    provider's rows are still returned. No summary/duplicate state row is
    added when usable provider rows already exist.

BOUNDS / COMPATIBILITY
  - Each collector process has its own timeout and process-tree kill; there
    is no untimed fallback. -ProviderTimeoutSeconds is passed through to each
    collector's internal per-command timeout.
  - Captured output, errors and logs are bounded. Each run uses a unique
    CreateNew log file; stdout carries only the final JSON array.
  - Compatible with Windows PowerShell 5.1 and pwsh 7. The hermetic tests use
    fake collectors/fake wsl.exe and require no real WSL, brew or winget.
#>

[CmdletBinding()]
param(
    # Bound for each complete collector process.
    [ValidateRange(5, 86400)]
    [int]$TimeoutSeconds = 600,

    # Passed to each collector as its internal per-command timeout.
    [ValidateRange(5, 86400)]
    [int]$ProviderTimeoutSeconds = 120,

    [switch]$NoCache,

    [string]$CacheDir = $(
        if ($env:ProgramData) {
            Join-Path $env:ProgramData 'OCSInventory\pkgmgr'
        } else {
            Join-Path ([System.IO.Path]::GetTempPath()) 'ocs-pkgmgr'
        }
    ),

    [string]$WingetCollectorPath = '',
    [string]$BrewCollectorPath = '',
    [string]$ChocoCollectorPath = '',
    [string]$LogDir = ''
)

$ErrorActionPreference = 'Stop'
$script:LogWriter = $null
$script:LogFile = ''
$script:LogLines = 0
$script:LogBytes = 0
$script:LogTruncated = $false

function ConvertTo-BoundedText {
    param([object]$Value, [int]$MaxLength = 500)
    $text = "$Value" -replace '[\r\n]+', ' '
    if ($text.Length -gt $MaxLength) {
        $text = $text.Substring(0, $MaxLength) + '...'
    }
    return $text
}

function Initialize-WrapperLog {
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
            $name = 'pkgmgr-collector-{0:yyyyMMdd-HHmmss}-{1}-{2}.log' -f `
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
            $script:LogWriter.WriteLine('... <wrapper log truncated> ...')
            $script:LogTruncated = $true
            return
        }
        $script:LogWriter.WriteLine($line)
        $script:LogLines++
        $script:LogBytes += $line.Length + 2
    } catch { }
}

function Close-WrapperLog {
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
    param([string]$Path, [int]$MaxLines = 10000, [int]$MaxBytes = 1048576)
    if (-not (Test-Path $Path)) { return @() }
    $stream = $null
    try {
        $item = Get-Item $Path
        # Share-safe bounded read for nested redirected collector processes.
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
        return @($allLines | Select-Object -First $MaxLines)
    } catch {
        return @()
    } finally {
        if ($stream) { try { $stream.Dispose() } catch { } }
    }
}

function ConvertTo-QuotedArgument {
    # Start-Process -ArgumentList joins values with spaces on PS 5.1. Quote
    # whitespace and double trailing backslashes before the closing quote.
    param([string]$Value)
    if ($Value.IndexOf([char]34) -ge 0) {
        throw 'double quote in a collector process argument'
    }
    if ($Value -match '\s') {
        $escaped = $Value -replace '(\\+)$', '$1$1'
        return '"{0}"' -f $escaped
    }
    return $Value
}

function Invoke-CollectorProcess {
    param([string]$Provider, [string]$Path)
    $failure = {
        param([string]$Message)
        return @{ Ok = $false; Rows = @(); Error = (ConvertTo-BoundedText $Message 500) }
    }
    if (-not $Path -or -not (Test-Path $Path)) {
        return @{ Ok = $false; Rows = @(); Error = (ConvertTo-BoundedText "$Provider collector script not found: $Path" 500) }
    }
    $outFile = $null
    $errFile = $null
    try {
        $hostExe = (Get-Process -Id $PID).Path
        if (-not $hostExe) {
            $hostExe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell.exe' }
        }
        $arguments = @(
            (ConvertTo-QuotedArgument '-NoProfile'),
            (ConvertTo-QuotedArgument '-File'),
            (ConvertTo-QuotedArgument $Path),
            (ConvertTo-QuotedArgument '-TimeoutSeconds'),
            (ConvertTo-QuotedArgument "$ProviderTimeoutSeconds"),
            (ConvertTo-QuotedArgument '-CacheDir'),
            (ConvertTo-QuotedArgument $CacheDir)
        )
        if ($NoCache) { $arguments += (ConvertTo-QuotedArgument '-NoCache') }
        Write-Log "starting $Provider collector: $hostExe $($arguments -join ' ')"
        $outFile = [System.IO.Path]::GetTempFileName()
        $errFile = [System.IO.Path]::GetTempFileName()
        $proc = Start-Process -FilePath $hostExe -ArgumentList $arguments -PassThru `
            -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $null = $proc.Handle
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            Write-Log "$Provider collector timed out after $TimeoutSeconds seconds; killing process tree" 'Warning'
            Stop-ProcessTree -ProcessId $proc.Id
            return @{ Ok = $false; Rows = @(); Error = "$Provider collector timed out after $TimeoutSeconds seconds" }
        }
        # Complete redirected-output handling after the timed wait; the
        # parameterless overload prevents nested-redirection read races.
        $proc.WaitForExit()
        $stdout = @(Read-BoundedLines -Path $outFile)
        $stderr = @(Read-BoundedLines -Path $errFile)
        foreach ($line in $stderr) { Write-Log "${Provider} stderr: $line" 'Warning' }
        if ($proc.ExitCode -ne 0) {
            $detail = @($stderr + $stdout | Select-Object -First 1)
            return @{ Ok = $false; Rows = @(); Error = (ConvertTo-BoundedText "$Provider collector exit $($proc.ExitCode): $detail" 500) }
        }
        $payload = $stdout | Where-Object { "$($_.TrimStart())".StartsWith('[') } | Select-Object -First 1
        if (-not $payload) {
            return @{ Ok = $false; Rows = @(); Error = "$Provider collector emitted no JSON array" }
        }
        try {
            $parsed = $payload | ConvertFrom-Json
            $rows = @($parsed)
            if ($rows.Count -eq 0) {
                return @{ Ok = $false; Rows = @(); Error = "$Provider collector emitted an empty JSON array" }
            }
            return @{ Ok = $true; Rows = $rows; Error = '' }
        } catch {
            return @{ Ok = $false; Rows = @(); Error = (ConvertTo-BoundedText "$Provider collector JSON parse failed: $($_.Exception.Message)" 500) }
        }
    } catch {
        return @{ Ok = $false; Rows = @(); Error = (ConvertTo-BoundedText "$Provider collector invocation failed: $($_.Exception.Message)" 500) }
    } finally {
        if ($outFile) { Remove-Item $outFile -Force -ErrorAction SilentlyContinue }
        if ($errFile) { Remove-Item $errFile -Force -ErrorAction SilentlyContinue }
    }
}

function ConvertTo-RowBool {
    param([object]$Value)
    if ($Value -is [bool]) { return $Value }
    return "$Value".Trim().ToLowerInvariant() -in @('true', '1', 'yes')
}

function Get-RowValue {
    param($Row, [string]$Name)
    if ($null -eq $Row) { return $null }
    $property = $Row.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function ConvertTo-NormalizedRow {
    param($Row, [string]$Provider)
    if ($null -eq $Row) { return $null }
    $pmAvailable = ConvertTo-RowBool (Get-RowValue $Row 'pm_available')
    $pmVersion = "$(Get-RowValue $Row 'pm_version')"
    $pmError = "$(Get-RowValue $Row 'error')"

    if ($Provider -eq 'winget') {
        # The existing winget collector has no manager_* fields. Its own pm_*
        # state is copied, never state from the brew provider.
        $managerAvailable = $pmAvailable
        $managerVersion = $pmVersion
        $managerError = $pmError
    } else {
        # Preserve the brew provider's explicit manager_* state. Fall back to
        # its own pm_* only when running with an older/partial producer.
        $managerAvailableValue = Get-RowValue $Row 'manager_available'
        $managerVersionValue = Get-RowValue $Row 'manager_version'
        $managerErrorValue = Get-RowValue $Row 'manager_error'
        $managerAvailable = if ($null -eq $managerAvailableValue) { $pmAvailable } else { ConvertTo-RowBool $managerAvailableValue }
        $managerVersion = if ($null -eq $managerVersionValue) { $pmVersion } else { "$managerVersionValue" }
        $managerError = if ($null -eq $managerErrorValue) { $pmError } else { "$managerErrorValue" }
    }

    return [pscustomobject][ordered]@{
        id = ConvertTo-BoundedText (Get-RowValue $Row 'id') 255
        name = ConvertTo-BoundedText (Get-RowValue $Row 'name') 255
        version = ConvertTo-BoundedText (Get-RowValue $Row 'version') 128
        available_version = ConvertTo-BoundedText (Get-RowValue $Row 'available_version') 128
        is_upgradable = ConvertTo-RowBool (Get-RowValue $Row 'is_upgradable')
        source = ConvertTo-BoundedText (Get-RowValue $Row 'source') 64
        manager = $Provider
        scope = ConvertTo-BoundedText (Get-RowValue $Row 'scope') 16
        pm_available = [bool]$pmAvailable
        pm_version = ConvertTo-BoundedText $pmVersion 128
        error = ConvertTo-BoundedText $pmError 500
        manager_available = [bool]$managerAvailable
        manager_version = ConvertTo-BoundedText $managerVersion 128
        manager_error = ConvertTo-BoundedText $managerError 500
    }
}

function New-ProviderStateRow {
    param([string]$Provider, [string]$ErrorText)
    $errorText = ConvertTo-BoundedText $ErrorText 500
    return [pscustomobject][ordered]@{
        id = ''
        name = ''
        version = ''
        available_version = ''
        is_upgradable = $false
        source = ''
        manager = $Provider
        scope = ''
        pm_available = $false
        pm_version = ''
        error = $errorText
        manager_available = $false
        manager_version = ''
        manager_error = $errorText
    }
}

function Add-ProviderRows {
    param($Result, [string]$Provider)
    $normalized = @()
    if ($Result.Ok) {
        foreach ($row in $Result.Rows) {
            try {
                $converted = ConvertTo-NormalizedRow -Row $row -Provider $Provider
                if ($null -ne $converted) { $normalized += $converted }
            } catch {
                Write-Log "$Provider row normalization failed: $($_.Exception.Message)" 'Warning'
            }
        }
    }
    if ($normalized.Count -gt 0) { return $normalized }
    $reason = if ($Result.Ok) { "$Provider collector returned no usable rows" } else { "$($Result.Error)" }
    Write-Log "$Provider state-only row: $reason" 'Warning'
    return @(New-ProviderStateRow -Provider $Provider -ErrorText $reason)
}

# --- main ---------------------------------------------------------------------
if (-not $WingetCollectorPath) {
    $WingetCollectorPath = Join-Path $PSScriptRoot 'winget-collector.ps1'
}
if (-not $BrewCollectorPath) {
    $BrewCollectorPath = Join-Path $PSScriptRoot 'brew-collector.ps1'
}
if (-not $ChocoCollectorPath) {
    $ChocoCollectorPath = Join-Path $PSScriptRoot 'choco-collector.ps1'
}
if ($LogDir) {
    Initialize-WrapperLog -Directory $LogDir
} else {
    Initialize-WrapperLog -Directory (Join-Path $CacheDir 'logs')
}
Write-Log "=== combined PkgMgr WIN collector start (pid $PID) ==="

$combined = @()
try {
    # Invoke independently: one provider's failure cannot prevent the others.
    $winget = Invoke-CollectorProcess -Provider 'winget' -Path $WingetCollectorPath
    $brew = Invoke-CollectorProcess -Provider 'brew' -Path $BrewCollectorPath
    $combined += @(Add-ProviderRows -Result $winget -Provider 'winget')
    # A collector that was never staged (older bootstrap) is not a provider
    # failure: skipping it keeps a rolling upgrade from reporting choco as
    # broken on every machine that has not received the new staging yet.
    if ($ChocoCollectorPath -and (Test-Path -LiteralPath $ChocoCollectorPath)) {
        $choco = Invoke-CollectorProcess -Provider 'choco' -Path $ChocoCollectorPath
        $combined += @(Add-ProviderRows -Result $choco -Provider 'choco')
    } else {
        Write-Log "choco collector not staged at '$ChocoCollectorPath' - provider skipped" 'Warning'
    }
    $combined += @(Add-ProviderRows -Result $brew -Provider 'brew')
    $json = ConvertTo-Json -InputObject @($combined) -Depth 5 -Compress
} catch {
    # Last-resort inventory-safe output. Normal provider failures are handled
    # above; this catches only an unexpected wrapper failure.
    $message = ConvertTo-BoundedText "combined collector failed: $($_.Exception.Message)" 500
    Write-Log $message 'Error'
    if ($combined.Count -eq 0) {
        $combined = @(
            (New-ProviderStateRow -Provider 'winget' -ErrorText $message),
            (New-ProviderStateRow -Provider 'brew' -ErrorText $message)
        )
    }
    $json = ConvertTo-Json -InputObject @($combined) -Depth 5 -Compress
}

[Console]::Out.WriteLine($json)
Write-Log "=== combined PkgMgr WIN collector done: $($combined.Count) rows ==="
Close-WrapperLog
exit 0
