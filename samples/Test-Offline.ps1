$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$testOutput = Join-Path ([IO.Path]::GetTempPath()) ('pra-offline-' + [guid]::NewGuid().ToString('N'))
try {
    & (Join-Path $root 'scripts/Invoke-PasskeyRolloutAnalyzer.ps1') `
        -FromJson (Join-Path $PSScriptRoot 'sample-evidence.json') `
        -OutputRoot $testOutput -NoOpen
    $snapshot = Get-ChildItem -LiteralPath $testOutput -Directory | Select-Object -First 1
    $summary = Get-Content -LiteralPath (Join-Path $snapshot.FullName 'report/summary.json') -Raw | ConvertFrom-Json
    if ($summary.activeUsers -ne 5) { throw "Expected 5 active users, got $($summary.activeUsers)." }
    if ($summary.activeWithPasskey -ne 3) { throw "Expected 3 active passkey users, got $($summary.activeWithPasskey)." }
    if ($summary.activeAdoption -ne 60.0) { throw "Expected 60.0% active adoption, got $($summary.activeAdoption)." }
    if (-not (Test-Path -LiteralPath (Join-Path $snapshot.FullName 'visual/index.html'))) { throw 'HTML report missing.' }
    if (-not (Test-Path -LiteralPath (Join-Path $snapshot.FullName 'manifest.json'))) { throw 'Manifest missing.' }
    Write-Host "Offline end-to-end test passed: $($snapshot.FullName)" -ForegroundColor Green
}
finally {
    if (Test-Path -LiteralPath $testOutput) { Remove-Item -LiteralPath $testOutput -Recurse -Force }
}

