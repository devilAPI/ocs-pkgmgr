#requires -Version 5.1
<#
.SYNOPSIS
    pkgmgr quick scan - refresh package data without a full inventory.

.DESCRIPTION
    Runs the staged pkgmgr collector (winget + WSL2 brew) and POSTs the rows to
    <ocs-server>/pkgmgr/scan/ together with this machine's name and agent
    serial.  The server ingests them exactly as it would ingest an inventory
    section, so installed packages, pending upgrades and the "last scan" time
    refresh without a reboot and without a full inventory run.

.PARAMETER Token
    The pkgmgr scan token (PkgSettings.quick_scan_token).  It is passed on the
    action command line by the deployment package, never written to disk here.

.PARAMETER ServerUrl
    Optional override of the OCS server URL.  Default: the URL in the local
    agent configuration.

.NOTES
    Exit codes: 0 ok / scan posted, 1 scan or post failed, 124 collector
    timeout.  Always writes one summary line to stdout so the deployment engine
    records an output instead of "No output".
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)][string]$Token,
    [Parameter(Mandatory = $false)][string]$ServerUrl,
    [Parameter(Mandatory = $false)][int]$TimeoutSeconds = 600
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$collector = Join-Path $scriptDir 'pkgmgr-collector.ps1'
$agentDirs = @(
    (Join-Path $env:ProgramData 'OCSInventory-Agent'),
    'C:\ProgramData\OCSInventory-Agent'
) | Select-Object -Unique

function Get-JsonField([string]$Path, [string]$Name) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $data = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    }
    catch { return '' }
    if ($null -eq $data) { return '' }
    $value = $data.$Name
    if ($null -eq $value) { return '' }
    return [string]$value
}

function Find-First([string]$Leaf) {
    foreach ($dir in $agentDirs) {
        $candidate = Join-Path $dir $Leaf
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return ''
}

if (-not $Token) {
    $Token = $env:PKGMGR_SCAN_TOKEN
}
if (-not $Token) {
    Write-Output 'pkgmgr-scan: no scan token supplied; refusing to run'
    exit 1
}

if (-not (Test-Path -LiteralPath $collector)) {
    Write-Output "pkgmgr-scan: collector not found at $collector - run the pkgmgr bootstrap package first"
    exit 1
}

if (-not $ServerUrl) {
    $configPath = Find-First 'config.json'
    if ($configPath) {
        $ServerUrl = Get-JsonField $configPath 'url'
    }
}
if (-not $ServerUrl) {
    Write-Output 'pkgmgr-scan: no OCS server URL found in the agent configuration'
    exit 1
}
$endpoint = ($ServerUrl.TrimEnd('/')) + '/pkgmgr/scan/'

$serialPath = Find-First 'serialNumber.json'
$serial = if ($serialPath) { Get-JsonField $serialPath 'serial' } else { '' }
$machineName = $env:COMPUTERNAME
if (-not $machineName) { $machineName = $env:HOSTNAME }
if (-not $machineName) {
    Write-Output 'pkgmgr-scan: cannot determine this machine name'
    exit 1
}

$collectorOut = ''
try {
    $collectorOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $collector 2>&1 |
        Out-String -Width 4096
}
catch {
    Write-Output ("pkgmgr-scan: collector failed: {0}" -f $_.Exception.Message)
    exit 1
}
$collectorText = ($collectorOut | Out-String).Trim()
$rows = $null
try {
    $rows = $collectorText | ConvertFrom-Json
}
catch {
    $head = $collectorText
    if ($head.Length -gt 300) { $head = $head.Substring(0, 300) }
    Write-Output ("pkgmgr-scan: collector did not return JSON: {0}" -f $head)
    exit 1
}
if ($null -eq $rows) { $rows = @() }
$rowCount = @($rows).Count

$payload = @{
    name   = $machineName
    serial = $serial
    rows   = @($rows)
} | ConvertTo-Json -Depth 6 -Compress

try {
    $response = Invoke-WebRequest -UseBasicParsing -Method Post -Uri $endpoint `
        -ContentType 'application/json' -TimeoutSec $TimeoutSeconds `
        -Headers @{ 'X-PkgMgr-Scan-Token' = $Token } -Body $payload
}
catch {
    $status = ''
    if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
        $status = [int]$_.Exception.Response.StatusCode
    }
    Write-Output ("pkgmgr-scan: POST {0} failed (status {1}): {2}" -f $endpoint, $status, $_.Exception.Message)
    exit 1
}

$body = ''
try { $body = $response.Content } catch { $body = '' }
if ($body.Length -gt 300) { $body = $body.Substring(0, 300) }
Write-Output ("pkgmgr-scan: posted {0} row(s) to {1} -> {2}" -f $rowCount, $endpoint, $body)
exit 0
