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
$runner = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/pkgmgr-runner.ps1'
$scan = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/pkgmgr-scan.ps1'

$script:Failures = 0
$script:Passes = 0
function Assert-That {
    param([bool]$Condition, [string]$Name)
    if ($Condition) {
        $script:Passes++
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
Assert-AstParses -Path $scan

Write-Host "== extracting parser functions =="
$parserSource = Get-FunctionSource -Path $collector -Names @(
    'Test-PackageSegment', 'Test-PackageToken', 'Find-TableHeader',
    'Find-HeaderIndex', 'Get-DashOnlyLineIndex', 'Get-TableHeaderIndex',
    'Find-WingetTableHeader', 'Get-HeaderColumnStarts', 'Get-HeaderStarts',
    'Get-DataLineCount', 'Measure-IdColumnHits', 'Resolve-TableColumns',
    'Convert-WingetList', 'Convert-WingetUpgrade', 'Test-CachePayload'
)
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
Assert-That ($installed[1].scope -eq 'unknown') 'list fixture does not treat Source as scope'
Assert-That ($installed[1].source -eq 'msstore') 'list fixture retains package Source separately'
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

Write-Host "== fixture: localized headers parse without English keywords =="
# Header detection is anchored on winget's dashed rule, which is pure
# punctuation and therefore locale-independent; column positions come from the
# header's spacing. Non-ASCII text is built from code points so this file stays
# readable and encoding-proof.
function New-Text([int[]]$Codes) { return (-join ($Codes | ForEach-Object { [char]$_ })) }
function New-Table {
    param([string[]]$Headers, [int[]]$Columns, [object[]]$Rows)
    # A single row arrives unwrapped (PowerShell flattens one inner array).
    if ($Rows.Count -gt 0 -and $Rows[0] -isnot [array]) { $Rows = @(, $Rows) }
    $headerLine = ''
    for ($i = 0; $i -lt $Headers.Count; $i++) {
        if ($i -eq $Headers.Count - 1) { $headerLine += $Headers[$i] }
        else { $headerLine += (Pad-Cell $Headers[$i] $Columns[$i] $Columns) }
    }
    $out = @($headerLine, ('-' * ($Columns[$Columns.Count - 1] + 12)))
    foreach ($row in $Rows) {
        $line = ''
        for ($i = 0; $i -lt $row.Count; $i++) {
            if ($i -eq $row.Count - 1) { $line += $row[$i] }
            else { $line += (Pad-Cell ([string]$row[$i]) $Columns[$i] $Columns) }
        }
        $out += $line
    }
    return $out
}

$lcols = @(0, 42, 76, 96, 112)
$germanAvail = New-Text @(0x56, 0x65, 0x72, 0x66, 0xFC, 0x67, 0x62, 0x61, 0x72)   # Verfuegbar
$germanSource = New-Text @(0x51, 0x75, 0x65, 0x6C, 0x6C, 0x65)                    # Quelle
$deList = New-Table -Headers @('Name', 'ID', 'Version', $germanAvail, $germanSource) -Columns $lcols -Rows @(
    @('7-Zip 24.08 (x64)', '7zip.7zip', '24.08', '', 'winget'),
    @('Microsoft Edge', 'Microsoft.Edge', '129.0.2792.65', '', 'msstore')
)
$deRows = Convert-WingetList -Lines $deList
Assert-That ($deRows.Count -eq 2) 'german list header parses 2 packages'
Assert-That ($deRows[0].id -eq '7zip.7zip') 'german list id column'
Assert-That ($deRows[0].version -eq '24.08') 'german list version column'
Assert-That ($deRows[1].source -eq 'msstore') 'german list source column'

$deUp = New-Table -Headers @('Name', 'ID', 'Version', $germanAvail, $germanSource) -Columns $lcols -Rows @(
    @('PDF24 Creator', 'PDF24.PDF24Creator', '11.15.1', '11.20.0', 'winget')
)
$deUpRows = Convert-WingetUpgrade -Lines $deUp
Assert-That ($deUpRows.Count -eq 1) 'german upgrade header parses 1 upgrade (no English "Available")'
Assert-That ($deUpRows[0].installed_version -eq '11.15.1') 'german upgrade installed version'
Assert-That ($deUpRows[0].available_version -eq '11.20.0') 'german upgrade available version'

$jpName = New-Text @(0x540D, 0x524D)                                             # namae
$jpVersion = New-Text @(0x30D0, 0x30FC, 0x30B8, 0x30E7, 0x30F3)                   # ba-jo-n
$jpAvail = New-Text @(0x5229, 0x7528, 0x53EF, 0x80FD)                            # riyou-kanou
$jpSource = New-Text @(0x30BD, 0x30FC, 0x30B9)                                   # so-su
$jpList = New-Table -Headers @($jpName, 'ID', $jpVersion, $jpAvail, $jpSource) -Columns $lcols -Rows @(
    @('Mozilla Firefox', 'Mozilla.Firefox', '128.0', '', 'winget')
)
$jpRows = Convert-WingetList -Lines $jpList
Assert-That ($jpRows.Count -eq 1) 'japanese list header parses without any English keyword'
Assert-That ($jpRows[0].id -eq 'Mozilla.Firefox') 'japanese list id column'
$jpUp = New-Table -Headers @($jpName, 'ID', $jpVersion, $jpAvail, $jpSource) -Columns $lcols -Rows @(
    @('Mozilla Firefox', 'Mozilla.Firefox', '128.0', '129.0', 'winget')
)
$jpUpRows = Convert-WingetUpgrade -Lines $jpUp
Assert-That ($jpUpRows.Count -eq 1) 'japanese upgrade header parses'
Assert-That ($jpUpRows[0].available_version -eq '129.0') 'japanese upgrade available version'

$ruName = New-Text @(0x418, 0x43C, 0x44F)                                        # imya
$ruVersion = New-Text @(0x412, 0x435, 0x440, 0x441, 0x438, 0x44F)                # versiya
$ruAvail = New-Text @(0x414, 0x43E, 0x441, 0x442, 0x443, 0x43F, 0x43D, 0x43E)    # dostupno
$ruSource = New-Text @(0x418, 0x441, 0x442, 0x43E, 0x447, 0x43D, 0x438, 0x43A)   # istochnik
$ruList = New-Table -Headers @($ruName, 'ID', $ruVersion, $ruAvail, $ruSource) -Columns $lcols -Rows @(
    @('Notepad++', 'Notepad++.Notepad++', '8.6.9', '', 'winget')
)
$ruRows = Convert-WingetList -Lines $ruList
Assert-That ($ruRows.Count -eq 1) 'cyrillic list header parses'
Assert-That ($ruRows[0].id -eq 'Notepad++.Notepad++') 'cyrillic list id column'
Assert-That ($ruRows[0].source -eq 'winget') 'cyrillic list source column'

Write-Host "== fixture: single-space packed header (MinGap fallback) =="
$packedHeader = 'Nom Identifiant Version Disponible Source'
$packedRow = 'Abc ' + 'X.Y'.PadRight(12) + '1.0'.PadRight(8) + '1.1'.PadRight(11) + 'winget'
$packedRows = Convert-WingetList -Lines @($packedHeader, ('-' * 50), $packedRow)
Assert-That ($packedRows.Count -eq 1) 'single-space header still resolves columns'
Assert-That ($packedRows[0].id -eq 'X.Y') 'single-space header id column'
Assert-That ($packedRows[0].version -eq '1.0') 'single-space header version column'

Write-Host "== fixture: header-less localized output fails loudly =="
$noRule = @($jpName + ' ID ' + $jpVersion, 'irgendein text')
Assert-That ((Convert-WingetList -Lines $noRule).Count -eq 0) 'header without a dashed rule yields no rows'
Assert-That ($script:LastTableHeaderIndex -eq -1) 'header without a dashed rule reports no header'
$deBroken = @('Name ID Version', 'kaputte zeile ohne spalten')
[void](Convert-WingetList -Lines $deBroken)
Assert-That ($script:LastTableHeaderIndex -eq 0) 'legacy English header without rule is still detected'

function Get-TokenLabel {
    param([object]$Value)
    if ($null -eq $Value) { return '<null>' }
    $text = "$Value"
    if ($text.Length -eq 0) { return "''" }
    $text = $text -replace "`r", '<CR>' -replace "`n", '<LF>'
    if ($text.Length -gt 60) { return $text.Substring(0, 57) + '...' }
    return $text
}

function Assert-PackageContractVectors {
    param([string]$Label)
    $contract255 = 'a'.PadRight(255, 'a')
    $contract256 = 'a'.PadRight(256, 'a')
    $scoped255 = '@' + 's'.PadRight(121, 's') + '/' + 'p'.PadRight(132, 'p')
    $scoped256 = '@' + 's'.PadRight(122, 's') + '/' + 'p'.PadRight(132, 'p')
    $valid = @('pkg', 'name+test', 'name:test', 'name~test', 'name@test',
        '@scope/pkg', '@scope.name/pkg.name', '.pkg', $contract255, $scoped255)
    foreach ($token in $valid) {
        Assert-That (Test-PackageToken -Token $token) "$Label accepts package [$(Get-TokenLabel $token)]"
    }
    $invalid = @('', $contract256, $scoped256, '-y', '--purge', '~root',
        '/tmp/x', '../tmp/x', '../../tmp/x', '..\tmp\x', '@scope\pkg',
        '@scope', '@', '@@scope/package', '@scope/@package', '@scope/-package',
        '@scope/~package', '@scope/pkg/extra', '@scope//pkg', '@/pkg', '@scope/',
        '@../..', '@scope/../x', '@scope/.', '@scope/..', '@./pkg', '@../pkg',
        '.', '..', 'name space', "name`n", 'päckage')
    foreach ($token in $invalid) {
        Assert-That (-not (Test-PackageToken -Token $token)) "$Label rejects package [$(Get-TokenLabel $token)]"
    }
    Assert-That (-not (Test-PackageToken -Token $null)) "$Label rejects a null package ID"
    Assert-That (-not (Test-PackageToken -Token 7)) "$Label rejects a non-string package ID"
}

function Assert-ProcessContractVectors {
    param([string]$Label)
    $contract255 = 'a'.PadRight(255, 'a')
    $contract256 = 'a'.PadRight(256, 'a')
    foreach ($token in @('svc', 'name-test', 'name_test', 'name.test', 'Name123', $contract255)) {
        Assert-That (Test-ProcessToken -Value $token) "$Label accepts service [$(Get-TokenLabel $token)]"
    }
    $invalid = @('', $contract256, '-svc', '~svc', '.svc', '.', '..', '@svc',
        'name+test', 'name:test', 'name~test', 'name@test', 'approved@+:~',
        '@scope/pkg', '../svc', '/svc', '..\svc', 'name space', "name`n", 'svc*')
    foreach ($token in $invalid) {
        Assert-That (-not (Test-ProcessToken -Value $token)) "$Label rejects service [$(Get-TokenLabel $token)]"
    }
    Assert-That (-not (Test-ProcessToken -Value $null)) "$Label rejects a null process name"
    Assert-That (-not (Test-ProcessToken -Value 7)) "$Label rejects a non-string process name"
}

Write-Host "== runner: localized installed-info lookup =="
$runnerParser = Get-FunctionSource -Path $runner -Names @(
    'Test-PackageSegment', 'Test-PackageToken', 'Find-TableHeader',
    'Find-HeaderIndex', 'Get-DashOnlyLineIndex', 'Get-TableHeaderIndex',
    'Find-WingetTableHeader', 'Get-HeaderColumnStarts', 'Get-HeaderStarts',
    'Get-DataLineCount', 'Measure-IdColumnHits', 'Resolve-TableColumns',
    'Get-WingetInstalledInfo'
)
Invoke-Expression ($runnerParser -join "`n")
$runnerDeList = New-Table -Headers @('Name', 'ID', 'Version', $germanAvail, $germanSource) -Columns $lcols -Rows @(
    @('7-Zip 24.08 (x64)', '7zip.7zip', '24.08', '24.09', 'winget')
)
$runnerInfo = Get-WingetInstalledInfo -Lines $runnerDeList -Id '7zip.7zip'
Assert-That ($null -ne $runnerInfo) 'runner finds an installed package in a german list'
Assert-That ($runnerInfo.version -eq '24.08') 'runner reads the installed version in a german list'
$runnerJpList = New-Table -Headers @($jpName, 'ID', $jpVersion, $jpAvail, $jpSource) -Columns $lcols -Rows @(
    @('Mozilla Firefox', 'Mozilla.Firefox', '128.0', '129.0', 'winget')
)
$runnerJpInfo = Get-WingetInstalledInfo -Lines $runnerJpList -Id 'Mozilla.Firefox'
Assert-That ($null -ne $runnerJpInfo) 'runner finds an installed package in a japanese list'
Assert-That ($runnerJpInfo.version -eq '128.0') 'runner reads the installed version in a japanese list'
Assert-That ($null -eq (Get-WingetInstalledInfo -Lines $runnerDeList -Id 'Absent.App')) 'runner reports a missing package as absent'

Write-Host "== fixture: installed version never merges with available version =="
# Regression: a column RANGE spanning Version..Source used to yield
# "14.44.35211.0   14.52.37029.0" in the installed-version field.
$sepList = New-Table -Headers @('Name', 'ID', 'Version', $germanAvail, $germanSource) -Columns $lcols -Rows @(
    @('VC++ 2015-2022 (x64)', 'Microsoft.VCRedist.2015+.x64', '14.44.35211.0', '14.52.37029.0', 'winget')
)
$sepRows = Convert-WingetList -Lines $sepList
Assert-That ($sepRows.Count -eq 1) 'upgradable list row parses'
Assert-That ($sepRows[0].version -eq '14.44.35211.0') 'installed version excludes the available column'
Assert-That ($sepRows[0].version -notmatch '\s') 'installed version is a single token'
Assert-That ($sepRows[0].source -eq 'winget') 'source survives next to the available column'
$sepUp = Convert-WingetUpgrade -Lines $sepList
Assert-That ($sepUp[0].installed_version -eq '14.44.35211.0') 'upgrade row installed version is a single token'
Assert-That ($sepUp[0].available_version -eq '14.52.37029.0') 'upgrade row available version is a single token'

Write-Host "== fixture: cache replay rejects a merged-version payload =="
$cacheTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pkgmgr-cache-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    $badCache = @([pscustomobject]@{
        id = 'A.B'; name = 'A'; version = '1.0   1.1'; available_version = '1.1'
        manager = 'winget'; manager_available = $true; manager_version = 'v1'
        manager_error = ''; error = ''
    })
    Set-Content -LiteralPath $cacheTmp -Value (ConvertTo-Json -InputObject @($badCache) -Depth 6) -Encoding UTF8
    Assert-That (-not (Test-CachePayload -Path $cacheTmp)) 'cache row with a merged version is rejected'
    $goodCache = @([pscustomobject]@{
        id = 'A.B'; name = 'A'; version = '1.0'; available_version = '1.1'
        manager = 'winget'; manager_available = $true; manager_version = 'v1'
        manager_error = ''; error = ''
    })
    Set-Content -LiteralPath $cacheTmp -Value (ConvertTo-Json -InputObject @($goodCache) -Depth 6) -Encoding UTF8
    Assert-That (Test-CachePayload -Path $cacheTmp) 'cache row with clean versions is accepted'
} finally {
    Remove-Item -LiteralPath $cacheTmp -Force -ErrorAction SilentlyContinue
}
$collectorSource = Get-Content $collector -Raw
Assert-That ($collectorSource -match 'cache predates the current collector script') 'a cache written by an older script is not replayed'

Write-Host "== collector: shared package contract and unsafe-row fixtures =="
Assert-PackageContractVectors 'Windows collector'
$script:InvalidPackageIdCount = 0
$contractListFixture = @(
    $listHeader,
    ('-' * 110),
    ((Pad-Cell 'Scoped' 0 $listCols) + (Pad-Cell '@scope/pkg' 45 $listCols) + (Pad-Cell '1.0' 78 $listCols) + 'winget'),
    ((Pad-Cell 'Plus' 0 $listCols) + (Pad-Cell 'name+test' 45 $listCols) + (Pad-Cell '1.0' 78 $listCols) + 'winget'),
    ((Pad-Cell 'DoubleAt' 0 $listCols) + (Pad-Cell '@@scope/package' 45 $listCols) + (Pad-Cell '1.0' 78 $listCols) + 'winget'),
    ((Pad-Cell 'Traversal' 0 $listCols) + (Pad-Cell '../bad' 45 $listCols) + (Pad-Cell '1.0' 78 $listCols) + 'winget')
)
$contractRows = @(Convert-WingetList -Lines $contractListFixture)
Assert-That ($contractRows.Count -eq 2) 'collector keeps valid scoped/special package rows only'
Assert-That ($script:InvalidPackageIdCount -eq 2) 'collector counts rejected IDs as ambiguous input'
Assert-That (@($contractRows | Where-Object { $_.id -eq '@scope/pkg' }).Count -eq 1) 'collector preserves a valid scoped ID'
Assert-That (@($contractRows | Where-Object { $_.id -eq 'name+test' }).Count -eq 1) 'collector preserves a valid non-leading + ID'

$contractCacheDir = Join-Path ([System.IO.Path]::GetTempPath()) ('ocs-contract-cache-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $contractCacheDir | Out-Null
$contractCachePath = Join-Path $contractCacheDir 'last-scan.json'
$cacheRow = [pscustomobject]@{
    id = '@scope/pkg'; error = ''; manager_error = ''; manager = 'winget'
    manager_available = $true; manager_version = 'v1.7.1'
}
ConvertTo-Json -InputObject @($cacheRow) -Compress | Set-Content -LiteralPath $contractCachePath
Assert-That (Test-CachePayload -Path $contractCachePath) 'cache accepts a healthy row with a valid scoped ID'
$cacheRow.id = '@@scope/package'
ConvertTo-Json -InputObject @($cacheRow) -Compress | Set-Content -LiteralPath $contractCachePath
Assert-That (-not (Test-CachePayload -Path $contractCachePath)) 'cache rejects an unsafe leading-@ ID'
$cacheRow.id = 7
ConvertTo-Json -InputObject @($cacheRow) -Compress | Set-Content -LiteralPath $contractCachePath
Assert-That (-not (Test-CachePayload -Path $contractCachePath)) 'cache rejects a non-string ID'
Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $contractCacheDir

Write-Host "== collector source: pkgmgr row schema =="
$collectorSource = Get-Content $collector -Raw
Assert-That ($collectorSource -match 'pm_available') 'collector source contains pm_available'
Assert-That ($collectorSource -match 'pm_version') 'collector source contains pm_version'
Assert-That ($collectorSource -match 'manager_available') 'collector source contains manager_available'
Assert-That ($collectorSource -match 'manager_version') 'collector source contains manager_version'
Assert-That ($collectorSource -match 'manager_error') 'collector source contains manager_error'
Assert-That ($collectorSource -match 'source =') 'collector source contains package source field'
Assert-That ($collectorSource -notmatch 'winget_available') 'collector no longer emits winget_available keys'
Assert-That ($collectorSource -notmatch 'winget_version') 'collector no longer emits winget_version keys'
Assert-That ($collectorSource -match [regex]::Escape('OCSInventory\pkgmgr')) 'collector references the pkgmgr cache dir'
Assert-That ($collectorSource -match 'ConvertTo-Json -InputObject') 'collector serializes with -InputObject (a 1-row array stays an array)'
Assert-That ($collectorSource -match [regex]::Escape('table header not recognized')) 'collector sets a visible error when the table header is not recognized'
Assert-That ($collectorSource -match '65535') 'collector treats winget upgrade exit 65535 as no-upgrades (not an error)'
$collectorNoAppsLine = @($collectorSource -split "`n" | Where-Object { $_ -match '\$script:NoAppsFoundCodes =' }) -join ' '
Assert-That ($collectorNoAppsLine -match '0x8A150014' -and $collectorNoAppsLine -match '-1978335212') 'collector treats an empty list result (NO_APPLICATIONS_FOUND) as no rows, not an error'
Assert-That ($collectorNoAppsLine -match '0x8A15002B') 'collector keeps UPDATE_NOT_APPLICABLE as nothing to report'

Write-Host "== collector: winget-repo and Store sources are merged by id =="
# The scan probes both sources because a package is only addressable through
# the source that owns it. Store rows that carry no actionable id (MSIX or ARP
# paths) are skipped, while an unsafe id in the primary source stays fatal.
$scanSource = Get-Content $collector -Raw
$scanStart = $scanSource.IndexOf('function Resolve-NoTableMeaning')
$scanEnd = $scanSource.IndexOf('function Test-CachePayload', $scanStart)
Assert-That ($scanStart -ge 0 -and $scanEnd -gt $scanStart) 'collector exposes the per-source list probe'
Invoke-Expression $scanSource.Substring($scanStart, $scanEnd - $scanStart)
function Write-Log { param([string]$Message, [string]$Level = 'Info') }
function Get-WingetVersion { return 'v1.30.320' }
function Get-WingetScopeMap { return @{ Map = @{}; Complete = $true; Conflict = $false } }
$script:WingetSources = @('winget', 'msstore')
$script:NoAppsFoundCodes = @(0x8A15002B, -1978335189, 0x8A150014, -1978335212)
# use the pattern shipped by the collector so the locale coverage under
# test is the one that runs in production
$script:NoTableNoisePattern = ([regex]::Match($scanSource, '\$script:NoTableNoisePattern = ''([^'']*)''')).Groups[1].Value
$script:InvalidPackageIdCount = 0

$wingetRowsFixture = New-Table -Headers @('Name', 'ID', 'Version', $germanAvail, $germanSource) -Columns $lcols -Rows @(
    @('Microsoft Edge', 'Microsoft.Edge', '159.0.4402.78', '', 'winget')
)
$storeRowsFixture = New-Table -Headers @($jpName, 'ID', $jpVersion, $jpAvail, $jpSource) -Columns $lcols -Rows @(
    @('Store App', '9NBLGGH4NNS1', '1.2.3', '', 'msstore'),
    @('MSIX Entry', 'MSIX\Microsoft.Foo_1.0.0.0', '1.0.0', '', '')
)
function Invoke-WingetCapture {
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    if ($WingetArgs -contains 'upgrade') {
        return @{ Code = 0; Output = @('Keine verfuegbaren Upgrades gefunden.') }
    }
    $pos = [array]::IndexOf($WingetArgs, '--source')
    $source = if ($pos -ge 0) { "$($WingetArgs[$pos + 1])" } else { '' }
    if ($source -eq 'msstore') { return @{ Code = 0; Output = $storeRowsFixture } }
    return @{ Code = 0; Output = $wingetRowsFixture }
}
$multiSourceScan = Invoke-WingetScan
Assert-That ($multiSourceScan.installed.Count -eq 2) 'both sources contribute rows'
Assert-That (@($multiSourceScan.installed | Where-Object { $_.source -eq 'msstore' }).Count -eq 1) 'store row is tagged msstore'
Assert-That (@($multiSourceScan.installed | Where-Object { $_.id -eq 'Microsoft.Edge' }).Count -eq 1) 'winget row is kept'
Assert-That (@($multiSourceScan.installed | Where-Object { $_.id -like 'MSIX*' }).Count -eq 0) 'store row without an actionable id is skipped'
Assert-That ([string]::IsNullOrEmpty($multiSourceScan.error)) 'a skipped store row is not an inventory error'
Assert-That ($multiSourceScan.cacheable) 'a skipped store row keeps the payload cacheable'
Assert-That ($multiSourceScan.pm_available) 'winget stays available with store rows present'

# The primary source keeps the fail-closed rule: an unsafe id there means the
# parse is ambiguous, so the payload is neither cached nor trusted.
# One good row keeps the layout resolvable; the second row carries an id the
# extension can never dispatch, which must still fail the scan closed.
$badPrimaryFixture = New-Table -Headers @('Name', 'ID', 'Version', $germanAvail, $germanSource) -Columns $lcols -Rows @(
    @('Microsoft Edge', 'Microsoft.Edge', '159.0.4402.78', '', 'winget'),
    @('Bad Entry', 'MSIX\Microsoft.Bar_1.0.0.0', '1.0.0', '', '')
)
function Invoke-WingetCapture {
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    if ($WingetArgs -contains 'upgrade') {
        return @{ Code = 0; Output = @('Keine verfuegbaren Upgrades gefunden.') }
    }
    return @{ Code = 0; Output = $badPrimaryFixture }
}
$unsafeScan = Invoke-WingetScan
Assert-That ($unsafeScan.error -match 'unsafe package id') 'unsafe id in the primary source stays a visible error'
Assert-That (-not $unsafeScan.cacheable) 'unsafe id in the primary source blocks caching'


Write-Host "== collector: a localized 'nothing installed' notice is not a parse failure =="
# `winget list --source msstore` on a machine without Store packages prints a
# single localized sentence and no table at all. That is an empty source, not
# an unsupported locale; it must not poison the cache or the error text.
function Invoke-WingetCapture {
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    if ($WingetArgs -contains 'upgrade') {
        return @{ Code = 0; Output = @('Keine verfuegbaren Upgrades gefunden.') }
    }
    if (($WingetArgs -join ' ') -match '--source msstore') {
        # verbatim output of `winget list --source msstore` on a machine with no
        # Store packages: the agreements preamble plus the notice, no table
        return @{ Code = 0; Output = @(
            'The `msstore` source requires that you view the following agreements before using.',
            'Terms of Transaction: https://aka.ms/microsoft-store-terms-of-transaction',
            'The source requires the current machine''s 2-letter geographic region to be sent to the backend service to function properly (ex. "US").',
            '',
            'No installed package found matching input criteria.'
        ) }
    }
    if (($WingetArgs -join ' ') -match '--scope') {
        return @{ Code = 0; Output = @($t1RowsFixture) }
    }
    return @{ Code = 0; Output = @($t1RowsFixture) }
}
$t1RowsFixture = New-Table -Headers @('Name', 'ID', 'Version', $germanAvail, $germanSource) -Columns $lcols -Rows @(
    @('Microsoft Edge', 'Microsoft.Edge', '159.0.4402.78', '', 'winget')
)
$emptyStoreScan = Invoke-WingetScan
Assert-That ([string]::IsNullOrEmpty($emptyStoreScan.error)) "an empty msstore source is not an inventory error (was '$($emptyStoreScan.error)')"
Assert-That ($emptyStoreScan.cacheable) 'an empty msstore source keeps the payload cacheable'
Assert-That ($emptyStoreScan.installed.Count -eq 1) 'winget rows survive an empty msstore source'
Assert-That (-not $emptyStoreScan.partial) 'an empty msstore source does not mark the scan partial'

# A genuinely unparseable table is still reported, and now names the line.
function Invoke-WingetCapture {
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    if ($WingetArgs -contains 'upgrade') {
        return @{ Code = 0; Output = @('Keine verfuegbaren Upgrades gefunden.') }
    }
    if (($WingetArgs -join ' ') -match '--source msstore') {
        # prose lines are NOT a table (single spaces only), even when the
        # alignment-based parse finds no header
        return @{ Code = 0; Output = @(
            'The msstore source requires that you view the following agreements before using.',
            'Spalte Eins   Spalte Zwei   Spalte Drei',
            'foo           bar           baz'
        ) }
    }
    return @{ Code = 0; Output = @($t1RowsFixture) }
}
$brokenStoreScan = Invoke-WingetScan
Assert-That ($brokenStoreScan.error -match 'table header not recognized') 'a table-like unparsed output is still an error'
Assert-That ($brokenStoreScan.error -match 'Spalte Eins') 'the error names the offending line'
Assert-That (-not $brokenStoreScan.cacheable) 'an unparsed table blocks caching'


Write-Host "== collector: Store source agreements are accepted automatically =="
# Windows never persists the msstore acceptance for LocalSystem, so the
# collector tries `winget source update --accept-source-agreements` exactly once
# and then re-probes; the scan stays clean either way.
$script:AgreementsConfirmed = $false
$script:SourceAgreementPattern = ([regex]::Match($scanSource, '\$script:SourceAgreementPattern = ''([^'']*)''')).Groups[1].Value
$msstoreNotice = @(
    'The `msstore` source requires that you view the following agreements before using.',
    'Terms of Transaction: https://aka.ms/microsoft-store-terms-of-transaction',
    'The source requires the current machine''s 2-letter geographic region to be sent to the backend service to function properly (ex. "US").',
    '',
    'No installed package found matching input criteria.'
)
$script:sourceUpdateCalls = 0
function Invoke-WingetCapture {
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    if ($WingetArgs -contains 'upgrade') {
        return @{ Code = 0; Output = @('Keine verfuegbaren Upgrades gefunden.') }
    }
    if (($WingetArgs -join ' ') -match '^source update') {
        $script:sourceUpdateCalls = $script:sourceUpdateCalls + 1
        return @{ Code = ${env:FAKE_SOURCE_UPDATE_RC} -eq $null ? 0 : [int]$env:FAKE_SOURCE_UPDATE_RC; Output = @('') }
    }
    if (($WingetArgs -join ' ') -match '--source msstore') {
        if ($script:AgreementsConfirmed) {
            return @{ Code = 0; Output = @($(New-Table -Headers @('Name','ID','Version',$germanAvail,$germanSource) -Columns $lcols -Rows @(
                @('Store App', '9NBLGGH4NNS1', '1.2.3', '', 'msstore')))) }
        }
        return @{ Code = 0; Output = $msstoreNotice }
    }
    return @{ Code = 0; Output = @($t1RowsFixture) }
}
$accepted = Invoke-WingetScan
Assert-That ($script:sourceUpdateCalls -eq 1) "the agreements are accepted exactly once per scan (was $($script:sourceUpdateCalls))"
Assert-That ([string]::IsNullOrEmpty($accepted.error)) 'an accepted Store source reports no error'
Assert-That ($accepted.cacheable) 'an accepted Store source keeps the payload cacheable'
Assert-That (@($accepted.installed | Where-Object { $_.source -eq 'msstore' }).Count -eq 1) 'the Store row is inventoried after acceptance'
Assert-That ($script:AgreementsConfirmed) 'the acceptance state is remembered for the rest of the scan'

# When Windows refuses to persist the acceptance, the scan stays clean and the
# source is simply skipped - never a repeated prompt storm.
$script:AgreementsConfirmed = $false
$script:sourceUpdateCalls = 0
$env:FAKE_SOURCE_UPDATE_RC = '1'
$refused = Invoke-WingetScan
Remove-Item Env:FAKE_SOURCE_UPDATE_RC -ErrorAction SilentlyContinue
Assert-That ($script:sourceUpdateCalls -eq 1) 'a refused acceptance is attempted only once'
Assert-That ([string]::IsNullOrEmpty($refused.error)) 'a refused Store acceptance is not an inventory error'
Assert-That ($refused.cacheable) 'a refused Store acceptance keeps the payload cacheable'
Assert-That (@($refused.installed | Where-Object { $_.source -eq 'msstore' }).Count -eq 0) 'no Store rows without an accepted agreement'

# -NoStoreSource skips the source entirely (no probe, no acceptance attempt).
$script:AgreementsConfirmed = $false
$script:sourceUpdateCalls = 0
$script:WingetSources = @('winget')
$noStore = Invoke-WingetScan
Assert-That ($script:sourceUpdateCalls -eq 0) '-NoStoreSource never touches the source agreements'
Assert-That ($noStore.installed.Count -eq 1) '-NoStoreSource still inventories winget-repo rows'
Assert-That ([string]::IsNullOrEmpty($noStore.error)) '-NoStoreSource leaves no error behind'
$script:WingetSources = @('winget', 'msstore')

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
$sharedProcessRegex = '^[A-Za-z0-9_.-]+\z'
Assert-That ($runnerSource -match [regex]::Escape($sharedProcessRegex)) 'runner uses the narrow shared process-token regex'
Assert-That ($runnerSource -match 'function Test-ProcessToken') 'runner has an independent process-token validator'
Assert-That ('name-test' -match $sharedProcessRegex) 'ordinary process tokens remain accepted'
Assert-That ('approved@+:~' -notmatch $sharedProcessRegex) 'package-only @ + : ~ process tokens are rejected'
Assert-That ('bad*' -notmatch $sharedProcessRegex) 'wildcard process tokens remain rejected'
Assert-That ($runnerSource -match 'Get-WingetInstalledInfo') 'runner parses the winget list table for the installed pre-check (no line counting)'
Assert-That ($runnerSource -match [regex]::Escape('OCSInventory\pkgmgr\logs')) 'runner logs to the pkgmgr log dir'
Assert-That ($runnerSource -match [regex]::Escape('winget-action-')) 'runner keeps the winget-action-*.log prefix'

Write-Host "== runner: shared package/process contract vectors =="
$runnerTokenSource = Get-FunctionSource -Path $runner -Names @(
    'Test-PackageSegment', 'Test-PackageToken', 'Test-ProcessToken'
)
Invoke-Expression ($runnerTokenSource -join "`n")
Assert-PackageContractVectors 'Windows runner'
Assert-ProcessContractVectors 'Windows runner'

Write-Host "== runner: exit code semantics / reboot table =="
Assert-That ($runnerSource -match '3010') 'runner maps reboot-required exit 3010'
$rebootLine = @($runnerSource -split "`n" | Where-Object { $_ -like '$rebootCodes =*' }) -join ' '
Assert-That ($rebootLine -match '0x8A150109' -and $rebootLine -match '3010') 'runner retains documented reboot constants'
Assert-That ($rebootLine -notmatch '0x80190010' -and $rebootLine -notmatch '1978335189') 'contradicted HRESULTs are not guessed as reboot required'
Assert-That ($runnerSource -match '-1978335189') 'runner classifies documented UPDATE_NOT_APPLICABLE separately'
Assert-That ($runnerSource -match '65535') 'runner treats UpgradeAll 65535 as already up to date'
# A real fleet hit `winget list --id X --exact` exiting 0x8A150014 ("No packages
# found") on a machine that did NOT have the package: the Install aborted with
# "installed-package pre-check failed" instead of installing it. Both the signed
# and unsigned form must be in the not-found family.
$notFoundLine = @($runnerSource -split "`n" | Where-Object { $_ -match '\$notFoundCodes =' }) -join ' '
Assert-That ($notFoundLine -match '0x8A150014' -and $notFoundLine -match '-1978335212') 'runner treats winget list NO_APPLICATIONS_FOUND as absent, so Install of a missing package proceeds'
$notInstalledLine = @($runnerSource -split "`n" | Where-Object { $_ -match '\$notInstalledCodes =' }) -join ' '
Assert-That ($notInstalledLine -match '0x8A150014' -and $notInstalledLine -match '-1978335212') 'runner treats an UpgradeAll of a not-installed package as nothing to do'
Assert-That ($runnerSource -match [regex]::Escape('is not installed (nothing to upgrade)')) 'runner prints a distinguishable UpgradeAll no-op message'
# `winget install` answering NO_APPLICATIONS_FOUND means the ID is not in the
# source (a typo, or a locale variant typed without its publisher): the runner
# must say so instead of reporting a generic failure the operator debugs on the
# machine.
Assert-That ($runnerSource -match [regex]::Escape('PACKAGE-NOT-FOUND exit=')) 'runner names an unknown package id instead of a generic failure'
Assert-That ($runnerSource -match [regex]::Escape("is not in source")) 'runner points at the id and the source, not at the machine'
Assert-That (-not $notFoundLine.Contains('0x8A150013')) 'unrelated source errors stay fail-closed in the not-found family'
$exitMapOk = ($runnerSource -match 'exit 2' -and $runnerSource -match 'exit 3010' -and $runnerSource -match 'exit 1' -and $runnerSource -match 'exit 0')
Assert-That $exitMapOk 'runner has 0 / 3010 / 1 / 2 exit codes'

Write-Host "== runner source: Uninstall / Reinstall =="
# the shared uninstall invocation: --id, --silent, agreements, interactivity
# off - and NO --scope (winget matches the recorded installation)
$uninstallBlockOk = ($runnerSource -match [regex]::Escape("'uninstall',")) `
    -and ($runnerSource -match [regex]::Escape("'--accept-source-agreements',")) `
    -and ($runnerSource -match [regex]::Escape('$uninstallArgs'))
Assert-That $uninstallBlockOk 'runner builds a shared winget uninstall argument list'
# The runner holds two action switches now (winget and Chocolatey), so pick
# the branch that belongs to the winget path by its marker.
function Get-RunnerBranch {
    param([string]$Source, [string]$Label, [string]$Marker)
    foreach ($match in [regex]::Matches($Source, "(?s)'$Label' \{.*?\n    \}")) {
        if ($match.Value -match $Marker) { return $match }
    }
    return [regex]::Match('', '(?s)nomatch')
}
$uninstallBranch = Get-RunnerBranch -Source $runnerSource -Label 'Uninstall' -Marker ([regex]::Escape('$uninstallArgs'))
Assert-That ($uninstallBranch.Success -and $uninstallBranch.Value -match 'Invoke-WingetCommand -WingetArgs \$uninstallArgs') 'Uninstall branch runs the shared uninstall args through the timeout wrapper'
Assert-That ($uninstallBranch.Value -notmatch '--scope') 'Uninstall does NOT force --scope (per-user stays per-user)'
Assert-That ($runnerSource -match [regex]::Escape('not installed - nothing to remove')) 'Uninstall pre-check logs the idempotent skip'
# Reinstall: uninstall first, then the same install flags as the Install path
$reinstallBranch = Get-RunnerBranch -Source $runnerSource -Label 'Reinstall' -Marker ([regex]::Escape('$packageInstalled'))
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
        # Fail.App gives the suite a genuinely failing action
        case "$*" in
            *Fail.App*)
                printf 'Installer failed with exit code 1603\n' >&2
                exit 1
                ;;
        esac
        printf 'Successfully installed\n'
        exit 0
        ;;
    upgrade)
        printf 'Successfully upgraded\n'
        exit 0
        ;;
    pin)
        # pin list / pin add --id X --blocking / pin remove --id X
        case "$2" in
            list)
                printf 'Name   Id   Version  Source\n'
                printf -- '-----  ---  -------  ------\n'
                [ -z "${FAKE_WINGET_PINNED:-}" ] || printf '%s\n' "$FAKE_WINGET_PINNED"
                exit 0
                ;;
            add)
                case "$*" in
                    *Fail.App*) printf 'Pin failed\n' >&2; exit 1 ;;
                esac
                printf 'Pinned\n'
                exit 0
                ;;
            remove)
                printf 'Unpinned\n'
                exit 0
                ;;
        esac
        exit 1
        ;;
esac
exit 1
'@ | Set-Content -Path $fakeExe
    & chmod +x $fakeExe

    # run the real runner against the fake winget in a child pwsh
    function Invoke-RunnerFixture {
        param([string[]]$RunnerArgs, [string]$CallsFile)
        $stderrFile = "$CallsFile.stderr"
        Remove-Item -ErrorAction SilentlyContinue $CallsFile, $stderrFile
        $env:FAKE_WINGET_CALLS = $CallsFile
        $out = & $pwshExe -NoProfile -File $runner @RunnerArgs 2>$stderrFile
        $code = $LASTEXITCODE
        $calls = if (Test-Path $CallsFile) { @(Get-Content $CallsFile) } else { @() }
        $stderr = if (Test-Path $stderrFile) { Get-Content -Raw $stderrFile } else { '' }
        return @{ Code = $code; Output = @($out); Calls = $calls; StdErr = "$stderr" }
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

    Write-Host "== runner: safe-token and path-traversal runtime fixtures =="
    $long255 = 'a'.PadRight(255, 'a')
    $long256 = 'a'.PadRight(256, 'a')
    $invalidPackageTokens = @(
        '-y', '--purge', '~root', '../../tmp/x', '@../..', '@scope/../x',
        '@scope/.', '/tmp/x', '../tmp/x', '..\tmp\x', '@scope\pkg',
        '@scope/pkg/extra', '@scope//pkg', '@/pkg', '@scope/', '.', '..',
        '@scope', '@', '@@scope/package', '@scope/@package', '@scope/-package',
        '@scope/~package', '@./pkg', '@../pkg', '@scope/..', $long256
    )
    foreach ($token in $invalidPackageTokens) {
        $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'Install', '-PackageId', $token) -CallsFile $fwCalls
        $ok = ($r.Code -eq 2 -and
            (($r.Output -join ' ') -match 'FAILURE exit=2') -and
            ($r.StdErr -match 'FAILURE exit=2') -and $r.Calls.Count -eq 0)
        Assert-That $ok "unsafe PackageId [$token] exits 2 on stdout/stderr before any winget call"
    }
    foreach ($token in @('@scope/pkg', 'name+test', 'name:test', 'name~test', 'name@test', '.pkg', $long255)) {
        $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'Install', '-PackageId', $token) -CallsFile $fwCalls
        $ok = ($r.Code -eq 0 -and (($r.Output -join ' ') -match 'SUCCESS') -and
            -not $r.StdErr -and ($r.Calls -join "`n").Contains("winget install --id $token --exact"))
        Assert-That $ok "valid PackageId [$token] is preserved through the winget call"
    }
    foreach ($token in @('-y', '--purge', '~root', '../svc', '@scope/pkg', '..\svc', '.', '..',
        'name+test', 'name:test', 'name~test', 'name@test', 'approved@+:~', '@svc', '.svc', $long256)) {
        $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'UpgradeAll', '-CloseProcesses', $token) -CallsFile $fwCalls
        $ok = ($r.Code -eq 2 -and
            (($r.Output -join ' ') -match 'FAILURE exit=2') -and
            ($r.StdErr -match 'FAILURE exit=2') -and $r.Calls.Count -eq 0)
        Assert-That $ok "unsafe CloseProcesses token [$token] exits 2 before discovery or process handling"
    }
    foreach ($token in @('svc', 'name-test', 'name_test', 'name.test', 'Name123', $long255)) {
        $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'UpgradeAll', '-CloseProcesses', $token) -CallsFile $fwCalls
        $ok = ($r.Code -eq 0 -and (($r.Output -join ' ') -match 'SUCCESS') -and
            -not $r.StdErr -and ($r.Calls -join "`n").Contains('winget upgrade --all --include-unknown'))
        Assert-That $ok "valid CloseProcesses token [$token] is not silently skipped"
    }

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


    Write-Host "== runner: UpgradeAll blacklist (policy file) =="
    # The staged policy file lists package ids that must never be upgraded.
    # UpgradeAll pins each of them blocking for the run and removes exactly the
    # pins it created; a pin that cannot be applied refuses the upgrade.
    $policyFile = Join-Path $fwDir 'policy.txt'
    Set-Content -Path $policyFile -Value "7zip.7zip`n" -NoNewline
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'UpgradeAll', '-UpgradePolicyFile', $policyFile) -CallsFile $fwCalls
    Assert-That ($r.Code -eq 0) "blacklist: UpgradeAll exits 0 (was $($r.Code))"
    Assert-That ($r.Calls -contains 'winget pin add --id 7zip.7zip --blocking --disable-interactivity') 'blacklist: the excluded package is pinned blocking before the upgrade'
    Assert-That ($r.Calls -contains 'winget pin remove --id 7zip.7zip --disable-interactivity') 'blacklist: the pin is removed after the upgrade'
    $pinIdx = [array]::IndexOf($r.Calls, 'winget pin add --id 7zip.7zip --blocking --disable-interactivity')
    $upgradeIdx = -1
    for ($i = 0; $i -lt $r.Calls.Count; $i++) {
        if ($r.Calls[$i] -like 'winget upgrade --all*') { $upgradeIdx = $i; break }
    }
    Assert-That ($pinIdx -ge 0 -and $upgradeIdx -gt $pinIdx) 'blacklist: the pin is applied before winget upgrades anything'

    # an operator pin is left untouched and never released by the runner
    $env:FAKE_WINGET_PINNED = '7-Zip  7zip.7zip  24.08  winget'
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'UpgradeAll', '-UpgradePolicyFile', $policyFile) -CallsFile $fwCalls
    Remove-Item Env:FAKE_WINGET_PINNED -ErrorAction SilentlyContinue
    Assert-That ($r.Code -eq 0) "blacklist: an already pinned package still completes (was $($r.Code))"
    Assert-That (@($r.Calls | Where-Object { $_ -like 'winget pin add*' }).Count -eq 0) 'blacklist: an already pinned package is not pinned again'
    Assert-That (@($r.Calls | Where-Object { $_ -like 'winget pin remove*' }).Count -eq 0) 'blacklist: an operator pin is never released'

    # a failing pin must refuse the upgrade instead of upgrading the package
    Set-Content -Path $policyFile -Value "Fail.App`n" -NoNewline
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'UpgradeAll', '-UpgradePolicyFile', $policyFile) -CallsFile $fwCalls
    Assert-That ($r.Code -eq 1) "blacklist: a failed pin fails the action (was $($r.Code))"
    Assert-That (($r.Output -join ' ') -match 'blacklisted packages cannot be protected') 'blacklist: the refusal names the blacklist'
    Assert-That (@($r.Calls | Where-Object { $_ -like 'winget upgrade --all*' }).Count -eq 0) 'blacklist: nothing is upgraded when the pin fails'

    # a policy file that cannot be read fails closed before any winget call
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'UpgradeAll', '-UpgradePolicyFile', (Join-Path $fwDir 'missing/policy.txt')) -CallsFile $fwCalls
    Assert-That ($r.Code -eq 1) "blacklist: a missing policy file fails closed (was $($r.Code))"
    Assert-That (($r.Output -join ' ') -match 'policy file is not a regular file') 'blacklist: the missing policy file is named'
    Assert-That (@($r.Calls | Where-Object { $_ -like 'winget upgrade*' }).Count -eq 0) 'blacklist: a missing policy file blocks the upgrade'

    # other modes ignore the policy file entirely
    Set-Content -Path $policyFile -Value "7zip.7zip`n" -NoNewline
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'Install', '-PackageId', '7zip.7zip', '-UpgradePolicyFile', $policyFile) -CallsFile $fwCalls
    Assert-That ($r.Code -eq 0) "blacklist: Install ignores the policy file (was $($r.Code))"
    Assert-That (@($r.Calls | Where-Object { $_ -like 'winget pin*' }).Count -eq 0) 'blacklist: Install never pins anything'

    Write-Host "== runner: successful action invalidates the collector cache =="
    # The collector caches its payload for a day; after a successful change that
    # cache describes the pre-action machine, so the next inventory would keep
    # reporting the old version and the package would look upgradable forever.
    $cacheDir = Join-Path (Join-Path $fwDir 'OCSInventory') 'pkgmgr'
    New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
    $cacheFile = Join-Path $cacheDir 'last-scan.json'
    Set-Content -Path $cacheFile -Value '[]' -NoNewline
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'Upgrade', '-PackageId', '7zip.7zip') -CallsFile $fwCalls
    Assert-That ($r.Code -eq 0) "cache invalidation: Upgrade exits 0 (was $($r.Code))"
    Assert-That (-not (Test-Path -LiteralPath $cacheFile)) 'cache invalidation: successful Upgrade removed the cached scan'

    Set-Content -Path $cacheFile -Value '[]' -NoNewline
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'UpgradeAll') -CallsFile $fwCalls
    Assert-That ($r.Code -eq 0) "cache invalidation: UpgradeAll exits 0 (was $($r.Code))"
    Assert-That (-not (Test-Path -LiteralPath $cacheFile)) 'cache invalidation: UpgradeAll removed the cached scan'

    Set-Content -Path $cacheFile -Value '[]' -NoNewline
    $r = Invoke-RunnerFixture -RunnerArgs @('-Mode', 'Install', '-PackageId', 'Fail.App') -CallsFile $fwCalls
    Assert-That ($r.Code -ne 0) "cache invalidation: failing Install does not exit 0 (was $($r.Code))"
    Assert-That (Test-Path -LiteralPath $cacheFile) 'cache invalidation: failed action keeps the cached scan'

    $env:PATH = $savedPath
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $fwDir
} else {
    Write-Host "  (skipped: fake-winget runtime fixture needs a POSIX host)"
}

Write-Host "== quick scan script contract =="
# A silent command is reported by the deployment engine as "Unknown error: No
# output", which hid the real cause (machines without winget are usually older
# builds running an older Windows PowerShell). The scan script must therefore
# avoid version directives that abort it and must always say something.
$scanSource = Get-Content -LiteralPath $scan -Raw
Assert-That (-not ($scanSource -match '(?m)^\s*#requires')) 'quick scan: no #requires directive (an old PowerShell would refuse the whole script)'
Assert-That ($scanSource -match 'pkgmgr-scan: starting') 'quick scan: announces its start on stdout'
Assert-That ($scanSource -match 'pkgmgr-scan: failed:') 'quick scan: failure paths print a reason'
Assert-That ($scanSource -match 'ErrorDetails') 'quick scan: surfaces the server error body, not just "403 Unzulässig"'
Assert-That ($scanSource -match 'Test-PathSafe') 'quick scan: path probes cannot throw on a missing drive'

$scanDir = Join-Path ([System.IO.Path]::GetTempPath()) ("pkgmgr-scan-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $scanDir -Force | Out-Null
try {
    Copy-Item -LiteralPath $scan -Destination (Join-Path $scanDir 'pkgmgr-scan.ps1')
    # No collector next to the copy: the scan has to report that, not die silently.
    $scanOut = & (Join-Path $PSHOME (& { if ($IsWindows) { 'powershell.exe' } else { 'pwsh' } })) -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scanDir 'pkgmgr-scan.ps1') -Token 'deadbeef' 2>&1 | Out-String
    Assert-That ($scanOut -match 'pkgmgr-scan: starting') 'quick scan: prints the start line when run'
    Assert-That ($scanOut -match 'failed:') 'quick scan: a failing run prints why'
    if ($scanOut -notmatch 'failed:') { Write-Host "       $scanOut" -ForegroundColor Red }

    $noTokenOut = & (Join-Path $PSHOME (& { if ($IsWindows) { 'powershell.exe' } else { 'pwsh' } })) -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scanDir 'pkgmgr-scan.ps1') 2>&1 | Out-String
    Assert-That ($noTokenOut -match 'no scan token supplied') 'quick scan: refuses to run without a token'
}
finally {
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $scanDir
}

Write-Host "== inherited-ACL repair (fresh install) =="
# C:\ProgramData grants BUILTIN\Users create rights on subfolders, so a
# directory created by the deployment engine inherits a write ACE for
# S-1-5-32-545. The collectors used to refuse that ("unsafe write ACE for SID
# S-1-5-32-545") and reported no package data at all. They must repair the ACL
# instead, and only refuse a genuinely hostile directory.
$repoRoot = Split-Path -Parent $PSScriptRoot
$winScripts = @(
    'pkgmgr/backend/pkgmgr/scripts/win/winget-collector.ps1',
    'pkgmgr/backend/pkgmgr/scripts/win/pkgmgr-runner.ps1',
    'pkgmgr/backend/pkgmgr/scripts/win/brew-collector.ps1',
    'pkgmgr/backend/pkgmgr/scripts/win/bootstrap.ps1'
)
foreach ($relative in $winScripts) {
    $source = Get-Content -LiteralPath (Join-Path $repoRoot $relative) -Raw
    $leaf = Split-Path -Leaf $relative
    Assert-That ($source -match 'icacls') "$leaf hardens directories with icacls"
    Assert-That ($source -match '/inheritance:r') "$leaf drops inherited ACEs"
    # SIDs, not localized group names - this has to work on a German Windows
    Assert-That ($source -match '\*S-1-5-18') "$leaf grants SYSTEM by SID"
    Assert-That ($source -match '\*S-1-5-32-544') "$leaf grants Administrators by SID"
    Assert-That ($source -notmatch '/grant:r\s+"?(VORDEFINIERT|BUILTIN)') "$leaf never grants by group name"
}
foreach ($relative in @(
    'pkgmgr/backend/pkgmgr/scripts/win/winget-collector.ps1',
    'pkgmgr/backend/pkgmgr/scripts/win/pkgmgr-runner.ps1'
)) {
    $source = Get-Content -LiteralPath (Join-Path $repoRoot $relative) -Raw
    $leaf = Split-Path -Leaf $relative
    Assert-That ($source -match 'function Repair-SecureDirectoryAcl') "$leaf defines the ACL repair"
    Assert-That ($source -match 'function Get-SecureLogDirectory') "$leaf resolves a usable log directory"
    Assert-That ($source -match 'Get-SecureLogDirectory -Directory') "$leaf repairs before it gives up"
    Assert-That ($source -match 'and no hardened fallback') "$leaf explains the failure and how to fix it"
    Assert-That ($source -match 'icacls') "$leaf prints the exact fix command"
    # the current account keeps access when it is neither SYSTEM nor an admin
    Assert-That ($source -match '\$currentSid -notmatch') "$leaf keeps the scanning account's access"
}
$brewSource = Get-Content -LiteralPath (Join-Path $repoRoot 'pkgmgr/backend/pkgmgr/scripts/win/brew-collector.ps1') -Raw
Assert-That ($brewSource -match 'Repair-SecureDirectoryAcl -Path \$directory') 'the brew cache hardens its directory instead of skipping it'

if ($script:Failures -gt 0) {
    Write-Host "`n$($script:Passes) passed, $($script:Failures) failed" -ForegroundColor Red
    exit 1
}
Write-Host "`n$($script:Passes) passed, 0 failed"
Write-Host "All pkgmgr winget provider tests passed." -ForegroundColor Green
exit 0
