<#
.SYNOPSIS
  Hermetic fixture tests for the Windows WSL2 brew collector, runner and
  combined pkgmgr collector.

  Run: /tmp/pwsh/pwsh -NoProfile -File tests/test-pkgmgr-win-brew.ps1

  No real WSL, brew or winget is used. On POSIX hosts a fake wsl.exe records
  every command and emulates brew. Runtime fixtures are skipped on Windows;
  AST, parser-function and source-contract checks still run there.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$collector = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/brew-collector.ps1'
$runner = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/brew-runner.ps1'
$wrapper = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/pkgmgr-collector.ps1'
$existingWinTest = Join-Path $PSScriptRoot 'test-pkgmgr-win.ps1'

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

function Get-FunctionSource {
    param([string]$Path, [string[]]$Names)
    $text = Get-Content $Path -Raw
    foreach ($name in $Names) {
        $pattern = '(?s)(function ' + [regex]::Escape($name) + ' \{.*?\r?\n\})'
        $match = [regex]::Match($text, $pattern)
        if (-not $match.Success) { throw "function $name not found in $Path" }
        $match.Value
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

function Test-MarkerOnBoth {
    param($Result, [string]$Marker)
    return ($Result.StdoutText.Contains($Marker) -and $Result.StderrText.Contains($Marker))
}

Write-Host '== AST and integration contract =='
foreach ($path in @($collector, $runner, $wrapper, $existingWinTest)) {
    Assert-AstParses -Path $path
}
foreach ($path in @($collector, $runner, $wrapper)) {
    $source = Get-Content $path -Raw
    Assert-That ($source -match 'SYSTEM' -and $source -match 'per-user') "$(Split-Path -Leaf $path) keeps the per-user/SYSTEM WSL limitation visible"
    Assert-That ($source -match 'Blank-manager Windows jobs') "$(Split-Path -Leaf $path) documents blank-manager Windows remaining winget-only"
}
$runnerSource = Get-Content $runner -Raw
$collectorSource = Get-Content $collector -Raw
$wrapperSource = Get-Content $wrapper -Raw
Assert-That ($runnerSource -match [regex]::Escape('[Console]::Out.WriteLine') -and $runnerSource -match [regex]::Escape('[Console]::Error.WriteLine')) 'runner writes final markers on both stdout and stderr'
Assert-That ($runnerSource -match 'no combined runner') 'runner documents that no combined runner is provided'
Assert-That ($runnerSource -match [regex]::Escape('^[A-Za-z0-9_][A-Za-z0-9_.-]{0,254}$')) 'runner uses the narrow process-name contract'
Assert-That ($collectorSource -match 'ConvertTo-Json -InputObject') 'collector preserves a one-row JSON array with -InputObject'
Assert-That ($collectorSource -notmatch [regex]::Escape('& $script:WslExe')) 'collector has no direct untimed wsl.exe fallback'
Assert-That ($runnerSource -notmatch [regex]::Escape('& $script:WslExe')) 'runner has no direct untimed wsl.exe fallback'
Assert-That ($wrapperSource -match 'winget rows come FIRST') 'wrapper documents winget-first primary-provider ordering'
# A successful action makes the collector's cached payload (24h TTL) describe
# the pre-action machine, so the runner must drop it - also on the
# reboot-pending path, where the change did happen.
Assert-That ($runnerSource -match 'function Clear-CollectorCache') 'runner has a collector-cache invalidator'
Assert-That ($runnerSource -match [regex]::Escape('brew-last-scan.json')) 'runner invalidates the brew cache file'
Assert-That ($runnerSource -match [regex]::Escape('$ExitCode -eq 3010')) 'runner invalidates the cache on the reboot-pending success path'
# UpgradeAll blacklist: brew can pin formulae, so the runner pins the staged
# list for the duration of the action and releases only its own pins.
Assert-That ($runnerSource -match ([regex]::Escape('[string]$UpgradePolicyFile'))) 'runner accepts -UpgradePolicyFile'
Assert-That ($runnerSource -match 'function Add-BrewExclusions') 'runner has a brew pin step for the blacklist'
Assert-That ($runnerSource -match 'function Remove-BrewExclusions') 'runner releases the pins it created'
Assert-That ($runnerSource -match ([regex]::Escape('cannot be pinned - refusing the brew upgrade'))) 'a blacklisted cask refuses the upgrade instead of being upgraded'
Assert-That ($runnerSource -match [regex]::Escape('blacklisted packages cannot be protected')) 'an unappliable pin refuses the upgrade'
$policyGuard = [regex]::Match($runnerSource, "(?s)if \(.UpgradePolicyFile\) \{.*?\n    \}")
Assert-That ($policyGuard.Success -and $policyGuard.Value -match "Mode -ne 'UpgradeAll'") 'the policy file is only honoured for UpgradeAll'
$uaBranch = [regex]::Match($runnerSource, "(?s)'UpgradeAll' \{.*?\n        \}")
Assert-That ($uaBranch.Success -and $uaBranch.Value -match 'Add-BrewExclusions' -and $uaBranch.Value -match 'Remove-BrewExclusions') 'UpgradeAll pins before the upgrade and releases in a finally block'

$clearOnFailure = [regex]::Match($runnerSource, '(?s)function Finish-Action \{.*?\n\}')
Assert-That ($clearOnFailure.Success -and $clearOnFailure.Value -match 'Clear-CollectorCache' -and
    $clearOnFailure.Value -match '\$ExitCode -eq 0' -and $clearOnFailure.Value -match '\$ExitCode -eq 3010') 'runner invalidates the cache only for success or reboot-pending (never for a failure)'

Write-Host '== parser functions and token fixtures =='
$parserSource = Get-FunctionSource -Path $collector -Names @(
    'Test-SafeScopedSegment', 'Test-SafePackageId',
    'ConvertFrom-BrewListVersions', 'ConvertFrom-BrewOutdated'
)
Invoke-Expression ($parserSource -join "`n")
$processSource = Get-FunctionSource -Path $runner -Names @('Test-SafeProcessName', 'Test-SafeProcessList')
Invoke-Expression ($processSource -join "`n")

foreach ($id in @('@scope/pkg', 'name+test', 'name:test', 'name~test', 'name@test', 'python@3.12')) {
    Assert-That (Test-SafePackageId -Value $id) "valid package id accepted: $id"
}
foreach ($id in @(
    '-y', '--purge', '~root', '../../tmp/x', '/tmp/x', './x', '..\tmp\x',
    '@../..', '@scope/../x', '@scope/.', '@scope/..', '@scope/pkg/extra',
    'foo/bar', 'foo\bar', '.', '..', '@scope'
)) {
    Assert-That (-not (Test-SafePackageId -Value $id)) "unsafe package id rejected: $id"
}
foreach ($name in @('name-test', 'name_test', 'name.test', 'Name123', '_service')) {
    Assert-That (Test-SafeProcessName -Name $name) "valid narrow process name accepted: $name"
}
foreach ($name in @(
    '-y', '--purge', '~root', '.hidden', '.', '..', 'name+test', 'name:test',
    'name~test', 'name@test', '@scope/pkg', '../x', '/tmp/x', '..\tmp\x',
    'white space', 'name/test'
)) {
    Assert-That (-not (Test-SafeProcessName -Name $name)) "unsafe/non-narrow process name rejected: $name"
}
Assert-That (Test-SafeProcessList -List 'name-test,name_test,name.test') 'valid comma-separated process list accepted'
Assert-That (-not (Test-SafeProcessList -List 'name-test,name+test')) 'one broad-charset process entry rejects the whole list'
Assert-That (Test-SafeProcessList -List '') 'empty process list accepted'

$listRows = @(ConvertFrom-BrewListVersions -Lines @(
    'wget 1.21.4', 'python@3.12 3.12.3 3.12.2', 'firefox 126.0'
) -Source 'homebrew')
Assert-That ($listRows.Count -eq 3) 'brew list fixture parses three rows'
Assert-That ($listRows[1].id -eq 'python@3.12' -and $listRows[1].version -eq '3.12.3') 'brew list keeps @ ids and the first installed version'
$malformedRows = @(ConvertFrom-BrewListVersions -Lines @(
    'one line', 'garbage no-digits', '-y 1.0', '../../tmp/x 1.0', 'valid 1.0'
) -Source 'homebrew')
Assert-That ($malformedRows.Count -eq 1 -and $malformedRows[0].id -eq 'valid') 'malformed/unsafe brew list lines are tolerated and filtered'
$outdatedMap = ConvertFrom-BrewOutdated -Lines @(
    'wget (1.21.4 -> 1.21.5)', 'firefox (126.0 -> 126.0.1)', 'malformed'
)
Assert-That ($outdatedMap.Count -eq 2) 'outdated fixture parses two upgrades and ignores malformed lines'
Assert-That ($outdatedMap['wget'] -eq '1.21.5' -and $outdatedMap['firefox'] -eq '126.0.1') 'outdated available versions parsed from (old -> new)'

# ----------------------- POSIX fake-wsl runtime harness -----------------------
$script:IsPosix = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Unix
$script:PwshExe = (Get-Process -Id $PID).Path
if (-not $script:PwshExe) { $script:PwshExe = 'pwsh' }
$script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ('ocs-pkgmgr-wsl-brew-tests-' + [guid]::NewGuid().ToString('N'))
$script:FakeBin = Join-Path $script:Work 'bin'
$script:EmptyBin = Join-Path $script:Work 'empty-bin'
$null = New-Item -ItemType Directory -Path $script:FakeBin -Force
$null = New-Item -ItemType Directory -Path $script:EmptyBin -Force

$fakeWsl = Join-Path $script:FakeBin 'wsl.exe'
@'
#!/bin/bash
# Hermetic fake wsl.exe: parse -e bash -lc <cmd>; never eval inner commands.
set -f
cmd=""
while [ $# -gt 0 ]; do
    case "$1" in
        -lc) shift; cmd="${1:-}"; break ;;
        *) shift ;;
    esac
done
if [ -z "$cmd" ]; then
    printf 'ARGS=%s\n' "$*" >> "${FAKE_WSL_CALLS:?FAKE_WSL_CALLS not set}"
    exit 1
fi
printf 'CMD=%s\n' "$cmd" >> "${FAKE_WSL_CALLS:?FAKE_WSL_CALLS not set}"
if [ -n "${FAKE_WSL_SLEEP_MATCH:-}" ]; then
    case "$cmd" in
        $FAKE_WSL_SLEEP_MATCH) exec sleep "${FAKE_WSL_SLEEP:-300}" ;;
    esac
fi
if [ "$cmd" = "true" ]; then
    exit "${FAKE_WSL_PROBE_RC:-0}"
fi
if [ "$cmd" = "command -v brew" ]; then
    if [ "${FAKE_WSL_NO_BREW:-0}" = "1" ]; then exit 1; fi
    printf '/home/linuxbrew/.linuxbrew/bin/brew\n'
    exit 0
fi
case "$cmd" in
    pkill\ -TERM*) exit "${FAKE_WSL_CLOSE_RC:-0}" ;;
esac
prefix='export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_COLOR=1; brew '
case "$cmd" in
    "$prefix"*)
        brew_cmd=${cmd#"$prefix"}
        brew_cmd=${brew_cmd%' < /dev/null'}
        ;;
    *)
        printf 'fake wsl: unhandled command: %s\n' "$cmd" >&2
        exit 1
        ;;
esac
brew_cmd=${brew_cmd//\'/}
set -- $brew_cmd
sub=${1:-}
[ $# -gt 0 ] && shift
state=${FAKE_WSL_STATE:-}
filter_removed() {
    local data=$1 line n
    [ -n "$state" ] && [ -f "$state/removed" ] || {
        [ -n "$data" ] && printf '%s\n' "$data"
        return 0
    }
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        n=${line%% *}
        if ! grep -Fxq "$n" "$state/removed" 2>/dev/null; then
            printf '%s\n' "$line"
        fi
    done <<< "$data"
}
case "$sub" in
    --version)
        printf '%s\n' "${FAKE_BREW_VERSION:-Homebrew 4.2.21}"
        exit "${FAKE_BREW_VERSION_RC:-0}"
        ;;
    info)
        if [ -n "${FAKE_BREW_INFO_JSON:-}" ]; then
            printf '%s\n' "$FAKE_BREW_INFO_JSON"
            exit 0
        fi
        exit "${FAKE_BREW_INFO_RC:-1}"
        ;;
    outdated)
        cask=0; id=""
        for a in "$@"; do
            case "$a" in --cask) cask=1 ;; -*) ;; *) id=$a ;; esac
        done
        data=${FAKE_BREW_OUTDATED:-}
        if [ "$cask" -eq 1 ] && [ -n "${FAKE_BREW_CASK_OUTDATED:-}" ]; then
            data=$FAKE_BREW_CASK_OUTDATED
        fi
        if [ -n "$id" ]; then
            data=$(printf '%s\n' "$data" | awk -v id="$id" '$1 == id')
        fi
        [ -n "$data" ] && printf '%s\n' "$data"
        exit "${FAKE_BREW_OUTDATED_RC:-0}"
        ;;
    list)
        cask=0; id=""
        for a in "$@"; do
            case "$a" in --cask) cask=1 ;; -*) ;; *) id=$a ;; esac
        done
        if [ "$cask" -eq 1 ]; then
            data=${FAKE_BREW_CASK_LIST:-}; rc=${FAKE_BREW_CASK_RC:-0}
        else
            data=${FAKE_BREW_LIST:-}; rc=${FAKE_BREW_LIST_RC:-0}
        fi
        [ "$rc" -eq 0 ] || exit "$rc"
        data=$(filter_removed "$data")
        if [ -n "$id" ]; then
            found=0
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                n=${line%% *}
                if [ "$n" = "$id" ]; then printf '%s\n' "$line"; found=1; fi
            done <<< "$data"
            [ "$found" -eq 1 ] || exit 1
        else
            [ -n "$data" ] && printf '%s\n' "$data"
        fi
        exit 0
        ;;
    install|upgrade|uninstall|reinstall|update)
        cask=0; id=""
        for a in "$@"; do
            case "$a" in --cask) cask=1 ;; -*) ;; *) id=$a ;; esac
        done
        if [ "$sub" = "update" ]; then
            if [ "${FAKE_BREW_UPDATE_RC:-0}" -ne 0 ]; then
                printf 'Error: update failed\n' >&2
                exit "$FAKE_BREW_UPDATE_RC"
            fi
            printf 'Updated Homebrew from 12345678 to 23456789.\n'
            exit 0
        fi
        for bad in ${FAKE_BREW_CASK_ONLY:-}; do
            if [ "$bad" = "$id" ] && [ "$cask" -eq 0 ]; then
                printf 'Error: No available formula with the name "%s". Found a cask named "%s" instead.\n' "$id" "$id" >&2
                exit 1
            fi
        done
        case "$sub" in
            install)   fail_ids=${FAKE_BREW_INSTALL_FAIL:-} ;;
            upgrade)   fail_ids=${FAKE_BREW_UPGRADE_FAIL:-} ;;
            uninstall) fail_ids=${FAKE_BREW_UNINSTALL_FAIL:-} ;;
            reinstall) fail_ids=${FAKE_BREW_REINSTALL_FAIL:-} ;;
        esac
        for bad in $fail_ids; do
            if [ "$bad" = "$id" ]; then
                if [ "$sub" = "reinstall" ] && [ "${FAKE_BREW_REINSTALL_REMOVE:-0}" = "1" ] && [ -n "$state" ]; then
                    printf '%s\n' "$id" >> "$state/removed"
                fi
                printf '%s\n' "${FAKE_BREW_FAIL_MESSAGE:-Error: $sub failed}" >&2
                exit "${FAKE_BREW_FAIL_RC:-1}"
            fi
        done
        [ -n "${FAKE_BREW_OP_OUT:-}" ] && printf '%s\n' "$FAKE_BREW_OP_OUT"
        printf '==> %s %s\n' "$sub" "$id"
        exit 0
        ;;
    *)
        printf 'fake wsl: unhandled brew command: %s\n' "$brew_cmd" >&2
        exit 1
        ;;
esac
'@ | Set-Content -Path $fakeWsl -Encoding UTF8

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

function Clear-FakeEnvironment {
    foreach ($key in $script:ActiveEnvKeys) {
        Remove-Item -Path "Env:$key" -ErrorAction SilentlyContinue
    }
    $script:ActiveEnvKeys = @()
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
        [switch]$NoFakeWsl,
        [int]$WaitMilliseconds = 60000
    )
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    $oldPath = $env:PATH
    $callsPath = ''
    if ($Environment.ContainsKey('FAKE_WSL_CALLS')) { $callsPath = "$($Environment['FAKE_WSL_CALLS'])" }
    try {
        Clear-FakeEnvironment
        foreach ($key in $Environment.Keys) {
            Set-Item -Path "Env:$key" -Value ("$($Environment[$key])")
            $script:ActiveEnvKeys += $key
        }
        if ($NoFakeWsl) {
            $env:PATH = $script:EmptyBin
        } else {
            $env:PATH = $script:FakeBin + [System.IO.Path]::PathSeparator + $oldPath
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
        $calls = @(Split-TestLines (Read-TestText $callsPath))
        return @{
            Code = $code; TimedOut = $timedOut; ElapsedMilliseconds = $watch.ElapsedMilliseconds
            Stdout = $stdout; Stderr = $stderr; Calls = $calls
            StdoutText = ($stdout -join "`n"); StderrText = ($stderr -join "`n")
            CallsText = ($calls -join "`n")
        }
    } finally {
        $env:PATH = $oldPath
        Clear-FakeEnvironment
        Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

function New-Case {
    param([string]$Name)
    $dir = Join-Path $script:Work ($Name + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $logs = Join-Path $dir 'logs'
    $cache = Join-Path $dir 'cache'
    $state = Join-Path $dir 'state'
    $null = New-Item -ItemType Directory -Path $logs -Force
    $null = New-Item -ItemType Directory -Path $cache -Force
    $null = New-Item -ItemType Directory -Path $state -Force
    $calls = Join-Path $dir 'calls.log'
    [System.IO.File]::WriteAllText($calls, '')
    return @{ Dir = $dir; Logs = $logs; Cache = $cache; State = $state; Calls = $calls }
}

function Get-BaseEnvironment {
    param($Case, [hashtable]$Environment)
    $result = @{ FAKE_WSL_CALLS = $Case.Calls; FAKE_WSL_STATE = $Case.State }
    foreach ($key in $Environment.Keys) { $result[$key] = $Environment[$key] }
    return $result
}

function Invoke-CollectorCase {
    param($Case, [hashtable]$Environment = @{}, [switch]$NoFakeWsl, [switch]$UseCache, [int]$TimeoutSeconds = 10)
    $arguments = @('-CacheDir', $Case.Cache, '-LogDir', $Case.Logs, '-TimeoutSeconds', "$TimeoutSeconds")
    if (-not $UseCache) { $arguments += '-NoCache' }
    return Invoke-Tool -ScriptPath $collector -Arguments $arguments `
        -Environment (Get-BaseEnvironment $Case $Environment) -NoFakeWsl:$NoFakeWsl
}

function Invoke-RunnerCase {
    param(
        $Case,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        [switch]$NoFakeWsl,
        [int]$TimeoutSeconds = 10
    )
    $allArguments = @('-LogDir', $Case.Logs, '-TimeoutSeconds', "$TimeoutSeconds") + $Arguments
    return Invoke-Tool -ScriptPath $runner -Arguments $allArguments `
        -Environment (Get-BaseEnvironment $Case $Environment) -NoFakeWsl:$NoFakeWsl
}

function Invoke-WrapperCase {
    param(
        $Case,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        [int]$TimeoutSeconds = 30
    )
    # These cases cover the winget and brew providers only: point the wrapper
    # at a choco collector that was never staged, which it skips.  The choco
    # provider has its own suite (tests/test-pkgmgr-win-choco.ps1).
    $allArguments = @(
        '-NoCache', '-CacheDir', $Case.Cache, '-LogDir', $Case.Logs,
        '-TimeoutSeconds', "$TimeoutSeconds", '-ProviderTimeoutSeconds', '10',
        '-ChocoCollectorPath', (Join-Path $Case.Dir 'choco-not-staged.ps1')
    ) + $Arguments
    return Invoke-Tool -ScriptPath $wrapper -Arguments $allArguments `
        -Environment (Get-BaseEnvironment $Case $Environment)
}

if ($script:IsPosix) {
    & chmod +x $fakeWsl

    Write-Host '== collector runtime fixtures =='
    $case = New-Case 'collector-no-wsl'
    $r = Invoke-CollectorCase -Case $case -NoFakeWsl
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0) 'collector without wsl.exe exits 0'
    Assert-That ($r.Stdout.Count -eq 1 -and $r.Stdout[0].TrimStart().StartsWith('[')) 'collector without wsl.exe emits one single-line JSON array'
    Assert-That ($rows.Count -eq 1) 'collector without wsl.exe emits exactly one state-only row'
    Assert-That ($rows[0].manager -eq 'brew' -and $rows[0].id -eq '') 'state-only row has manager=brew and empty id'
    Assert-That ($rows[0].manager_available -eq $false -and $rows[0].pm_available -eq $false) 'state-only row reports manager/pm unavailable'
    Assert-That ("$($rows[0].error)".Length -gt 0 -and "$($rows[0].error)".Length -le 510) 'state-only error is present and bounded'
    Assert-That ($rows[0].manager_error -eq $rows[0].error) 'manager_error mirrors the standalone brew error'
    Assert-That ((Test-RowSchema $rows)) 'state-only row carries all 14 fields in contract order'
    Assert-That ($r.StderrText.Length -eq 0) 'collector diagnostics stay off stderr'
    Assert-That (@(Get-ChildItem $case.Logs -Filter 'brew-collector-*.log').Count -eq 1) 'collector creates one unique log file'

    $case = New-Case 'collector-probe-failure'
    $r = Invoke-CollectorCase -Case $case -Environment @{ FAKE_WSL_PROBE_RC = '1' }
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 1 -and $rows[0].manager_available -eq $false) 'WSL probe failure returns one unavailable state row'
    Assert-That ("$($rows[0].manager_error)" -match 'WSL distro not usable') 'WSL probe failure carries a bounded explanation'
    Assert-That ($r.Calls.Count -eq 1) 'WSL probe failure stops before brew calls'

    $case = New-Case 'collector-no-brew'
    $r = Invoke-CollectorCase -Case $case -Environment @{ FAKE_WSL_NO_BREW = '1' }
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($rows.Count -eq 1 -and $rows[0].manager_available -eq $false) 'missing brew inside WSL returns an unavailable state row'
    Assert-That ("$($rows[0].manager_error)" -match 'brew not found') 'missing brew error names brew'
    Assert-That ($r.Calls.Count -eq 2) 'missing brew stops after the path probe'

    $case = New-Case 'collector-full-scan'
    $fullEnvironment = @{
        FAKE_BREW_LIST = "wget 1.21.4`nvim 9.1`npython@3.12 3.12.3 3.12.2"
        FAKE_BREW_CASK_LIST = "firefox 126.0`ngoogle-chrome 125.0.1"
        FAKE_BREW_OUTDATED = "wget (1.21.4 -> 1.21.5)`nfirefox (126.0 -> 126.0.1)"
        FAKE_BREW_INFO_JSON = '{"formulae":[{"name":"wget","tap":"homebrew/core"},{"name":"python@3.12","tap":"homebrew/core"}]}'
    }
    $r = Invoke-CollectorCase -Case $case -Environment $fullEnvironment
    $rows = @(Get-JsonRows $r.Stdout)
    $wget = Get-RowById $rows 'wget'
    $vim = Get-RowById $rows 'vim'
    $python = Get-RowById $rows 'python@3.12'
    $firefox = Get-RowById $rows 'firefox'
    $chrome = Get-RowById $rows 'google-chrome'
    Assert-That ($r.Code -eq 0 -and $r.Stdout.Count -eq 1) 'full collector scan exits 0 with single-line output'
    Assert-That ($rows.Count -eq 5) 'full scan returns 3 formulae + 2 casks and no redundant state row'
    Assert-That (Test-RowSchema $rows) 'every full-scan row carries all 14 fields in order'
    Assert-That ($wget.source -eq 'homebrew/core') 'formula tap origin collected when cheap info succeeds'
    Assert-That ($vim.source -eq 'homebrew') 'formula without tap data falls back to homebrew source'
    Assert-That ($python.version -eq '3.12.3') 'multiple installed versions use the first version'
    Assert-That ($firefox.source -eq 'cask' -and $chrome.source -eq 'cask') 'casks use source=cask'
    Assert-That ($wget.is_upgradable -eq $true -and $wget.available_version -eq '1.21.5') 'formula pending upgrade collected'
    Assert-That ($firefox.is_upgradable -eq $true -and $firefox.available_version -eq '126.0.1') 'cask pending upgrade collected'
    Assert-That ($chrome.is_upgradable -eq $false -and "$($chrome.available_version)" -eq '') 'non-upgradable row has empty available_version'
    Assert-That ($wget.manager_version -eq 'Homebrew 4.2.21' -and $wget.pm_version -eq 'Homebrew 4.2.21') 'brew version populates manager_version and legacy pm_version'
    Assert-That (@($rows | Where-Object { -not $_.manager_available -or $_.scope -ne 'user' }).Count -eq 0) 'all package rows carry manager_available=true and per-user WSL scope'
    Assert-That (@($rows | Where-Object { $_.manager -ne 'brew' -or $_.manager_error -ne '' }).Count -eq 0) 'all package rows keep clean brew manager state'

    $case = New-Case 'collector-tap-fallback'
    $r = Invoke-CollectorCase -Case $case -Environment @{ FAKE_BREW_LIST = 'wget 1.21.4' }
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($rows.Count -eq 1 -and $rows[0].source -eq 'homebrew') 'optional tap failure degrades to source=homebrew'
    Assert-That ($rows[0].manager_available -eq $true -and "$($rows[0].manager_error)" -eq '') 'optional tap failure does not break manager state'

    $case = New-Case 'collector-zero-packages'
    $r = Invoke-CollectorCase -Case $case
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($rows.Count -eq 1 -and "$($rows[0].id)" -eq '') 'usable brew with zero packages emits one state-only row'
    Assert-That ($rows[0].manager_available -eq $true) 'zero-package state row keeps manager_available=true'

    $case = New-Case 'collector-malformed'
    $r = Invoke-CollectorCase -Case $case -Environment @{
        FAKE_BREW_LIST = "wget 1.21.4`none line`ngarbage no-digits`n-y 1.0`n../../tmp/x 1.0"
        FAKE_BREW_CASK_LIST = 'firefox 126.0'
        FAKE_BREW_OUTDATED = 'malformed'
    }
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 2) 'malformed brew output never breaks inventory'
    Assert-That (@($rows | Where-Object { $_.id -notin @('wget', 'firefox') }).Count -eq 0) 'malformed output emits no garbage or traversal ids'

    $case = New-Case 'collector-partial-scan-failure'
    $r = Invoke-CollectorCase -Case $case -Environment @{
        FAKE_BREW_LIST_RC = '1'; FAKE_BREW_CASK_LIST = 'firefox 126.0'
    }
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($rows.Count -eq 1 -and $rows[0].id -eq 'firefox') 'partial scan failure still returns cask package rows'
    Assert-That ($rows[0].manager_available -eq $true -and "$($rows[0].manager_error)" -match 'brew list --versions failed') 'package row carries the scan error without a redundant state row'

    $case = New-Case 'collector-timeout'
    $r = Invoke-CollectorCase -Case $case -TimeoutSeconds 5 -Environment @{
        FAKE_WSL_SLEEP_MATCH = '*'; FAKE_WSL_SLEEP = '300'
    }
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $r.ElapsedMilliseconds -lt 20000) 'collector timeout is bounded and inventory still exits 0'
    Assert-That ($rows.Count -eq 1 -and $rows[0].manager_available -eq $false) 'collector timeout emits an unavailable state row'
    Assert-That ("$($rows[0].manager_error)" -match 'timed out') 'collector timeout error is explicit'

    $case = New-Case 'collector-cache'
    $first = Invoke-CollectorCase -Case $case -UseCache -Environment @{ FAKE_BREW_LIST = 'wget 1.21.4' }
    $firstCalls = $first.Calls.Count
    $second = Invoke-CollectorCase -Case $case -UseCache -Environment @{ FAKE_BREW_LIST = 'vim 9.1' }
    $third = Invoke-CollectorCase -Case $case -Environment @{ FAKE_BREW_LIST = 'vim 9.1' }
    Assert-That ($second.StdoutText -eq $first.StdoutText -and $second.Calls.Count -eq $firstCalls) 'fresh cache hit returns identical rows without new WSL calls'
    Assert-That ($third.StdoutText -match 'vim' -and $third.Calls.Count -gt $second.Calls.Count) '-NoCache forces a fresh brew scan'

    function Assert-RunMarker {
        param($Result, [int]$Code, [string]$Marker, [string]$Name)
        Assert-That ($Result.Code -eq $Code -and (Test-MarkerOnBoth $Result $Marker)) $Name
    }

    Write-Host '== runner validation and runtime fixtures =='
    $case = New-Case 'runner-no-wsl'
    $r = Invoke-RunnerCase -Case $case -NoFakeWsl -Arguments @('-Mode', 'Install', '-PackageId', 'wget')
    Assert-RunMarker $r 2 'BREW-UNAVAILABLE:' 'runner without wsl.exe exits 2 with BREW-UNAVAILABLE on both streams'
    Assert-That ($r.Calls.Count -eq 0) 'runner without wsl.exe makes no fake WSL calls'

    $case = New-Case 'runner-invalid-mode'
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Destroy', '-PackageId', 'wget')
    Assert-That ($r.Code -ne 0) 'runner rejects an invalid Mode through parameter binding'

    $case = New-Case 'runner-missing-id'
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Install')
    Assert-RunMarker $r 1 'FAILURE exit=1:' 'runner missing required PackageId fails on both streams'
    Assert-That ($r.Calls.Count -eq 0) 'runner missing PackageId makes no WSL calls'

    $case = New-Case 'runner-invalid-package-ids'
    foreach ($id in @(
        '-y', '--purge', '~root', '../../tmp/x', '/tmp/x', './x', '..\tmp\x',
        '@../..', '@scope/../x', '@scope/.', '@scope/..', '@scope/pkg/extra',
        'foo/bar', 'foo\bar'
    )) {
        [System.IO.File]::WriteAllText($case.Calls, '')
        $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Install', '-PackageId', $id)
        Assert-That ($r.Code -eq 2 -and (Test-MarkerOnBoth $r 'FAILURE exit=2:') -and $r.Calls.Count -eq 0) "runner rejects package id '$id' before any WSL call"
    }

    $case = New-Case 'runner-valid-package-ids'
    foreach ($id in @('@scope/pkg', 'name+test', 'name:test', 'name~test')) {
        [System.IO.File]::WriteAllText($case.Calls, '')
        $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Install', '-PackageId', $id)
        Assert-RunMarker $r 0 'SUCCESS:' "runner accepts valid package id '$id'"
        Assert-That ($r.CallsText.Contains("install '$id'")) "valid package id '$id' remains single-quoted in the WSL command"
    }

    $case = New-Case 'runner-invalid-process-names'
    foreach ($name in @(
        '-y', '--purge', '~root', '.hidden', '.', '..', 'name+test', 'name:test',
        'name~test', 'name@test', '@scope/pkg', '../x', '..\tmp\x', 'white space'
    )) {
        [System.IO.File]::WriteAllText($case.Calls, '')
        $r = Invoke-RunnerCase -Case $case -Arguments @(
            '-Mode', 'Install', '-PackageId', 'wget', '-CloseProcesses', $name,
            '-CloseGracePeriodSeconds', '0'
        )
        Assert-That ($r.Code -eq 2 -and (Test-MarkerOnBoth $r 'FAILURE exit=2:') -and $r.Calls.Count -eq 0) "runner rejects process name '$name' before any WSL call"
    }

    $case = New-Case 'runner-valid-process-names'
    $r = Invoke-RunnerCase -Case $case -Arguments @(
        '-Mode', 'Install', '-PackageId', 'wget',
        '-CloseProcesses', 'name-test,name_test,name.test', '-CloseGracePeriodSeconds', '0'
    )
    Assert-RunMarker $r 0 'SUCCESS:' 'runner accepts valid narrow process names'
    Assert-That (@($r.Calls | Where-Object { $_ -like 'CMD=pkill -TERM*' }).Count -eq 3) 'runner emits one bounded WSL close command per valid process'
    Assert-That ($r.CallsText.Contains("pkill -TERM -x -- 'name-test'") -and $r.CallsText.Contains("pgrep -x -- 'name_test'") -and $r.CallsText.Contains("pkill -KILL -x -- 'name.test'")) 'WSL process closing uses exact pkill/pgrep matching and quoting'

    $case = New-Case 'runner-close-failure'
    $r = Invoke-RunnerCase -Case $case -Environment @{ FAKE_WSL_CLOSE_RC = '1' } -Arguments @(
        '-Mode', 'Install', '-PackageId', 'wget', '-CloseProcesses', 'name-test',
        '-CloseGracePeriodSeconds', '0'
    )
    Assert-RunMarker $r 1 'FAILURE exit=1:' 'runner reports a failed WSL process close on both streams'
    Assert-That (-not $r.CallsText.Contains('brew install')) 'failed process close stops before install'

    $case = New-Case 'runner-install'
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Install', '-PackageId', 'wget')
    Assert-RunMarker $r 0 'SUCCESS:' 'runner Install happy path succeeds on both streams'
    Assert-That ($r.CallsText.Contains("brew install 'wget' < /dev/null") -and $r.CallsText.Contains('HOMEBREW_NO_AUTO_UPDATE=1')) 'runner Install is noninteractive and single-quoted'
    Assert-That (-not $r.CallsText.Contains('install --cask')) 'runner Install does not try cask fallback unnecessarily'

    $case = New-Case 'runner-install-idempotent'
    $r = Invoke-RunnerCase -Case $case -Environment @{ FAKE_BREW_LIST = 'wget 1.21.4' } -Arguments @('-Mode', 'Install', '-PackageId', 'wget')
    Assert-RunMarker $r 0 'ALREADY-INSTALLED:' 'runner Install is idempotent on both streams'
    Assert-That (-not $r.CallsText.Contains('brew install ')) 'idempotent Install never invokes brew install'

    $case = New-Case 'runner-install-cask-fallback'
    $r = Invoke-RunnerCase -Case $case -Environment @{ FAKE_BREW_CASK_ONLY = 'slack' } -Arguments @('-Mode', 'Install', '-PackageId', 'slack')
    Assert-RunMarker $r 0 'SUCCESS:' 'runner Install cask fallback succeeds'
    Assert-That ($r.CallsText.Contains("brew install 'slack'") -and $r.CallsText.Contains("brew install --cask 'slack'")) 'runner retries a formula-only failure as cask'

    $case = New-Case 'runner-upgrade'
    $r = Invoke-RunnerCase -Case $case -Environment @{
        FAKE_BREW_LIST = 'wget 1.21.4'; FAKE_BREW_OUTDATED = 'wget (1.21.4 -> 1.21.5)'
    } -Arguments @('-Mode', 'Upgrade', '-PackageId', 'wget')
    Assert-RunMarker $r 0 'SUCCESS:' 'runner Upgrade with a pending version succeeds'
    Assert-That ($r.CallsText.Contains("brew upgrade 'wget'")) 'runner Upgrade invokes brew upgrade'

    $case = New-Case 'runner-upgrade-absent'
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Upgrade', '-PackageId', 'wget')
    Assert-RunMarker $r 1 'FAILURE exit=1:' 'runner Upgrade of an absent package fails explicitly on both streams'
    Assert-That (-not $r.CallsText.Contains('brew upgrade ')) 'runner Upgrade of an absent package never invokes upgrade'

    $case = New-Case 'runner-upgrade-current'
    $r = Invoke-RunnerCase -Case $case -Environment @{ FAKE_BREW_LIST = 'wget 1.21.4' } -Arguments @('-Mode', 'Upgrade', '-PackageId', 'wget')
    Assert-RunMarker $r 0 'ALREADY-UP-TO-DATE:' 'runner Upgrade is idempotent when nothing is outdated'
    Assert-That (-not $r.CallsText.Contains('brew upgrade ')) 'up-to-date Upgrade never invokes brew upgrade'

    $case = New-Case 'runner-upgrade-all-current'
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'UpgradeAll')
    Assert-RunMarker $r 0 'ALREADY-UP-TO-DATE' 'runner UpgradeAll is idempotent when nothing is outdated'
    Assert-That (-not $r.CallsText.Contains('brew update') -and -not $r.CallsText.Contains('brew upgrade')) 'up-to-date UpgradeAll skips update and upgrade'

    $case = New-Case 'runner-upgrade-all'
    $r = Invoke-RunnerCase -Case $case -Environment @{
        FAKE_BREW_OUTDATED = 'wget (1.21.4 -> 1.21.5)'; FAKE_BREW_UPDATE_RC = '1'
    } -Arguments @('-Mode', 'UpgradeAll')
    Assert-RunMarker $r 0 'SUCCESS:' 'runner UpgradeAll treats brew update failure as non-fatal'
    Assert-That ($r.CallsText.Contains('brew update') -and $r.CallsText.Contains('brew upgrade --greedy')) 'runner UpgradeAll runs guarded update then upgrade --greedy'

    $case = New-Case 'runner-uninstall'
    $r = Invoke-RunnerCase -Case $case -Environment @{ FAKE_BREW_LIST = 'wget 1.21.4' } -Arguments @('-Mode', 'Uninstall', '-PackageId', 'wget')
    Assert-RunMarker $r 0 'SUCCESS:' 'runner Uninstall formula succeeds'
    Assert-That ($r.CallsText.Contains("brew uninstall 'wget'")) 'runner Uninstall invokes brew uninstall'

    $case = New-Case 'runner-uninstall-absent'
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Uninstall', '-PackageId', 'wget')
    Assert-RunMarker $r 0 'ALREADY-ABSENT:' 'runner Uninstall is idempotent for an absent package'
    Assert-That (-not $r.CallsText.Contains('brew uninstall')) 'absent Uninstall never invokes brew uninstall'

    $case = New-Case 'runner-uninstall-cask'
    $r = Invoke-RunnerCase -Case $case -Environment @{ FAKE_BREW_CASK_LIST = 'firefox 126.0' } -Arguments @('-Mode', 'Uninstall', '-PackageId', 'firefox')
    Assert-RunMarker $r 0 'SUCCESS:' 'runner Uninstall detects and removes an installed cask'
    Assert-That ($r.CallsText.Contains("brew uninstall --cask 'firefox'")) 'runner Uninstall uses --cask for casks'

    $case = New-Case 'runner-reinstall'
    $r = Invoke-RunnerCase -Case $case -Environment @{ FAKE_BREW_LIST = 'wget 1.21.4' } -Arguments @('-Mode', 'Reinstall', '-PackageId', 'wget')
    Assert-RunMarker $r 0 'SUCCESS:' 'runner Reinstall happy path succeeds'
    Assert-That ($r.CallsText.Contains("brew reinstall 'wget'")) 'runner Reinstall uses native brew reinstall'

    $case = New-Case 'runner-reinstall-absent'
    $r = Invoke-RunnerCase -Case $case -Arguments @('-Mode', 'Reinstall', '-PackageId', 'wget')
    Assert-RunMarker $r 0 'SUCCESS:' 'runner Reinstall of an absent package degrades to install'
    Assert-That ($r.CallsText.Contains("brew install 'wget'") -and -not $r.CallsText.Contains('brew reinstall')) 'absent Reinstall runs plain install without reinstall'

    $case = New-Case 'runner-reinstall-partial-installed'
    $r = Invoke-RunnerCase -Case $case -Environment @{
        FAKE_BREW_LIST = 'wget 1.0'; FAKE_BREW_REINSTALL_FAIL = 'wget'
    } -Arguments @('-Mode', 'Reinstall', '-PackageId', 'wget')
    Assert-That ($r.Code -eq 1 -and (Test-MarkerOnBoth $r 'partial reinstall failure') -and (Test-MarkerOnBoth $r 'remains installed')) 'failed Reinstall explicitly reports the still-installed partial state on both streams'

    $case = New-Case 'runner-reinstall-partial-removed'
    $r = Invoke-RunnerCase -Case $case -Environment @{
        FAKE_BREW_LIST = 'wget 1.0'; FAKE_BREW_REINSTALL_FAIL = 'wget'; FAKE_BREW_REINSTALL_REMOVE = '1'
    } -Arguments @('-Mode', 'Reinstall', '-PackageId', 'wget')
    Assert-That ($r.Code -eq 1 -and (Test-MarkerOnBoth $r 'partial reinstall failure') -and (Test-MarkerOnBoth $r 'NOT installed')) 'failed Reinstall explicitly reports a package left uninstalled on both streams'

    $case = New-Case 'runner-reboot'
    $r = Invoke-RunnerCase -Case $case -Environment @{ FAKE_BREW_OP_OUT = 'Please reboot to complete installation' } -Arguments @('-Mode', 'Install', '-PackageId', 'wget')
    $rebootExit = 3010 -band 255
    Assert-RunMarker $r $rebootExit 'REBOOT-REQUIRED:' 'runner reboot marker is emitted on both streams (POSIX exit is 3010 modulo 256)'

    $case = New-Case 'runner-reboot-chatter'
    $r = Invoke-RunnerCase -Case $case -Environment @{ FAKE_BREW_OP_OUT = 'release notes mention reboot' } -Arguments @('-Mode', 'Install', '-PackageId', 'wget')
    Assert-RunMarker $r 0 'SUCCESS:' 'mere reboot chatter does not trigger REBOOT-REQUIRED'
    Assert-That (-not (Test-MarkerOnBoth $r 'REBOOT-REQUIRED:')) 'reboot chatter leaves no reboot marker on either stream'

    $case = New-Case 'runner-timeout'
    $r = Invoke-RunnerCase -Case $case -TimeoutSeconds 5 -Environment @{
        FAKE_WSL_SLEEP_MATCH = '*brew install*'; FAKE_WSL_SLEEP = '300'
    } -Arguments @('-Mode', 'Install', '-PackageId', 'wget')
    Assert-That ($r.Code -eq 1 -and $r.ElapsedMilliseconds -lt 20000) 'runner hung brew call is killed within the bounded budget'
    Assert-RunMarker $r 1 'FAILURE exit=124:' 'runner timeout FAILURE marker reaches both streams'

    Write-Host '== combined wrapper runtime fixtures =='
    $fakeWinget = Join-Path $script:Work 'fake-winget-collector.ps1'
    @'
param([int]$TimeoutSeconds = 120, [string]$CacheDir = '', [switch]$NoCache)
[Console]::Out.WriteLine('[{"id":"7zip.7zip","name":"7-Zip","version":"24.08","available_version":"","is_upgradable":false,"source":"winget","manager":"winget","scope":"machine","pm_available":true,"pm_version":"1.30","error":""}]')
exit 0
'@ | Set-Content -Path $fakeWinget -Encoding UTF8

    $case = New-Case 'wrapper-success'
    $wrapperEnvironment = @{
        FAKE_BREW_LIST = "wget 1.21.4`nvim 9.1"
        FAKE_BREW_CASK_LIST = 'firefox 126.0'
        FAKE_BREW_OUTDATED = 'wget (1.21.4 -> 1.21.5)'
    }
    $r = Invoke-WrapperCase -Case $case -Environment $wrapperEnvironment
    $rows = @(Get-JsonRows $r.Stdout)
    $brewRows = @($rows | Where-Object { $_.manager -eq 'brew' })
    Assert-That ($r.Code -eq 0 -and $r.Stdout.Count -eq 1) 'wrapper success exits 0 with one single-line JSON array'
    Assert-That ($rows.Count -eq 4 -and $rows[0].manager -eq 'winget') 'wrapper emits winget state first, then three brew package rows'
    Assert-That (Test-RowSchema $rows) 'wrapper normalizes every row to the 14-field contract order'
    Assert-That ($rows[0].manager_available -eq $false -and "$($rows[0].manager_error)".Length -gt 0) 'wrapper preserves the real winget provider state'
    Assert-That ($brewRows.Count -eq 3 -and @($brewRows | Where-Object { -not $_.manager_available -or $_.manager_error -ne '' }).Count -eq 0) 'wrapper preserves clean brew package state without a redundant brew state row'
    Assert-That (@($brewRows | Where-Object { "$($_.id)" -eq '' }).Count -eq 0) 'wrapper adds no extra state row when brew package rows exist'
    Assert-That (@($rows | Where-Object { $_.pm_available -ne $_.manager_available -or $_.pm_version -ne $_.manager_version -or $_.error -ne $_.manager_error }).Count -eq 0) 'legacy pm fields mirror each row own provider without cross-contamination'
    Assert-That (@($brewRows | Where-Object { $_.manager_version -ne 'Homebrew 4.2.21' }).Count -eq 0) 'wrapper preserves brew manager_version on every brew row'

    $case = New-Case 'wrapper-winget-missing'
    $missingWinget = Join-Path $case.Dir 'missing-winget.ps1'
    $r = Invoke-WrapperCase -Case $case -Environment $wrapperEnvironment -Arguments @('-WingetCollectorPath', $missingWinget)
    $rows = @(Get-JsonRows $r.Stdout)
    $brewRows = @($rows | Where-Object { $_.manager -eq 'brew' })
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 4) 'winget collector failure still returns every brew row'
    Assert-That ($rows[0].manager -eq 'winget' -and $rows[0].manager_available -eq $false -and "$($rows[0].manager_error)" -match 'not found') 'failed winget provider gets one bounded state-only row first'
    Assert-That ($brewRows.Count -eq 3 -and @($brewRows | Where-Object { -not $_.manager_available }).Count -eq 0) 'winget failure does not turn into a brew failure'

    $case = New-Case 'wrapper-brew-missing'
    $missingBrew = Join-Path $case.Dir 'missing-brew.ps1'
    $r = Invoke-WrapperCase -Case $case -Arguments @(
        '-WingetCollectorPath', $fakeWinget, '-BrewCollectorPath', $missingBrew
    )
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 2) 'brew collector failure still returns the winget package row'
    Assert-That ($rows[0].id -eq '7zip.7zip' -and $rows[0].manager_available -eq $true -and $rows[0].manager_version -eq '1.30') 'wrapper adds manager state to the existing 11-field winget row from its own pm state'
    Assert-That ($rows[0].manager_error -eq '' -and $rows[0].pm_available -eq $true) 'brew failure does not contaminate the successful winget row'
    Assert-That ($rows[1].manager -eq 'brew' -and $rows[1].manager_available -eq $false -and "$($rows[1].manager_error)".Length -gt 0) 'failed brew provider gets exactly one explicit state-only row'
    Assert-That (Test-RowSchema $rows) 'partial-failure rows still share the exact 14-field schema'

    $case = New-Case 'wrapper-malformed-brew'
    $malformedBrew = Join-Path $case.Dir 'malformed-brew.ps1'
    @'
param([int]$TimeoutSeconds = 120, [string]$CacheDir = '', [switch]$NoCache)
[Console]::Out.WriteLine('not-json')
exit 0
'@ | Set-Content -Path $malformedBrew -Encoding UTF8
    $r = Invoke-WrapperCase -Case $case -Arguments @(
        '-WingetCollectorPath', $fakeWinget, '-BrewCollectorPath', $malformedBrew
    )
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 2 -and $rows[0].id -eq '7zip.7zip') 'malformed brew JSON does not suppress winget rows'
    Assert-That ($rows[1].manager -eq 'brew' -and $rows[1].manager_available -eq $false -and "$($rows[1].manager_error)" -match 'no JSON array|JSON parse') 'malformed brew output becomes a bounded brew-only error row'

    $case = New-Case 'wrapper-timeout'
    $sleepingBrew = Join-Path $case.Dir 'sleeping-brew.ps1'
    @'
param([int]$TimeoutSeconds = 120, [string]$CacheDir = '', [switch]$NoCache)
Start-Sleep -Seconds 120
'@ | Set-Content -Path $sleepingBrew -Encoding UTF8
    $r = Invoke-WrapperCase -Case $case -TimeoutSeconds 5 -Arguments @(
        '-WingetCollectorPath', $fakeWinget, '-BrewCollectorPath', $sleepingBrew
    )
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $r.ElapsedMilliseconds -lt 20000) 'wrapper collector timeout is bounded and inventory exits 0'
    Assert-That ($rows.Count -eq 2 -and $rows[0].id -eq '7zip.7zip') 'wrapper timeout still returns the other provider rows'
    Assert-That ($rows[1].manager -eq 'brew' -and "$($rows[1].manager_error)" -match 'timed out') 'wrapper timeout is explicit and confined to the brew provider'

    $case = New-Case 'wrapper-both-missing'
    $r = Invoke-WrapperCase -Case $case -Arguments @(
        '-WingetCollectorPath', (Join-Path $case.Dir 'no-winget.ps1'),
        '-BrewCollectorPath', (Join-Path $case.Dir 'no-brew.ps1')
    )
    $rows = @(Get-JsonRows $r.Stdout)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 2) 'wrapper returns valid inventory even when both providers fail'
    Assert-That ($rows[0].manager -eq 'winget' -and $rows[1].manager -eq 'brew') 'dual-failure output keeps primary-provider ordering'
    Assert-That (@($rows | Where-Object { $_.manager_available -or "$($_.id)" -ne '' }).Count -eq 0) 'dual-failure output contains only two state-only rows'
    Assert-That (Test-RowSchema $rows) 'dual-failure state rows carry all 14 fields'
} else {
    Write-Host '  (runtime fake-wsl fixtures skipped on this host)'
}

Write-Host "`n$script:Passes passed, $script:Failures failed"
Remove-Item -Recurse -Force $script:Work -ErrorAction SilentlyContinue
if ($script:Failures -gt 0) { exit 1 }
exit 0
