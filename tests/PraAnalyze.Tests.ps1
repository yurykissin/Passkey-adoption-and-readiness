BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    $modules = Join-Path $script:Root 'scripts/modules'
    Import-Module (Join-Path $modules 'PraCommon.psm1') -Force
    Import-Module (Join-Path $modules 'PraAnalyze.psm1') -Force
    $script:Evidence = Get-Content -LiteralPath (Join-Path $script:Root 'samples/sample-evidence.json') -Raw | ConvertFrom-Json -Depth 30
    $script:Analysis = New-PraAnalysis -Evidence $script:Evidence
}

Describe 'New-PraAnalysis' {
    It 'calculates active-user adoption from current method state' {
        $script:Analysis.summary.activeUsers | Should -Be 5
        $script:Analysis.summary.activeWithPasskey | Should -Be 3
        $script:Analysis.summary.activeAdoption | Should -Be 60.0
    }

    It 'finds passkey holders who still receive SMS by application' {
        $field = @($script:Analysis.applications | Where-Object appId -eq 'app-a')[0]
        $field.smsOpportunityUsers | Should -Be 2
        $field.passkeyShare | Should -Be 7.9
    }

    It 'identifies password-change risk policies' {
        @($script:Analysis.riskPolicies | Where-Object passwordChange).Count | Should -Be 1
    }

    It 'preserves interpretation limitations' {
        ($script:Analysis.limitations -join ' ') | Should -Match 'CorrelationId'
    }

    It 'builds an executive rollout series from current method creation dates' {
        $script:Analysis.executive.activeSeries.Count | Should -BeGreaterThan 20
        $latest = @($script:Analysis.executive.activeSeries)[-1]
        $latest.registered | Should -Be 3
        $latest.remaining | Should -Be 2
        $latest.adoption | Should -Be 60.0
        $script:Analysis.summary.usersToTarget | Should -Be 2
    }

    It 'summarizes sign-in experience without overstating coverage' {
        $script:Analysis.summary.failedInteractiveRate | Should -Be 10.0
        $script:Analysis.summary.medianSignInDurationMs | Should -Be 420
        $script:Analysis.summary.usersWithCaNotAppliedSignIns | Should -Be 9
        $script:Analysis.summary.noMfaEvidenceRate | Should -Be 20.0
    }

    It 'builds complete analyses for automatically discovered workforce groups' {
        $script:Analysis.workforceGroups.Count | Should -Be 4
        $core = @($script:Analysis.workforceGroups | Where-Object id -eq 'g1')[0]
        $core.analysis.summary.activeUsers | Should -Be 3
        $core.analysis.summary.activeWithPasskey | Should -Be 2
        $core.analysis.summary.activeAdoption | Should -Be 66.7
        $core.analysis.summary.failedInteractiveSignIns | Should -Be 40
        $core.analysis.applications.Count | Should -Be 1
        $core.analysis.applications[0].appDisplayName | Should -Be 'Field Operations'
        $single = @($script:Analysis.workforceGroups | Where-Object id -eq 'g4')[0]
        $single.analysis.summary.enabledUsers | Should -Be 0
    }
}

