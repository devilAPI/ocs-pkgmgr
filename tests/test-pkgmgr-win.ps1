<#
.SYNOPSIS
  Fixture-based tests for the pkgmgr extension's Windows winget provider
  scripts (collector / runner).

  Run:  pwsh -NoProfile -File tests/test-pkgmgr-win.ps1
  Exits non-zero if any assertion fails. No winget required: the Convert-
  functions are extracted from the collector and fed fixture table output
  (no winget / upgrades / msstore warnings / per-user packages / reboot exit
  codes). Both new scripts are additionally parse-checked with the PowerShell
  AST parser and asserted at source level for the pkgmgr row schema.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$collector = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/winget-collector.ps1'
$runner = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/winget-runner.ps1'

$script:Failures = 0
function Assert-That {
    param([bool]$Condition, [string]$Name)
    if ($Condition) {
        Write-Host "  ok  - $Name"
    } else {
        Write-Host "FAIL  - $Name" -ForegroundColor Red
        $script:Failures++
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

function Assert-AstParses {
    param([string]$Path)
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    Assert-That (@($errors).Count -eq 0) "AST parse of $(Split-Path -Leaf $Path) yields zero errors"
    if (@($errors).Count -gt 0) {
        foreach ($e in $errors) { Write-Host "       $($e.Extent.StartLineNumber): $($e.Message)" -ForegroundColor Red }
    }
}

Write-Host "== AST parse check =="
if (-not (Test-Path $collector)) { throw "collector not found: $collector" }
if (-not (Test-Path $runner)) { throw "runner not found: $runner" }
Assert-AstParses -Path $collector
Assert-AstParses -Path $runner

Write-Host "== extracting parser functions =="
$parserSource = Get-FunctionSource -Path $collector -Names @('Find-TableHeader', 'Convert-WingetList', 'Convert-WingetUpgrade')
Invoke-Expression ($parserSource -join "`n")

Write-Host "== fixture: winget list with installed + msstore entries =="
function Pad-Cell([string]$Text, [int]$Start, [int[]]$Columns) {
    $next = ($Columns | Where-Object { $_ -gt $Start } | Select-Object -First 1)
    $width = if ($next) { $next - $Start } else { $Text.Length + 2 }
    $Text.PadRight($width - 2).Substring(0, $width - 2) + '  '
}
$listCols = @(0, 45, 78, 95)
$listHeader = (Pad-Cell 'Name' 0 $listCols) + (Pad-Cell 'Id' 45 $listCols) + (Pad-Cell 'Version' 78 $listCols) + 'Source'
$listFixture = @(
    $listHeader,
    ('-' * 110),
    ((Pad-Cell '7-Zip 24.08 (x64)' 0 $listCols) + (Pad-Cell '7zip.7zip' 45 $listCols) + (Pad-Cell '24.08' 78 $listCols) + 'winget'),
    ((Pad-Cell 'Microsoft Edge' 0 $listCols) + (Pad-Cell 'Microsoft.Edge' 45 $listCols) + (Pad-Cell '129.0.2792.65' 78 $listCols) + 'msstore'),
    ((Pad-Cell 'Windows Terminal' 0 $listCols) + (Pad-Cell 'Microsoft.WindowsTerminal' 45 $listCols) + (Pad-Cell '1.21.3231.0' 78 $listCols) + 'msstore')
)
$installed = Convert-WingetList -Lines $listFixture
Assert-That ($installed.Count -eq 3) 'list fixture parses 3 packages'
Assert-That ($installed[0].id -eq '7zip.7zip') 'list fixture id column'
Assert-That ($installed[0].version -eq '24.08') 'list fixture version column'
Assert-That ($installed[1].scope -eq 'msstore') 'list fixture msstore / per-user scope column'
Assert-That ($installed[2].name -eq 'Windows Terminal') 'list fixture name column'

Write-Host "== fixture: winget upgrade table =="
$upCols = @(0, 40, 74, 92, 112)
$upHeader = (Pad-Cell 'Name' 0 $upCols) + (Pad-Cell 'Id' 40 $upCols) + (Pad-Cell 'Version' 74 $upCols) + (Pad-Cell 'Available' 92 $upCols) + 'Source'
$upgradeFixture = @(
    $upHeader,
    ('-' * 120),
    ((Pad-Cell 'Microsoft Edge' 0 $upCols) + (Pad-Cell 'Microsoft.Edge' 40 $upCols) + (Pad-Cell '129.0.2792' 74 $upCols) + (Pad-Cell '130.0.2849.68' 92 $upCols) + 'msstore'),
    ((Pad-Cell 'PDF24 Creator' 0 $upCols) + (Pad-Cell 'PDF24.PDF24Creator' 40 $upCols) + (Pad-Cell '11.15.1' 74 $upCols) + (Pad-Cell '11.20.0' 92 $upCols) + 'winget')
)
$upgrades = Convert-WingetUpgrade -Lines $upgradeFixture
Assert-That ($upgrades.Count -eq 2) 'upgrade fixture parses 2 upgrades'
Assert-That ($upgrades[0].available_version -eq '130.0.2849.68') 'available version column'
Assert-That ($upgrades[1].installed_version -eq '11.15.1') 'installed version column'
Assert-That ($upgrades[1].id -eq 'PDF24.PDF24Creator') 'upgrade id column'


Write-Host "== fixture: warning lines before the table (SYSTEM context) =="
$warnList = @(
    'Failed when searching source; results will not be included: OpenUEM'
) + $listFixture
$warnInstalled = Convert-WingetList -Lines $warnList
Assert-That ($warnInstalled.Count -eq 3) 'list with warning prefix parses 3 packages'
Assert-That ($warnInstalled[0].id -eq '7zip.7zip') 'warning-prefix id column intact'
$warnUp = @('winget: A source could not be found...') + $upgradeFixture
$warnUpgrades = Convert-WingetUpgrade -Lines $warnUp
Assert-That ($warnUpgrades.Count -eq 2) 'upgrade with warning prefix parses 2 upgrades'
Assert-That ($warnUpgrades[1].available_version -eq '11.20.0') 'warning-prefix upgrade columns intact'

Write-Host "== fixture: empty upgrade output (already up to date) =="
$emptyUpgrade = @('No available upgrade found.')
Assert-That ((Convert-WingetUpgrade -Lines $emptyUpgrade).Count -eq 0) 'empty upgrade output yields no rows'

Write-Host "== fixture: malformed table is tolerated =="
Assert-That ((Convert-WingetList -Lines @('one line')).Count -eq 0) 'short input yields no rows, no throw'

Write-Host "== collector source: pkgmgr row schema =="
$collectorSource = Get-Content $collector -Raw
Assert-That ($collectorSource -match 'pm_available') 'collector source contains pm_available'
Assert-That ($collectorSource -match 'pm_version') 'collector source contains pm_version'
Assert-That ($collectorSource -match '"manager"') 'collector source contains "manager"'
Assert-That ($collectorSource -match '"source"') 'collector source contains "source"'
Assert-That ($collectorSource -notmatch 'winget_available') 'collector no longer emits winget_available keys'
Assert-That ($collectorSource -notmatch 'winget_version') 'collector no longer emits winget_version keys'
Assert-That ($collectorSource -match [regex]::Escape('OCSInventory\pkgmgr')) 'collector references the pkgmgr cache dir'
Assert-That ($collectorSource -match 'ConvertTo-Json -InputObject') 'collector serializes with -InputObject (a 1-row array stays an array)'
Assert-That ($collectorSource -match [regex]::Escape('winget table header not recognized')) 'collector sets a visible error when the table header is not recognized'
Assert-That ($collectorSource -match '65535') 'collector treats winget upgrade exit 65535 as no-upgrades (not an error)'

Write-Host "== collector without winget: inventory never breaks =="
# run the collector with the same interpreter running this test
$pwshExe = (Get-Process -Id $PID).Path
if (-not $pwshExe) { $pwshExe = 'pwsh' }
$out = & $pwshExe -NoProfile -File $collector -NoCache 2>$null
$exit = $LASTEXITCODE
Assert-That ($exit -eq 0) "collector exits 0 without winget (was $exit)"
Assert-That ($null -ne $out) 'collector produced output'
$payload = $out | Where-Object { $_ -match '^\s*[\[{]' } | Select-Object -First 1
if ($payload) {
    # a 1-row scan must still be a JSON ARRAY (ConvertTo-Json -InputObject
    # @($rows): the pipeline operator would unroll it into a bare object)
    Assert-That ($payload -match '^\s*\[') 'single-row scan still emits a JSON array'
    $parsed = $payload | ConvertFrom-Json
    $json = if ($parsed -is [array]) { $parsed[0] } else { $parsed }
    Assert-That ($json.pm_available -eq $false) 'payload reports pm_available=false'
    Assert-That ($json.id -eq '') 'payload is the state-only row'
    Assert-That ($json.manager -eq 'winget') 'payload reports manager=winget'
    Assert-That ($json.source -eq 'winget') 'payload reports source=winget'
    Assert-That ("$($json.error)" -ne '') 'payload carries the winget-unavailable error'
} else {
    Assert-That $false 'collector produced a JSON payload'
}

Write-Host "== runner: parameter validation =="
$runnerSource = Get-Content $runner -Raw
Assert-That ($runnerSource -match "\[ValidateSet\('Install', 'Upgrade', 'UpgradeAll', 'Uninstall', 'Reinstall'\)\]") 'runner validates Mode (Install/Upgrade/UpgradeAll/Uninstall/Reinstall)'
Assert-That ($runnerSource -match 'CloseMainWindow') 'runner closes processes gracefully first'
Assert-That ($runnerSource -match 'Stop-Process') 'runner force-stops stubborn processes'
Assert-That ($runnerSource -match 'ALREADY-INSTALLED') 'runner is idempotent on Install'
Assert-That ($runnerSource -match 'ALREADY-ABSENT') 'runner is idempotent on Uninstall'
Assert-That (($runnerSource -match [regex]::Escape("'--scope'")) -and ($runnerSource -match [regex]::Escape("'machine'"))) 'runner prefers machine scope'
Assert-That ($runnerSource -match '--accept-package-agreements') 'runner accepts agreements'
Assert-That ($runnerSource -match '\[ValidateRange\(1, 3650\)\]') 'runner validates LogRetentionDays (1..3650)'
Assert-That ($runnerSource -match '\[ValidateRange\(0, 3600\)\]') 'runner validates CloseGracePeriodSeconds (0..3600)'
Assert-That ($runnerSource -match '\[ValidateRange\(30, 86400\)\]') 'runner validates the server-controlled TimeoutSeconds (30..86400)'
Assert-That ($runnerSource -match [regex]::Escape('^[A-Za-z0-9_. -]+$')) 'runner rejects wildcard/unsafe process names in Stop-ListedProcesses'
Assert-That ($runnerSource -match 'Test-WingetIdInstalled') 'runner parses the winget list table for the installed pre-check (no line counting)'
Assert-That ($runnerSource -match [regex]::Escape('OCSInventory\pkgmgr\logs')) 'runner logs to the pkgmgr log dir'
Assert-That ($runnerSource -match [regex]::Escape('winget-action-')) 'runner keeps the winget-action-*.log prefix'

Write-Host "== runner: exit code semantics / reboot table =="
Assert-That ($runnerSource -match '3010') 'runner maps reboot-required exit 3010'
Assert-That ($runnerSource -match '0x80190010') 'runner treats 0x80190010 as reboot-required'
Assert-That ($runnerSource -match '-1978335189') 'runner treats -1978335189 as reboot-required'
Assert-That ($runnerSource -match '65535') 'runner treats UpgradeAll 65535 as already up to date'
$exitMapOk = ($runnerSource -match 'exit 2' -and $runnerSource -match 'exit 3010' -and $runnerSource -match 'exit 1' -and $runnerSource -match 'exit 0')
Assert-That $exitMapOk 'runner has 0 / 3010 / 1 / 2 exit codes'

Write-Host "== runner source: Uninstall / Reinstall =="
# the shared uninstall invocation: --id, --silent, agreements, interactivity
# off - and NO --scope (winget matches the recorded installation)
$uninstallBlockOk = ($runnerSource -match [regex]::Escape("'uninstall',")) `
    -and ($runnerSource -match [regex]::Escape("'--accept-source-agreements',")) `
    -and ($runnerSource -match [regex]::Escape('$uninstallArgs'))
Assert-That $uninstallBlockOk 'runner builds a shared winget uninstall argument list'
$uninstallBranch = [regex]::Match($runnerSource, "(?s)'Uninstall' \{.*?\n    \}")
Assert-That ($uninstallBranch.Success -and $uninstallBranch.Value -match 'Invoke-WingetCommand -WingetArgs \$uninstallArgs') 'Uninstall branch runs the shared uninstall args through the timeout wrapper'
Assert-That ($uninstallBranch.Value -notmatch '--scope') 'Uninstall does NOT force --scope (per-user stays per-user)'
Assert-That ($runnerSource -match [regex]::Escape('not installed - nothing to remove')) 'Uninstall pre-check logs the idempotent skip'
# Reinstall: uninstall first, then the same install flags as the Install path
$reinstallBranch = [regex]::Match($runnerSource, "(?s)'Reinstall' \{.*?\n    \}")
Assert-That $reinstallBranch.Success 'runner has a Reinstall branch'
$reinstallUninstallIdx = $reinstallBranch.Value.IndexOf('Invoke-WingetCommand -WingetArgs $uninstallArgs')
$reinstallInstallIdx = $reinstallBranch.Value.IndexOf("(@('install', '--id',")
Assert-That ($reinstallBranch.Success -and $reinstallBranch.Value -match '\$packageInstalled') 'Reinstall guards the uninstall step on the installed pre-check'
Assert-That (($reinstallUninstallIdx -ge 0) -and ($reinstallInstallIdx -ge 0) -and ($reinstallUninstallIdx -lt $reinstallInstallIdx)) 'Reinstall uninstalls first, then installs'
Assert-That ($reinstallBranch.Success -and $reinstallBranch.Value -match [regex]::Escape("'--scope', 'machine'")) 'Reinstall install step prefers machine scope like Install'
Assert-That ($reinstallBranch.Success -and $reinstallBranch.Value -match [regex]::Escape("'--exact'")) 'Reinstall install step uses --exact like Install'
Assert-That ($runnerSource -match [regex]::Escape('not installed - reinstall runs as a plain install')) 'Reinstall of a not-installed package degrades to a plain install'

Write-Host "== runner: invalid -Mode is rejected =="
# parameter binding fails before the script body runs (bad input rejection)
$pwshForReject = if ($pwshExe) { $pwshExe } else { 'pwsh' }
& $pwshForReject -NoProfile -File $runner -Mode Destroy -PackageId x *>$null
Assert-That ($LASTEXITCODE -ne 0) "runner rejects an invalid -Mode (exit $LASTEXITCODE)"

Write-Host "== runner: runtime fixture with a fake winget (POSIX hosts only) =="
# On POSIX hosts pwsh can execute a scripted fake winget.exe, giving the same
# kind of hermetic coverage the Linux/macOS suites have. On Windows these
# checks are skipped; the source-level assertions above cover the contract.
if ($IsLinux -or $IsMacOS) {
    $fwDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ocs-fake-winget-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $fwDir -Force | Out-Null
    $fakeExe = Join-Path $fwDir 'winget.exe'
    @'
#!/bin/bash
# fake winget for the pkgmgr Windows runner tests (records every invocation)
printf '%s\n' "winget $*" >> "${FAKE_WINGET_CALLS:?fake winget: FAKE_WINGET_CALLS not set}"
case "$1" in
    --version)
        printf 'v1.7.1\n'
        exit 0
        ;;
    list)
        # 7zip.7zip is installed (header + dashes + 1 row); anything else is
        # ABSENT, but winget still exits 0 and prints WARNING PROSE (>= 3
        # lines) - a line-counting installed-check would call this installed
        if [ "$3" = "7zip.7zip" ]; then
            printf 'Name   Id          Version  Source\n'
            printf -- '-----  ----------  -------  ------\n'
            printf '7-Zip  7zip.7zip   24.08    winget\n'
        else
            printf 'winget: A source could not be found.\n'
            printf 'No installed package found for input criteria.\n'
            printf 'Try winget list with the correct id.\n'
        fi
        exit 0
        ;;
    uninstall)
        printf 'Successfully uninstalled\n'
        exit 0
        ;;
    install)
        printf 'Successfully installed\n'
        exit 0
        ;;
    upgrade)
        printf 'Successfully upgraded\n'
        exit 0
        ;;
esac
exit 1
'@ | Set-Content -Path $fakeExe
    & chmod +x $fakeExe

    # run the real runner against the fake winget in a child pwsh
    function Invoke-RunnerFixture {
        param([string[]]$RunnerArgs, [string]$CallsFile)
        Remove-Item -ErrorAction SilentlyContinue $CallsFile
        $env:FAKE_WINGET_CALLS = $CallsFile
        $out = & $pwshExe -NoProfile -File $runner @RunnerArgs 2>$null
        $code = $LASTEXITCODE
        $calls = if (Test-Path $CallsFile) { @(Get-Content $CallsFile) } else { @() }
        return @{ Code = $code; Output = @($out); Calls = $calls }
    }
    $fwCalls = Join-Path $fwDir 'calls.log'
    $env:ProgramData = $fwDir          # action logs stay inside the temp dir

    # before the fake winget goes on PATH: no winget on POSIX hosts, so a
    # valid Uninstall must exit 2 (winget unavailable) without side effects
    & $pwshExe -NoProfile -File $runner -Mode Uninstall -PackageId x 2>$null | Out-Null
    Assert-That ($LASTEXITCODE -eq 2) "Uninstall without winget exits 2 (was $LASTEXITCODE)"
    & $pwshExe -NoProfile -File $runner -Mode Reinstall -PackageId x 2>$null | Out-Null
    Assert-That ($LASTEXITCODE -eq 2) "Reinstall without winget exits 2 (was $LASTEXITCODE)"

    $savedPath = $env:PATH
    $env:PATH = "${fwDir}:$env:PATH"

    # Uninstall happy path: right command, no --scope, exit 0
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'Uninstall', '-PackageId', '7zip.7zip') -CallsFile $fwCalls
    Assert-That ($r.Code -eq 0) "Uninstall happy path exits 0 (was $($r.Code))"
    Assert-That (($r.Output -join ' ') -match 'SUCCESS') 'Uninstall happy path prints SUCCESS'
    Assert-That ($r.Calls -contains 'winget uninstall --id 7zip.7zip --silent --accept-source-agreements --disable-interactivity') 'Uninstall calls winget uninstall with the right arguments'
    Assert-That (@($r.Calls | Where-Object { $_ -match 'uninstall' -and $_ -match '--scope' }).Count -eq 0) 'Uninstall never passes --scope'

    # Uninstall of an absent package: winget answers with warning PROSE
    # (>= 3 lines, exit 0) - only the table-header parse (not a line count)
    # can keep the idempotent ALREADY-ABSENT, exit 0
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'Uninstall', '-PackageId', 'Absent.App') -CallsFile $fwCalls
    Assert-That ($r.Code -eq 0) "Uninstall of an absent package (prose output) exits 0 (was $($r.Code))"
    Assert-That (($r.Output -join ' ') -match 'ALREADY-ABSENT: Absent\.App') 'Uninstall of an absent package (prose output) prints ALREADY-ABSENT'
    Assert-That (@($r.Calls | Where-Object { $_ -match 'uninstall' }).Count -eq 0) 'Uninstall of an absent package (prose output) never invokes winget uninstall'

    # Reinstall happy path: uninstall first, then the Install-path install flags
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'Reinstall', '-PackageId', '7zip.7zip') -CallsFile $fwCalls
    Assert-That ($r.Code -eq 0) "Reinstall happy path exits 0 (was $($r.Code))"
    Assert-That (($r.Output -join ' ') -match 'SUCCESS') 'Reinstall happy path prints SUCCESS'
    Assert-That ($r.Calls -contains 'winget uninstall --id 7zip.7zip --silent --accept-source-agreements --disable-interactivity') 'Reinstall uninstalls with the shared uninstall arguments'
    Assert-That ($r.Calls -contains 'winget install --id 7zip.7zip --exact --scope machine --silent --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity') 'Reinstall installs with the Install-path flags (machine scope)'

    # Reinstall of a not-installed package: plain install, no uninstall step
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'Reinstall', '-PackageId', 'Absent.App') -CallsFile $fwCalls
    Assert-That ($r.Code -eq 0) "Reinstall of an absent package exits 0 (was $($r.Code))"
    Assert-That ($r.Calls -contains 'winget install --id Absent.App --exact --scope machine --silent --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity') 'Reinstall of an absent package runs a plain install'
    Assert-That (@($r.Calls | Where-Object { $_ -match 'uninstall' }).Count -eq 0) 'Reinstall of an absent package skips the uninstall step'

    $env:PATH = $savedPath
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $fwDir
} else {
    Write-Host "  (skipped: fake-winget runtime fixture needs a POSIX host)"
}

if ($script:Failures -gt 0) {
    Write-Host "`n$($script:Failures) assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nAll pkgmgr winget provider tests passed." -ForegroundColor Green
exit 0
