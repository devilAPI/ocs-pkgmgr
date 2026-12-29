<#
.SYNOPSIS
  Hermetic fixture tests for the Windows Chocolatey collector, the choco mode
  of the shared winget runner, and the combined pkgmgr collector.

  Run: PATH="/home/felix/pwsh:$PATH" pwsh -NoProfile -File tests/test-pkgmgr-win-choco.ps1

  No real Chocolatey and no Windows host is used.  On POSIX hosts a fake
  choco.exe (a shell script) emulates every documented invocation and records
  it in a calls log.  Runtime fixtures are skipped on Windows; the AST, parser
  and source-contract checks still run there.

  Fixture contract of the fake choco.exe (state directory in
  $env:FAKE_CHOCO_STATE):
    version.txt     text printed for "choco --version" (default 2.2.2)
    list.txt        "choco list -r --no-color" output (name|version)
    outdated.txt    "choco outdated -r --no-color" output
                    (name|current|available|pinned)
    pins.txt        "choco pin list -r --no-color" output (name|version)
    version-fail    present -> "--version" exits 1 (stub without install)
    list-fail       present -> "list" exits 1 (read refused)
    outdated-fail   present -> "outdated" exits 1
    pinlist-fail    present -> "pin list" exits 1
    pin-add-fail    present -> "pin add" exits 1
    exit-code.txt   exit code for install/upgrade/uninstall (default 0)
    reboot-text     present -> the action prints "A reboot is required"
    calls.log       every invocation, one per line
    actions.log     every install/upgrade/uninstall invocation
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$collector = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/choco-collector.ps1'
$runner = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/pkgmgr-runner.ps1'
$wrapper = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/pkgmgr-collector.ps1'
$backend = Join-Path $root 'pkgmgr/backend/pkgmgr'

$script:Passes = 0
$script:Failures = 0
function Assert-That {
    param([bool]$Condition, [string]$Name)
    if ($Condition) {
        $script:Passes++
        Write-Host "  ok  - $Name"
    } else {
        $script:Failures++
        Write-Host "FAIL  - $Name" -ForegroundColor Red
    }
}

function Assert-AstParses {
    param([string]$Path)
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    Assert-That (@($errors).Count -eq 0) "AST parse of $(Split-Path -Leaf $Path) yields zero errors"
    foreach ($error in @($errors)) {
        Write-Host "       $($error.Extent.StartLineNumber): $($error.Message)" -ForegroundColor Red
    }
}

$script:ExpectedFields = @(
    'id', 'name', 'version', 'available_version', 'is_upgradable', 'source',
    'manager', 'scope', 'pm_available', 'pm_version', 'error',
    'manager_available', 'manager_version', 'manager_error'
)

function Test-RowSchema {
    param($Rows)
    foreach ($row in @($Rows)) {
        $names = @($row.PSObject.Properties.Name)
        if (($names -join ',') -ne ($script:ExpectedFields -join ',')) { return $false }
    }
    return $true
}

function Get-JsonRows {
    param([string[]]$Stdout)
    $line = $Stdout | Where-Object { "$($_.TrimStart())".StartsWith('[') } | Select-Object -First 1
    if (-not $line) { return $null }
    try { return @($line | ConvertFrom-Json) } catch { return $null }
}

function Get-RowById {
    param($Rows, [string]$Id)
    foreach ($row in @($Rows)) {
        if ("$($row.id)" -eq $Id) { return $row }
    }
    return $null
}

function Get-Calls {
    param($Case)
    if (-not (Test-Path $Case.Calls)) { return @() }
    return @(Get-Content -LiteralPath $Case.Calls | Where-Object { "$_" -ne '' })
}

function Test-MarkerOnBoth {
    param($Result, [string]$Marker)
    return ($Result.StdoutText.Contains($Marker) -and $Result.StderrText.Contains($Marker))
}

# ---------------------------------------------------------------------------
# Source contracts (run everywhere, including Windows)
# ---------------------------------------------------------------------------
Write-Host '== AST and source contract =='
foreach ($path in @($collector, $runner, $wrapper)) {
    Assert-AstParses -Path $path
}

$collectorSource = Get-Content $collector -Raw
$runnerSource = Get-Content $runner -Raw
$wrapperSource = Get-Content $wrapper -Raw

Assert-That ($collectorSource -match "manager = 'choco'") 'collector tags every row with manager choco'
Assert-That ($collectorSource -match "source = 'chocolatey'") 'collector uses the chocolatey source label'
Assert-That ($collectorSource -match "scope = 'machine'") 'collector reports machine scope for Chocolatey'
Assert-That ($collectorSource -match [regex]::Escape("@('list', '-r', '--no-color')")) 'collector runs choco list -r --no-color'
Assert-That ($collectorSource -match [regex]::Escape("@('outdated', '-r', '--no-color')")) 'collector runs choco outdated -r --no-color'
Assert-That ($collectorSource -match [regex]::Escape("'choco --version'")) 'collector documents the --version capability probe'
Assert-That ($collectorSource -match 'pinned in Chocolatey') 'collector explains the pinned state instead of inventing a version'
Assert-That ($collectorSource -match 'not upgradable until it is unpinned') 'pinned rows carry an explicit per-row note'
Assert-That (-not ($collectorSource -match 'manager_error = .*pinned')) 'a pinned package does not poison manager_error (pruning stays intact)'
Assert-That ($collectorSource -match 'choco-last-scan.json') 'collector caches under its own file name'
Assert-That ($collectorSource -match 'ConvertTo-Json -InputObject') 'collector keeps a one-row JSON array with -InputObject'
Assert-That ($collectorSource -notmatch '(?m)^\s*&\s*\$script:ChocoExe') 'collector has no unbounded direct choco invocation'
Assert-That ($collectorSource -match 'Stop-ProcessTree') 'collector kills the choco process tree on timeout'
Assert-That ($collectorSource -match [regex]::Escape('$script:Errors')) 'collector aggregates scan errors into manager_error'
Assert-That ($collectorSource -match 'chocolatey is not installed on this machine') 'an absent choco is a normal state, not an inventory error'
Assert-That ($collectorSource -match 'chocolatey is not usable') 'a stub without a working install is reported, never raised'

Assert-That ($runnerSource -match ([regex]::Escape("ValidateSet('winget', 'choco')"))) 'runner exposes -Manager winget|choco'
Assert-That ($runnerSource -match [regex]::Escape('[string]$ChocoExe')) 'runner accepts an explicit -ChocoExe'
Assert-That ($runnerSource -match ([regex]::Escape('function Find-ChocoRunnerExe'))) 'runner discovers choco.exe itself (WSL2 keeps a Windows choco.exe while there is none in the distro)'
Assert-That ($runnerSource -match ([regex]::Escape('function Test-ChocoRunner'))) 'runner probes choco --version before acting'
Assert-That ($runnerSource -match ([regex]::Escape('CHOCO-UNAVAILABLE'))) 'runner reports an unusable Chocolatey as CHOCO-UNAVAILABLE'
Assert-That ($runnerSource -match ([regex]::Escape("@('install', `$Id, '-y', '--no-progress')"))) 'Install maps to choco install <id> -y --no-progress'
Assert-That ($runnerSource -match ([regex]::Escape("@('upgrade', `$Id, '-y', '--no-progress')"))) 'Upgrade maps to choco upgrade <id> -y --no-progress'
Assert-That ($runnerSource -match ([regex]::Escape("@('upgrade', 'all', '-y', '--no-progress')"))) 'UpgradeAll maps to choco upgrade all -y --no-progress'
Assert-That ($runnerSource -match ([regex]::Escape("@('uninstall', `$Id, '-y')"))) 'Uninstall maps to choco uninstall <id> -y'
Assert-That ($runnerSource -match ([regex]::Escape('function Add-ChocoExclusions'))) 'UpgradeAll protects the blacklist by pinning'
Assert-That ($runnerSource -match ([regex]::Escape('function Remove-ChocoExclusions'))) 'UpgradeAll releases exactly the pins it created'
Assert-That ($runnerSource -match 'already pinned - leaving that pin in place') 'an operator pin is never touched by the blacklist step'
Assert-That ($runnerSource -match 'blacklisted packages cannot be protected - refusing the upgrade') 'an unappliable pin refuses the upgrade instead of upgrading a blacklisted package'
Assert-That ($runnerSource -match 'cannot read the current choco pins - refusing the upgrade') 'an unreadable pin list fails closed'
Assert-That ($runnerSource -match ([regex]::Escape('$Code -eq 3010'))) 'runner keeps the reboot-pending marker'
Assert-That ($runnerSource -match ([regex]::Escape('$Code -eq 1641'))) 'runner treats 1641 (reboot initiated) as a reboot marker'
Assert-That ($runnerSource -match 'Never swallow a non-zero exit code') 'runner documents that a non-zero choco exit is reported'
Assert-That ($runnerSource -match ([regex]::Escape("'choco-last-scan.json'"))) 'runner invalidates the choco collector cache after a change'
Assert-That ($runnerSource -match 'chocolatey not available on this machine') 'runner logs the unavailable state at Error level'

Assert-That ($wrapperSource -match ([regex]::Escape('[string]$ChocoCollectorPath'))) 'wrapper accepts a staged choco collector path'
Assert-That ($wrapperSource -match 'choco collector not staged') 'wrapper skips a missing choco collector instead of failing the scan'
Assert-That ($wrapperSource -match 'Chocolatey rows') 'wrapper documents winget-first, choco-second ordering'

Write-Host '== backend registration contract =='
$modelsSource = Get-Content (Join-Path $backend 'models.py') -Raw
$servicesSource = Get-Content (Join-Path $backend 'services.py') -Raw
$quickscanSource = Get-Content (Join-Path $backend 'quickscan.py') -Raw
$setupSource = Get-Content (Join-Path $backend 'management/commands/pkgmgr_setup.py') -Raw
Assert-That ($modelsSource -match ([regex]::Escape('("choco", "Chocolatey")'))) 'PkgPackage.MANAGER_CHOICES carries choco'
$orderMatch = [regex]::Match($modelsSource, '(?s)MANAGER_ORDER = \((.*?)\)')
Assert-That ($orderMatch.Success -and $orderMatch.Groups[1].Value -match '"winget"\s*,\s*"choco"') 'MANAGER_ORDER lists choco directly after winget'
Assert-That ($servicesSource -match ([regex]::Escape('community.chocolatey.org/api/v2/Search()'))) 'services.py queries the chocolatey.org OData feed'
Assert-That ($servicesSource -match ([regex]::Escape('cached_upstream_search'))) 'the choco search is cached and throttled like the other upstreams'
Assert-That ($quickscanSource -match ([regex]::Escape('win/choco-collector.ps1'))) 'the WIN quick scan stages the choco collector'
Assert-That ($setupSource -match ([regex]::Escape('win/choco-collector.ps1'))) 'the WIN bootstrap packages the choco collector'

# ---------------------------------------------------------------------------
# Runtime fixtures
# ---------------------------------------------------------------------------
$script:IsPosix = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Unix
$script:PwshExe = (Get-Process -Id $PID).Path
if (-not $script:PwshExe) { $script:PwshExe = 'pwsh' }
$script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ('ocs-pkgmgr-choco-tests-' + [guid]::NewGuid().ToString('N'))
$script:FakeBin = Join-Path $script:Work 'bin'
$script:EmptyBin = Join-Path $script:Work 'empty-bin'
$null = New-Item -ItemType Directory -Path $script:FakeBin -Force
$null = New-Item -ItemType Directory -Path $script:EmptyBin -Force

$fakeChoco = Join-Path $script:FakeBin 'choco.exe'
@'
#!/bin/bash
# Fake Chocolatey for hermetic pkgmgr tests: every documented invocation is
# answered from the state directory and recorded in calls.log.
state="${FAKE_CHOCO_STATE:?FAKE_CHOCO_STATE is not set}"
[ -d "$state" ] || { printf 'fake choco: no state dir: %s\n' "$state" >&2; exit 127; }
printf '%s\n' "$*" >> "$state/calls.log"
flag() { [ -e "$state/$1" ]; }
emit() { if [ -f "$state/$1" ]; then cat "$state/$1"; fi; return 0; }

cmd="$1"
case "$cmd" in
    --version)
        if flag 'version-fail'; then
            printf 'choco: the shim has no chocolateyInstall - not a working install\n' >&2
            exit 1
        fi
        if [ -f "$state/version.txt" ]; then cat "$state/version.txt"; else printf '2.2.2\n'; fi
        exit 0
        ;;
    list)
        if flag 'list-fail'; then printf 'Access is denied.\n' >&2; exit 1; fi
        emit 'list.txt'
        exit 0
        ;;
    outdated)
        if flag 'outdated-fail'; then printf 'Access is denied.\n' >&2; exit 1; fi
        emit 'outdated.txt'
        exit 0
        ;;
    pin)
        sub="$2"
        case "$sub" in
            list)
                if flag 'pinlist-fail'; then exit 1; fi
                emit 'pins.txt'
                exit 0
                ;;
            add)
                if flag 'pin-add-fail'; then printf 'pin add failed\n' >&2; exit 1; fi
                id="${3#-n=}"
                printf '%s|1.0.0\n' "$id" >> "$state/pins.txt"
                printf 'Chocolatey v2.2.2\nPinned %s\n' "$id"
                exit 0
                ;;
            remove)
                id="${3#-n=}"
                if [ -f "$state/pins.txt" ]; then
                    grep -v "^${id}|" "$state/pins.txt" > "$state/pins.tmp" || true
                    mv "$state/pins.tmp" "$state/pins.txt"
                fi
                printf 'Unpinned %s\n' "$id"
                exit 0
                ;;
        esac
        printf 'fake choco: unhandled pin subcommand: %s\n' "$sub" >&2
        exit 1
        ;;
    install|upgrade|uninstall)
        printf 'action:%s\n' "$*" >> "$state/actions.log"
        if flag 'reboot-text'; then
            printf 'The package requested a reboot. A reboot is required to complete the installation.\n'
            exit 0
        fi
        code=0
        if [ -f "$state/exit-code.txt" ]; then code="$(cat "$state/exit-code.txt")"; fi
        printf 'Chocolatey performed %s\n' "$cmd"
        exit "$code"
        ;;
esac
printf 'fake choco: unhandled command: %s\n' "$*" >&2
exit 1
'@ | Set-Content -Path $fakeChoco -Encoding UTF8

function ConvertTo-TestArgument {
    param([string]$Value)
    if ($Value.IndexOf([char]34) -ge 0) { throw 'double quote in test argument' }
    if (-not $Value) { return '""' }
    if ($Value -match '\s') {
        $escaped = $Value -replace '(\\+)$', '$1$1'
        return '"{0}"' -f $escaped
    }
    return $Value
}

function Read-TestText {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return '' }
    $stream = [System.IO.FileStream]::new(
        $Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
        ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    try {
        $reader = [System.IO.StreamReader]::new($stream)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally {
        $stream.Dispose()
    }
}

function Split-TestLines {
    param([string]$Text)
    if (-not $Text) { return @() }
    $lines = @($Text -split '\r?\n')
    if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') {
        $lines = @($lines | Select-Object -First ($lines.Count - 1))
    }
    return $lines
}

function Stop-TestProcessTree {
    param([int]$ProcessId, [int]$Depth = 0)
    if ($Depth -gt 6) { return }
    try {
        $children = @(& pgrep -P $ProcessId 2>$null)
        foreach ($child in $children) {
            try { Stop-TestProcessTree -ProcessId ([int]"$child") -Depth ($Depth + 1) } catch { }
        }
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    } catch { }
}

function Invoke-Tool {
    param(
        [string]$ScriptPath,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        [switch]$NoFakeChoco,
        [int]$WaitMilliseconds = 60000
    )
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    $oldPath = $env:PATH
    $saved = @{}
    try {
        foreach ($key in $Environment.Keys) {
            $saved[$key] = [System.Environment]::GetEnvironmentVariable($key)
            Set-Item -Path "Env:$key" -Value ("$($Environment[$key])")
        }
        $env:PATH = if ($NoFakeChoco) {
            $script:EmptyBin
        } else {
            $script:FakeBin + [System.IO.Path]::PathSeparator + $oldPath
        }
        $allArguments = @('-NoProfile', '-File', $ScriptPath) + $Arguments
        $quoted = @($allArguments | ForEach-Object { ConvertTo-TestArgument "$_" })
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $proc = Start-Process -FilePath $script:PwshExe -ArgumentList $quoted -PassThru `
            -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $null = $proc.Handle
        $timedOut = $false
        if (-not $proc.WaitForExit($WaitMilliseconds)) {
            $timedOut = $true
            Stop-TestProcessTree -ProcessId $proc.Id
            $code = 124
        } else {
            $proc.WaitForExit()
            $code = $proc.ExitCode
        }
        $watch.Stop()
        $stdout = @(Split-TestLines (Read-TestText $outFile))
        $stderr = @(Split-TestLines (Read-TestText $errFile))
        return @{
            Code = $code; TimedOut = $timedOut; ElapsedMilliseconds = $watch.ElapsedMilliseconds
            Stdout = $stdout; Stderr = $stderr
            StdoutText = ($stdout -join "`n"); StderrText = ($stderr -join "`n")
        }
    } finally {
        $env:PATH = $oldPath
        foreach ($key in $saved.Keys) {
            if ($null -eq $saved[$key]) {
                Remove-Item -Path "Env:$key" -ErrorAction SilentlyContinue
            } else {
                Set-Item -Path "Env:$key" -Value $saved[$key]
            }
        }
        Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

function New-Case {
    param([string]$Name)
    $dir = Join-Path $script:Work ($Name + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $state = Join-Path $dir 'state'
    $cache = Join-Path $dir 'cache'
    $logs = Join-Path $dir 'logs'
    foreach ($path in @($state, $cache, $logs)) {
        $null = New-Item -ItemType Directory -Path $path -Force
    }
    $script:LastCase = @{
        Dir = $dir; State = $state; Cache = $cache; Logs = $logs
        Calls = (Join-Path $state 'calls.log')
        Actions = (Join-Path $state 'actions.log')
        Pins = (Join-Path $state 'pins.txt')
    }
    [System.IO.File]::WriteAllText($script:LastCase.Calls, '')
    return $script:LastCase
}

function Set-StateFile {
    param($Case, [string]$Name, [string]$Content)
    [System.IO.File]::WriteAllText((Join-Path $Case.State $Name), $Content)
}

function Set-StateFlag {
    param($Case, [string]$Name)
    [System.IO.File]::WriteAllText((Join-Path $Case.State $Name), '')
}

function Invoke-CollectorCase {
    param($Case, [string[]]$ExtraArguments = @(), [switch]$NoFakeChoco, [int]$TimeoutSeconds = 10)
    $arguments = @(
        '-CacheDir', $Case.Cache, '-LogDir', $Case.Logs, '-TimeoutSeconds', "$TimeoutSeconds"
    ) + $ExtraArguments
    return Invoke-Tool -ScriptPath $collector -Arguments $arguments `
        -Environment @{ FAKE_CHOCO_STATE = $Case.State } -NoFakeChoco:$NoFakeChoco
}

function Invoke-RunnerCase {
    param(
        $Case,
        [string[]]$Arguments = @(),
        [switch]$NoFakeChoco,
        # The runner validates 30..86400, so the harness never goes below it.
        [int]$TimeoutSeconds = 30
    )
    $allArguments = @('-LogDir', $Case.Logs, '-TimeoutSeconds', "$TimeoutSeconds") + $Arguments
    return Invoke-Tool -ScriptPath $runner -Arguments $allArguments `
        -Environment @{
            FAKE_CHOCO_STATE = $Case.State
            PKG_CACHE_DIR = $Case.Cache
        } -NoFakeChoco:$NoFakeChoco
}

function Set-HealthyMachine {
    param($Case)
    Set-StateFile $Case 'version.txt' "2.2.2`n"
    Set-StateFile $Case 'list.txt' "7zip|23.1`ngit|2.40.0`nnodejs|18.0.0`npython|3.11.4`n"
    Set-StateFile $Case 'outdated.txt' "7zip|23.1|24.0|false`nnodejs|18.0.0|20.0.0|true`n"
}

if ($script:IsPosix) {
    & chmod +x $fakeChoco
}

if ($script:IsPosix) {
    Write-Host '== collector: healthy machine =='
    $case = New-Case 'healthy'
    Set-HealthyMachine $case
    $r = Invoke-CollectorCase -Case $case -ExtraArguments @('-NoCache')
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 4) 'healthy scan exits 0 with one row per installed package'
    Assert-That (Test-RowSchema $rows) 'every choco row carries the full 14-field schema'
    Assert-That (@($rows | Where-Object { $_.manager -eq 'choco' -and $_.source -eq 'chocolatey' -and $_.scope -eq 'machine' }).Count -eq 4) 'rows are tagged choco/chocolatey/machine'
    Assert-That (@($rows | Where-Object { $_.pm_version -eq '2.2.2' -and $_.manager_version -eq '2.2.2' -and $_.pm_available -and $_.manager_available }).Count -eq 4) 'the probed choco version is reported on every row'
    Assert-That (@($rows | Where-Object { "$($_.manager_error)" -ne '' }).Count -eq 0) 'a healthy machine reports no manager_error'

    $sevenZip = Get-RowById $rows '7zip'
    Assert-That ($sevenZip -and $sevenZip.is_upgradable -and $sevenZip.available_version -eq '24.0' -and $sevenZip.version -eq '23.1') 'an outdated package gets available_version from choco outdated'
    $node = Get-RowById $rows 'nodejs'
    Assert-That ($node -and -not $node.is_upgradable -and "$($node.available_version)" -eq '') 'a pinned package is not upgradable and its available_version stays empty'
    Assert-That ($node -and "$($node.error)" -match 'pinned') 'a pinned package explains itself in the per-row error'
    Assert-That ("$($node.manager_error)" -eq '') 'a pinned package never becomes a provider-wide error'
    $git = Get-RowById $rows 'git'
    Assert-That ($git -and -not $git.is_upgradable -and "$($git.available_version)" -eq '' -and "$($git.error)" -eq '') 'an up-to-date package is neither upgradable nor an error'
    Assert-That ($r.Stdout.Count -eq 1 -and $r.Stdout[0].StartsWith('[')) 'stdout carries exactly one JSON array line'

    Write-Host '== collector: choco absent or unusable =='
    $case = New-Case 'absent'
    $r = Invoke-CollectorCase -Case $case -ExtraArguments @('-NoCache') -NoFakeChoco
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 1) 'a machine without choco still produces one valid row'
    Assert-That (-not $rows[0].manager_available -and "$($rows[0].id)" -eq '') 'no binary means manager_available=false and a state-only row'
    Assert-That (Test-RowSchema $rows) 'the absent state row keeps the 14-field schema'

    $case = New-Case 'stub'
    Set-StateFlag $case 'version-fail'
    $r = Invoke-CollectorCase -Case $case -ExtraArguments @('-NoCache')
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 1) 'a stub without a working install is not an inventory failure'
    Assert-That (-not $rows[0].manager_available) 'the stub is reported with manager_available=false'
    Assert-That ("$($rows[0].manager_error)" -match 'not usable') 'the stub failure names the --version probe'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -match '^(list|outdated)' }).Count -eq 0) 'an unusable choco is never asked for a package list'

    Write-Host '== collector: read failures stay honest =='
    $case = New-Case 'list-fail'
    Set-HealthyMachine $case
    Set-StateFlag $case 'list-fail'
    $r = Invoke-CollectorCase -Case $case -ExtraArguments @('-NoCache')
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 1) 'a refused list read yields a state row, not a crash'
    Assert-That ($rows[0].manager_available -and "$($rows[0].manager_error)" -match 'choco list failed') 'the refused list read is reported in manager_error'

    $case = New-Case 'outdated-fail'
    Set-HealthyMachine $case
    Set-StateFlag $case 'outdated-fail'
    $r = Invoke-CollectorCase -Case $case -ExtraArguments @('-NoCache')
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 4) 'a refused outdated read still lists the installed packages'
    Assert-That (@($rows | Where-Object { $_.is_upgradable -or "$($_.available_version)" -ne '' }).Count -eq 0) 'no available version is invented when outdated fails'
    Assert-That (@($rows | Where-Object { "$($_.manager_error)" -match 'choco outdated failed' }).Count -eq 4) 'the outdated failure is visible on every row'

    Write-Host '== collector: parsing and cache =='
    $case = New-Case 'parse'
    Set-StateFile $case 'version.txt' "2.2.2`n"
    Set-StateFile $case 'list.txt' "Chocolatey v2.2.2`n2 packages installed.`n7zip|23.1`nawssamcli`nbad id|1.0`n-flag|1.0`n7zip|9.9`n"
    Set-StateFile $case 'outdated.txt' "Chocolatey v2.2.2`nOutdated Packages`n7zip|23.1|24.0|false`n"
    $r = Invoke-CollectorCase -Case $case -ExtraArguments @('-NoCache')
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 1) 'headers, blank lines, extension-less names and invalid tokens are ignored'
    Assert-That ($rows[0].id -eq '7zip' -and $rows[0].version -eq '9.9') 'the last duplicate wins instead of producing two rows'

    $case = New-Case 'cache'
    Set-HealthyMachine $case
    $first = Invoke-CollectorCase -Case $case -ExtraArguments @('-NoCache')
    $second = Invoke-CollectorCase -Case $case
    $firstRows = @(Get-JsonRows $first.Stdout)
    $secondRows = @(Get-JsonRows $second.Stdout)
    Assert-That ($second.Code -eq 0 -and $secondRows.Count -eq $firstRows.Count) 'the second scan returns the cached row set'
    Assert-That ($second.Stdout[0] -eq $first.Stdout[0]) 'the cached payload is printed verbatim'
    Assert-That (Test-Path (Join-Path $case.Cache 'choco-last-scan.json')) 'a complete scan writes choco-last-scan.json'
    $cacheCalls = @(Get-Calls $case | Where-Object { $_ -match '^(list|outdated)' }).Count
    Assert-That ($cacheCalls -eq 2) 'a cache hit does not call choco again (one list and one outdated for the first scan)'

    $case = New-Case 'cache-partial'
    Set-HealthyMachine $case
    Set-StateFlag $case 'outdated-fail'
    $null = Invoke-CollectorCase -Case $case -ExtraArguments @('-NoCache')
    Assert-That (-not (Test-Path (Join-Path $case.Cache 'choco-last-scan.json'))) 'a partial scan is never cached as authoritative'

    Write-Host '== runner: install/upgrade/uninstall =='
    $case = New-Case 'install'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Install', '-PackageId', 'vim', '-Manager', 'choco')
    Assert-That ($r.Code -eq 0) 'install of a missing package exits 0'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -eq 'install vim -y --no-progress' }).Count -eq 1) 'install runs choco install <id> -y --no-progress'
    Assert-That ($r.StdoutText -match 'SUCCESS:') 'install reports SUCCESS on stdout'

    $case = New-Case 'install-present'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Install', '-PackageId', '7zip', '-Manager', 'choco')
    Assert-That ($r.Code -eq 0 -and $r.StdoutText -match 'ALREADY-INSTALLED') 'installing an installed package is an idempotent no-op'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -match '^install ' }).Count -eq 0) 'no choco install runs when the package is present'

    $case = New-Case 'upgrade'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Upgrade', '-PackageId', '7zip', '-Manager', 'choco')
    Assert-That ($r.Code -eq 0) 'upgrading an outdated package exits 0'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -eq 'upgrade 7zip -y --no-progress' }).Count -eq 1) 'upgrade runs choco upgrade <id> -y --no-progress'

    $case = New-Case 'upgrade-satisfied'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Upgrade', '-PackageId', 'git', '-Manager', 'choco')
    Assert-That ($r.Code -eq 0 -and $r.StdoutText -match 'ALREADY-SATISFIED: git') 'an up-to-date package is reported ALREADY-SATISFIED'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -match '^upgrade ' }).Count -eq 0) 'no choco upgrade runs for an up-to-date package'

    $case = New-Case 'uninstall'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Uninstall', '-PackageId', 'nodejs', '-Manager', 'choco')
    Assert-That ($r.Code -eq 0) 'uninstalling an installed package exits 0'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -eq 'uninstall nodejs -y' }).Count -eq 1) 'uninstall runs choco uninstall <id> -y'

    $case = New-Case 'uninstall-absent'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Uninstall', '-PackageId', 'absent', '-Manager', 'choco')
    Assert-That ($r.Code -eq 0 -and $r.StdoutText -match 'ALREADY-ABSENT: absent') 'uninstalling an absent package is an idempotent no-op'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -match '^uninstall ' }).Count -eq 0) 'no choco uninstall runs for an absent package'

    $case = New-Case 'reinstall'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Reinstall', '-PackageId', '7zip', '-Manager', 'choco')
    $actions = @(Get-Content -LiteralPath $case.Actions 2>$null | Where-Object { "$_" -ne '' })
    Assert-That ($r.Code -eq 0) 'reinstall of an installed package exits 0'
    Assert-That ($actions.Count -eq 2 -and $actions[0] -eq 'action:uninstall 7zip -y' -and $actions[1] -eq 'action:install 7zip -y --no-progress') 'reinstall uninstalls then installs'

    Write-Host '== runner: UpgradeAll and the blacklist =='
    $case = New-Case 'upgradeall'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'UpgradeAll', '-Manager', 'choco')
    Assert-That ($r.Code -eq 0) 'upgrade all exits 0'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -eq 'upgrade all -y --no-progress' }).Count -eq 1) 'upgrade all runs choco upgrade all -y --no-progress'

    $case = New-Case 'upgradeall-blacklist'
    Set-HealthyMachine $case
    Set-StateFile $case 'pins.txt' "operatorpkg|1.0.0`n"
    $policy = Join-Path $case.Dir 'blacklist.txt'
    [System.IO.File]::WriteAllText($policy, "7zip`noperatorpkg`n")
    $r = Invoke-RunnerCase -Case $case -Arguments @(
        '-Mode', 'UpgradeAll', '-Manager', 'choco', '-UpgradePolicyFile', $policy
    )
    $calls = @(Get-Calls $case)
    $pinAdd = [array]::IndexOf($calls, 'pin add -n=7zip')
    $pinRemove = [array]::IndexOf($calls, 'pin remove -n=7zip')
    $upgradeAll = [array]::IndexOf($calls, 'upgrade all -y --no-progress')
    Assert-That ($r.Code -eq 0) 'upgrade all with a blacklist exits 0'
    Assert-That ($pinAdd -ge 0 -and $upgradeAll -gt $pinAdd -and $pinRemove -gt $upgradeAll) 'the blacklisted id is pinned before and unpinned after the upgrade'
    Assert-That (@($calls | Where-Object { $_ -eq 'pin add -n=operatorpkg' }).Count -eq 0) 'an already pinned package is not pinned twice'
    Assert-That (@($calls | Where-Object { $_ -eq 'pin remove -n=operatorpkg' }).Count -eq 0) 'an operator pin is never removed'
    Assert-That ((Get-Content -LiteralPath $case.Pins) -contains 'operatorpkg|1.0.0') 'the operator pin survives the action'
    Assert-That (-not ((Get-Content -LiteralPath $case.Pins) -match '^7zip\|')) 'the temporary pin is gone afterwards'

    $case = New-Case 'upgradeall-pin-fail'
    Set-HealthyMachine $case
    Set-StateFlag $case 'pin-add-fail'
    $policy = Join-Path $case.Dir 'blacklist.txt'
    [System.IO.File]::WriteAllText($policy, "7zip`n")
    $r = Invoke-RunnerCase -Case $case -Arguments @(
        '-Mode', 'UpgradeAll', '-Manager', 'choco', '-UpgradePolicyFile', $policy
    )
    Assert-That ($r.Code -eq 1) 'a failing pin refuses the whole upgrade with exit 1'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -eq 'upgrade all -y --no-progress' }).Count -eq 0) 'no upgrade runs when the blacklist cannot be protected'
    Assert-That (Test-MarkerOnBoth $r 'blacklisted packages cannot be protected') 'the refusal is reported on both streams'

    $case = New-Case 'upgradeall-pinlist-fail'
    Set-HealthyMachine $case
    Set-StateFlag $case 'pinlist-fail'
    $policy = Join-Path $case.Dir 'blacklist.txt'
    [System.IO.File]::WriteAllText($policy, "7zip`n")
    $r = Invoke-RunnerCase -Case $case -Arguments @(
        '-Mode', 'UpgradeAll', '-Manager', 'choco', '-UpgradePolicyFile', $policy
    )
    Assert-That ($r.Code -eq 1) 'an unreadable pin list fails closed'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -eq 'upgrade all -y --no-progress' }).Count -eq 0) 'no upgrade runs when the pin list cannot be read'

    $case = New-Case 'upgradeall-policy-missing'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @(
        '-Mode', 'UpgradeAll', '-Manager', 'choco',
        '-UpgradePolicyFile', (Join-Path $case.Dir 'does-not-exist.txt')
    )
    Assert-That ($r.Code -eq 1 -and $r.StdoutText -match 'FAILURE exit=1') 'an unreadable policy file fails closed'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -match '^upgrade ' }).Count -eq 0) 'nothing is upgraded without a readable policy'

    $case = New-Case 'upgradeall-nothing'
    Set-HealthyMachine $case
    Set-StateFile $case 'outdated.txt' "Chocolatey v2.2.2`n"
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'UpgradeAll', '-Manager', 'choco')
    Assert-That ($r.Code -eq 0 -and $r.StdoutText -match 'ALREADY-UP-TO-DATE') 'an up-to-date machine reports ALREADY-UP-TO-DATE'
    Assert-That (@(Get-Calls $case | Where-Object { $_ -match '^upgrade ' }).Count -eq 0) 'no choco upgrade runs when nothing is outdated'

    Write-Host '== runner: exit codes, reboot marker, missing choco =='
    # A POSIX shim cannot return 3010/1641: the shell truncates an exit status
    # to 8 bits, so the numeric reboot codes are covered by the source
    # contract above (Test-ChocoRebootRequired) while the documented
    # 'reboot is required' output path is exercised here.
    $case = New-Case 'reboot-text'
    Set-HealthyMachine $case
    Set-StateFlag $case 'reboot-text'
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Upgrade', '-PackageId', '7zip', '-Manager', 'choco')
    # A POSIX parent sees the truncated status (3010 -band 0xFF = 194).
    $expectedReboot = if ($script:IsPosix) { 3010 -band 0xFF } else { 3010 }
    Assert-That ($r.Code -eq $expectedReboot) 'output that states a reboot is required yields the reboot-pending exit code'
    Assert-That (Test-MarkerOnBoth $r 'REBOOT-REQUIRED:') 'the reboot marker goes to both streams'

    $case = New-Case 'failure'
    Set-HealthyMachine $case
    Set-StateFile $case 'exit-code.txt' "5`n"
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Upgrade', '-PackageId', '7zip', '-Manager', 'choco')
    Assert-That ($r.Code -eq 1) 'a non-zero choco exit is reported as failure exit 1'
    Assert-That ($r.StdoutText -match 'FAILURE exit=5') 'the real choco exit code appears in the summary'
    Assert-That (Test-MarkerOnBoth $r 'FAILURE exit=5') 'the failure marker goes to both streams'

    $case = New-Case 'missing'
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'UpgradeAll', '-Manager', 'choco') -NoFakeChoco
    Assert-That ($r.Code -eq 2) 'a machine without choco exits 2'
    Assert-That (Test-MarkerOnBoth $r 'CHOCO-UNAVAILABLE') 'the unavailable marker goes to both streams'

    $case = New-Case 'cache-invalidation'
    Set-HealthyMachine $case
    $cacheFile = Join-Path $case.Cache 'choco-last-scan.json'
    [System.IO.File]::WriteAllText($cacheFile, '[{"id":"7zip"}]')
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Upgrade', '-PackageId', '7zip', '-Manager', 'choco')
    Assert-That ($r.Code -eq 0 -and -not (Test-Path $cacheFile)) 'a successful action drops the stale choco collector cache'

    $case = New-Case 'cache-invalidation-reboot'
    Set-HealthyMachine $case
    Set-StateFlag $case 'reboot-text'
    $cacheFile = Join-Path $case.Cache 'choco-last-scan.json'
    [System.IO.File]::WriteAllText($cacheFile, '[{"id":"7zip"}]')
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Upgrade', '-PackageId', '7zip', '-Manager', 'choco')
    Assert-That ($r.Code -eq $expectedReboot -and -not (Test-Path $cacheFile)) 'the cache is dropped on the reboot-pending path too'

    $case = New-Case 'close-processes'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @(
        '-Mode', 'Upgrade', '-PackageId', '7zip', '-Manager', 'choco',
        '-CloseProcesses', 'ocs-choco-does-not-exist', '-CloseGracePeriodSeconds', '0'
    )
    Assert-That ($r.Code -eq 0) '-Close is accepted by the choco path and does not break the action'

    Write-Host '== runner: winget stays the default =='
    $case = New-Case 'default-winget'
    Set-HealthyMachine $case
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'UpgradeAll')
    Assert-That (Test-MarkerOnBoth $r 'WINGET-UNAVAILABLE') 'omitting -Manager keeps the winget path (no choco calls)'
    Assert-That (@(Get-Calls $case).Count -eq 0) 'the winget path never shells out to choco'

    Write-Host '== wrapper: choco is the second provider =='
    $case = New-Case 'wrapper'
    Set-HealthyMachine $case
    $fakeWinget = Join-Path $case.Dir 'fake-winget.ps1'
    @'
param([int]$TimeoutSeconds = 120, [string]$CacheDir = '', [switch]$NoCache, [string]$LogDir = '')
$fields = @('id','name','version','available_version','is_upgradable','source','manager','scope','pm_available','pm_version','error','manager_available','manager_version','manager_error')
$row = [ordered]@{}
$values = @('7zip.7zip','7-Zip','23.1','','false','winget','winget','machine','true','1.6.3482','','true','1.6.3482','')
for ($i = 0; $i -lt $fields.Count; $i++) { $row[$fields[$i]] = $values[$i] }
[Console]::Out.WriteLine((ConvertTo-Json -InputObject @($row) -Depth 5 -Compress))
'@ | Set-Content -Path $fakeWinget -Encoding UTF8
    $r = Invoke-Tool -ScriptPath $wrapper -Arguments @(
        '-NoCache', '-CacheDir', $case.Cache, '-LogDir', $case.Logs,
        '-TimeoutSeconds', '30', '-ProviderTimeoutSeconds', '10',
        '-WingetCollectorPath', $fakeWinget,
        '-ChocoCollectorPath', $collector,
        '-BrewCollectorPath', (Join-Path $case.Dir 'brew-not-staged.ps1')
    ) -Environment @{ FAKE_CHOCO_STATE = $case.State }
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 6) 'the wrapper returns winget, every choco row and the brew state row'
    Assert-That ($rows[0].manager -eq 'winget') 'winget rows stay first'
    Assert-That (@($rows | Where-Object { $_.manager -eq 'choco' }).Count -eq 4) 'the choco collector is invoked as the second provider'
    Assert-That ($rows[1].manager -eq 'choco') 'choco rows follow immediately after winget'
    Assert-That (Test-RowSchema $rows) 'wrapped provider rows keep the 14-field schema'

    $case = New-Case 'wrapper-timeout'
    Set-HealthyMachine $case
    $sleepingChoco = Join-Path $case.Dir 'sleeping-choco.ps1'
    @'
param([int]$TimeoutSeconds = 120, [string]$CacheDir = '', [switch]$NoCache, [string]$LogDir = '')
Start-Sleep -Seconds 120
'@ | Set-Content -Path $sleepingChoco -Encoding UTF8
    $r = Invoke-Tool -ScriptPath $wrapper -Arguments @(
        '-NoCache', '-CacheDir', $case.Cache, '-LogDir', $case.Logs,
        '-TimeoutSeconds', '30', '-ProviderTimeoutSeconds', '5',
        '-WingetCollectorPath', $fakeWinget,
        '-ChocoCollectorPath', $sleepingChoco,
        '-BrewCollectorPath', (Join-Path $case.Dir 'brew-not-staged.ps1')
    ) -Environment @{ FAKE_CHOCO_STATE = $case.State }
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $r.ElapsedMilliseconds -lt 45000) 'a hanging choco collector stays bounded and inventory exits 0'
    Assert-That ($rows[0].manager -eq 'winget' -and $rows[1].manager -eq 'choco') 'the timeout still yields both provider rows in order'
    Assert-That ("$($rows[1].manager_error)" -match 'timed out') 'the timeout is confined to the choco provider'
    Assert-That (-not $rows[1].manager_available) 'a timed-out provider is reported unavailable instead of guessed'
} else {
    Write-Host '  (runtime fake-choco fixtures skipped on this host)'
}

Write-Host "`n$script:Passes passed, $script:Failures failed"
Remove-Item -Recurse -Force $script:Work -ErrorAction SilentlyContinue
if ($script:Failures -gt 0) { exit 1 }
exit 0
