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

Write-Host "== collector without winget: inventory never breaks =="
# run the collector with the same interpreter running this test
$pwshExe = (Get-Process -Id $PID).Path
if (-not $pwshExe) { $pwshExe = 'pwsh' }
$out = & $pwshExe -NoProfile -File $collector -NoCache 2>$null
$exit = $LASTEXITCODE
Assert-That ($exit -eq 0) "collector exits 0 without winget (was $exit)"
Assert-That ($null -ne $out) 'collector produced output'
$payload = $out | Where-Object { $_ -match '^\s*\{' } | Select-Object -First 1
if ($payload) {
    $json = $payload | ConvertFrom-Json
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
Assert-That ($runnerSource -match "\[ValidateSet\('Install', 'Upgrade', 'UpgradeAll'\)\]") 'runner validates Mode'
Assert-That ($runnerSource -match 'CloseMainWindow') 'runner closes processes gracefully first'
Assert-That ($runnerSource -match 'Stop-Process') 'runner force-stops stubborn processes'
Assert-That ($runnerSource -match 'ALREADY-INSTALLED') 'runner is idempotent on Install'
Assert-That (($runnerSource -match [regex]::Escape("'--scope'")) -and ($runnerSource -match [regex]::Escape("'machine'"))) 'runner prefers machine scope'
Assert-That ($runnerSource -match '--accept-package-agreements') 'runner accepts agreements'
Assert-That ($runnerSource -match '\[ValidateRange\(1, 3650\)\]') 'runner validates LogRetentionDays (1..3650)'
Assert-That ($runnerSource -match '\[ValidateRange\(0, 3600\)\]') 'runner validates CloseGracePeriodSeconds (0..3600)'
Assert-That ($runnerSource -match [regex]::Escape('OCSInventory\pkgmgr\logs')) 'runner logs to the pkgmgr log dir'
Assert-That ($runnerSource -match [regex]::Escape('winget-action-')) 'runner keeps the winget-action-*.log prefix'

Write-Host "== runner: exit code semantics / reboot table =="
Assert-That ($runnerSource -match '3010') 'runner maps reboot-required exit 3010'
Assert-That ($runnerSource -match '0x80190010') 'runner treats 0x80190010 as reboot-required'
Assert-That ($runnerSource -match '-1978335189') 'runner treats -1978335189 as reboot-required'
Assert-That ($runnerSource -match '65535') 'runner treats UpgradeAll 65535 as already up to date'
$exitMapOk = ($runnerSource -match 'exit 2' -and $runnerSource -match 'exit 3010' -and $runnerSource -match 'exit 1' -and $runnerSource -match 'exit 0')
Assert-That $exitMapOk 'runner has 0 / 3010 / 1 / 2 exit codes'

if ($script:Failures -gt 0) {
    Write-Host "`n$($script:Failures) assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nAll pkgmgr winget provider tests passed." -ForegroundColor Green
exit 0
