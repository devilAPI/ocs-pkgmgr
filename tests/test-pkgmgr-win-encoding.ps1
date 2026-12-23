$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$passed = 0
$failed = 0
function Assert-That([bool]$Condition, [string]$Name) {
    if ($Condition) { $script:passed++; Write-Host "ok - $Name" }
    else { $script:failed++; Write-Host "FAIL - $Name" }
}

foreach ($name in @('brew-collector.ps1', 'brew-runner.ps1', 'pkgmgr-collector.ps1')) {
    $path = Join-Path $root "pkgmgr/backend/pkgmgr/scripts/win/$name"
    $source = Get-Content -LiteralPath $path -Raw
    $start = $source.IndexOf('function ConvertTo-TextFromBoundedBuffer')
    $end = $source.IndexOf('function Read-BoundedLines', $start)
    Assert-That ($start -ge 0 -and $end -gt $start) "$name exposes the bounded text decoder"
    if ($start -lt 0 -or $end -le $start) { continue }
    Invoke-Expression $source.Substring($start, $end - $start)

    $expected = "WSL error`r`nsecond line"
    $wide = [System.Text.Encoding]::Unicode.GetBytes($expected)
    $decoded = ConvertTo-TextFromBoundedBuffer -Buffer $wide -Count $wide.Length
    Assert-That ($decoded -eq $expected -and $decoded.IndexOf([char]0) -lt 0) "$name decodes BOM-less UTF-16LE"

    $withBom = [byte[]]@(255, 254) + $wide
    $decoded = ConvertTo-TextFromBoundedBuffer -Buffer $withBom -Count $withBom.Length
    Assert-That ($decoded -eq $expected) "$name decodes UTF-16LE with BOM"

    $utf8 = [System.Text.Encoding]::UTF8.GetBytes('plain UTF-8')
    $decoded = ConvertTo-TextFromBoundedBuffer -Buffer $utf8 -Count $utf8.Length
    Assert-That ($decoded -eq 'plain UTF-8') "$name preserves UTF-8"

    $bigEndian = [System.Text.Encoding]::BigEndianUnicode.GetBytes($expected)
    $beBom = [byte[]]@(254, 255) + $bigEndian
    $decoded = ConvertTo-TextFromBoundedBuffer -Buffer $beBom -Count $beBom.Length
    Assert-That ($decoded -eq $expected) "$name decodes UTF-16BE with BOM"
}

Write-Host "`n$passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
