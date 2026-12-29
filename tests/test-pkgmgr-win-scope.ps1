$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$path = Join-Path $root 'pkgmgr/backend/pkgmgr/scripts/win/winget-collector.ps1'
$source = Get-Content -LiteralPath $path -Raw
# The slice starts at Resolve-NoTableMeaning so the helpers Invoke-WingetScan
# calls (table-header meaning, source-agreement probe) come along; starting at
# Get-WingetListProbe silently dropped them and the scan could not run.
$start = $source.IndexOf('function Resolve-NoTableMeaning')
if ($start -lt 0) { $start = $source.IndexOf('function Get-WingetListProbe') }
if ($start -lt 0) { $start = $source.IndexOf('function Invoke-WingetScan') }
$end = $source.IndexOf('function Test-CachePayload', $start)
if ($start -lt 0 -or $end -le $start) { throw 'Invoke-WingetScan not found' }
Invoke-Expression $source.Substring($start, $end - $start)

$passed = 0
$failed = 0
function Assert-That([bool]$Condition, [string]$Name) {
    if ($Condition) { $script:passed++; Write-Host "ok - $Name" }
    else { $script:failed++; Write-Host "FAIL - $Name" }
}
function Get-WingetVersion { return '1.0-test' }
function Write-Log { param([string]$Message, [string]$Level = 'Info') }
# Invoke-WingetScan probes the source agreements; the probe lives outside the
# sliced region, so stub it here (a real scan only needs the yes/no answer).
function Confirm-WingetSourceAgreements { return $true }
# Stubs for the locale-independent table detection the scan now relies on.
# The converters publish these script-scope flags; a stub must do the same or
# Invoke-WingetScan cannot tell "empty table" from "unparsed output".
$script:LastTableHeaderIndex = -1
$script:LastTableColumnsResolved = $false
$script:NoTableNoisePattern = 'No installed package|No package|no applicable|No available upgrade|already up.to.date'
$script:WingetSources = @('winget', 'msstore')
$script:NoAppsFoundCodes = @(0x8A15002B, -1978335189)
function Find-WingetTableHeader {
    param([string[]]$Lines)
    return 0
}
function Convert-WingetList {
    param([string[]]$Lines)
    $script:LastTableHeaderIndex = 0
    $script:LastTableColumnsResolved = $true
    return @([pscustomobject]@{ id = 'Test.Package'; name = 'Test Package'; version = '1.0'; source = 'winget' })
}
function Convert-WingetUpgrade {
    param([string[]]$Lines)
    $script:LastTableHeaderIndex = -1
    $script:LastTableColumnsResolved = $false
    return @()
}
function Test-PackageToken { param([string]$Token) return $true }
function Invoke-WingetCapture {
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    if ($WingetArgs -contains 'upgrade') {
        return @{ Code = 0; Output = @('No available upgrade') }
    }
    return @{ Code = 0; Output = @('Name Id Version') }
}
function Get-WingetScopeMap {
    return @{ Map = @{}; Complete = $false; Conflict = $true }
}

$scan = Invoke-WingetScan
Assert-That ($scan.pm_available) 'scope ambiguity does not mark winget unavailable'
Assert-That ([string]::IsNullOrEmpty($scan.error)) 'scope ambiguity does not become an inventory error'
Assert-That (-not $scan.partial) 'scope ambiguity does not block a complete package scan'
Assert-That ($scan.installed.Count -eq 1) 'valid package rows survive scope ambiguity'
Assert-That ($scan.scopeMap.Count -eq 0) 'missing scope map degrades to unknown metadata'

Write-Host "`n$passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
