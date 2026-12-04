Describe 'Offline end-to-end flow' {
    It 'rejects a missing cohort map before creating output' {
        $root = Split-Path -Parent $PSScriptRoot
        $output = Join-Path $TestDrive 'preflight-output'
        {
            & (Join-Path $root 'scripts/Invoke-PasskeyRolloutAnalyzer.ps1') `
                -FromJson (Join-Path $root 'samples/sample-evidence.json') `
                -CohortMapPath (Join-Path $TestDrive 'missing-cohorts.json') `
                -OutputRoot $output -NoOpen
        } | Should -Throw '*Cohort map not found*'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    It 'generates the complete evidence package' {
        $root = Split-Path -Parent $PSScriptRoot
        $output = Join-Path $TestDrive 'output'
        & (Join-Path $root 'scripts/Invoke-PasskeyRolloutAnalyzer.ps1') `
            -FromJson (Join-Path $root 'samples/sample-evidence.json') `
            -OutputRoot $output -NoOpen
        $snapshot = Get-ChildItem -LiteralPath $output -Directory | Select-Object -First 1
        (Join-Path $snapshot.FullName 'raw/evidence.json') | Should -Exist
        (Join-Path $snapshot.FullName 'analysis/analysis.json') | Should -Exist
        (Join-Path $snapshot.FullName 'report/summary.json') | Should -Exist
        (Join-Path $snapshot.FullName 'visual/index.html') | Should -Exist
        (Join-Path $snapshot.FullName 'manifest.json') | Should -Exist

        & (Join-Path $root 'scripts/Export-PraSafeBundle.ps1') -SnapshotPath $snapshot.FullName
        $safeJson = Get-Content -LiteralPath (Join-Path $snapshot.FullName 'safe/passkey-rollout-safe.json') -Raw
        $safeJson | Should -Not -Match 'sample-tenant'
        $safe = $safeJson | ConvertFrom-Json -Depth 30
        $safe.executive.activeSeries.Count | Should -BeGreaterThan 20
        $safe.executive.allSeries.Count | Should -BeGreaterThan 20
        & (Join-Path $root 'scripts/Test-PraManifest.ps1') -SnapshotPath $snapshot.FullName
    }
}

