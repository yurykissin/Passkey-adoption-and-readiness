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

    It 'counts configured user-method registrations rather than mutually exclusive users' {
        $inventory = $script:Analysis.configuredAuthMethods
        $inventory.reportedUsers | Should -Be 7
        $inventory.registrations | Should -Be 7
        $phone = @($inventory.methods | Where-Object method -eq 'mobilePhone')[0]
        $phone.users | Should -Be 3
        $phone.share | Should -Be 42.9
    }

    It 'deduplicates registrations and excludes disabled and out-of-scope accounts' {
        $evidence = $script:Evidence | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30
        $evidence.registrationDetails += @(
            [pscustomobject]@{ id='u1'; methodsRegistered=@('mobilePhone','mobilePhone') },
            [pscustomobject]@{ id='u8'; methodsRegistered=@('email') },
            [pscustomobject]@{ id='unknown'; methodsRegistered=@('email') }
        )
        $inventory = (New-PraAnalysis -Evidence $evidence -SkipWorkforceGroups).configuredAuthMethods
        $inventory.reportedUsers | Should -Be 7
        $inventory.registrations | Should -Be 7
        @($inventory.methods | Where-Object method -eq 'email').Count | Should -Be 0
    }

    It 'distinguishes missing registration evidence from accounts with no methods' {
        $evidence = $script:Evidence | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30
        $evidence.registrationDetails = @()
        $missing = (New-PraAnalysis -Evidence $evidence -SkipWorkforceGroups).configuredAuthMethods
        $missing.reportedUsers | Should -Be 0
        $missing.methods.Count | Should -Be 0
        $evidence.registrationDetails = @([pscustomobject]@{ id='u7'; methodsRegistered=@() })
        $empty = (New-PraAnalysis -Evidence $evidence -SkipWorkforceGroups).configuredAuthMethods
        $empty.reportedUsers | Should -Be 1
        $empty.registrations | Should -Be 0
        $empty.methods.Count | Should -Be 0
    }

    It 'builds distinct 30 60 and 90 day sign-in method distributions from recorded events' {
        $periods = $script:Analysis.signInMethods.periods
        $script:Analysis.signInMethods.available | Should -BeTrue
        $periods[0].signIns | Should -Be 245
        $periods[1].signIns | Should -Be 430
        $periods[2].signIns | Should -Be 665
        foreach ($period in $periods) {
            $period.available | Should -BeTrue
            ($period.methods | Measure-Object signIns -Sum).Sum | Should -Be $period.signIns
        }
        $periods[0].methods[0].share | Should -Be 49.0
        @($periods[0].methods | Where-Object method -eq 'Not recorded')[0].signIns | Should -Be 5
    }

    It 'does not present partial collection windows as full reporting periods' {
        $evidence = $script:Evidence | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30
        $evidence.collection.days = 45
        $usage = (New-PraAnalysis -Evidence $evidence -SkipWorkforceGroups).signInMethods
        $usage.periods[0].available | Should -BeTrue
        $usage.periods[1].available | Should -BeFalse
        $usage.periods[2].available | Should -BeFalse
    }

    It 'never infers actual sign-in method usage from configured registrations' {
        $evidence = $script:Evidence | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30
        $evidence.logAnalytics.PSObject.Properties.Remove('authenticationMethodUsage')
        $usage = (New-PraAnalysis -Evidence $evidence -SkipWorkforceGroups).signInMethods
        $usage.available | Should -BeFalse
        @($usage.periods | Where-Object available).Count | Should -Be 0
        ($usage.periods | Measure-Object signIns -Sum).Sum | Should -Be 0
    }

    It 'builds complete analyses for automatically discovered workforce groups' {
        $script:Analysis.workforceGroups.Count | Should -Be 4
        $core = @($script:Analysis.workforceGroups | Where-Object id -eq 'g1')[0]
        $core.analysis.summary.activeUsers | Should -Be 3
        $core.analysis.summary.activeWithPasskey | Should -Be 2
        $core.analysis.summary.activeAdoption | Should -Be 66.7
        $core.analysis.configuredAuthMethods.reportedUsers | Should -Be 3
        $core.analysis.configuredAuthMethods.registrations | Should -Be 4
        @($core.analysis.configuredAuthMethods.methods | Where-Object method -eq 'mobilePhone')[0].users | Should -Be 2
        $core.analysis.signInMethods.periods[0].signIns | Should -Be 140
        $core.analysis.signInMethods.periods[1].signIns | Should -Be 250
        $core.analysis.signInMethods.periods[2].signIns | Should -Be 390
        @($core.analysis.signInMethods.periods[0].methods | Where-Object method -eq 'FIDO2 security key')[0].signIns | Should -Be 70
        $core.analysis.summary.failedInteractiveSignIns | Should -Be 40
        $core.analysis.applications.Count | Should -Be 1
        $core.analysis.applications[0].appDisplayName | Should -Be 'Field Operations'
        $single = @($script:Analysis.workforceGroups | Where-Object id -eq 'g4')[0]
        $single.analysis.summary.enabledUsers | Should -Be 0
        $single.analysis.configuredAuthMethods.reportedUsers | Should -Be 0
        $single.analysis.signInMethods.available | Should -BeFalse
    }
}

