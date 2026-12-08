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

    It 'matches adoption KPIs, group rollups and timelines in fast bulk mode without fido2Methods' {
        $bulkEvidence = $script:Evidence | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30
        $bulkEvidence.collection | Add-Member -NotePropertyName passkeyInventoryMode -NotePropertyValue 'bulk' -Force
        $bulkEvidence.fido2Methods = @()
        $bulkEvidence.logAnalytics | Add-Member -NotePropertyName userPasskeyRegistrations -NotePropertyValue @(
            [pscustomobject]@{ UserId = 'u1'; FirstPasskeyRegistration = '2026-01-10T00:00:00Z' },
            [pscustomobject]@{ UserId = 'u2'; FirstPasskeyRegistration = '2026-02-15T00:00:00Z' },
            [pscustomobject]@{ UserId = 'u4'; FirstPasskeyRegistration = '2026-03-20T00:00:00Z' },
            [pscustomobject]@{ UserId = 'u6'; FirstPasskeyRegistration = '2026-04-01T00:00:00Z' }
        ) -Force

        $bulk = New-PraAnalysis -Evidence $bulkEvidence
        $bulk.summary.activeUsers | Should -Be $script:Analysis.summary.activeUsers
        $bulk.summary.activeWithPasskey | Should -Be $script:Analysis.summary.activeWithPasskey
        $bulk.summary.activeAdoption | Should -Be $script:Analysis.summary.activeAdoption
        $bulk.summary.currentPasskeyHolders | Should -Be $script:Analysis.summary.currentPasskeyHolders
        $bulk.summary.registeredLast30Days | Should -Be $script:Analysis.summary.registeredLast30Days
        @($bulk.applications | Where-Object appId -eq 'app-a')[0].smsOpportunityUsers | Should -Be 2
        @($bulk.executive.activeSeries)[-1].registered | Should -Be @($script:Analysis.executive.activeSeries)[-1].registered
        $bulk.executive.seriesSource | Should -Match 'Bulk registration report'
        ($bulk.limitations -join ' ') | Should -Match 'skipping per-user FIDO2 Graph calls'

        $coreGroup = @($bulk.workforceGroups | Where-Object id -eq 'g1')[0]
        $coreGroup.analysis.summary.activeWithPasskey | Should -Be 2
        $coreGroup.analysis.summary.activeAdoption | Should -Be 66.7
    }

    It 'treats pre-window passkey holders adding another key as baseline rather than new adopters in bulk mode' {
        $bulkEvidence = $script:Evidence | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30
        $bulkEvidence.collection | Add-Member -NotePropertyName passkeyInventoryMode -NotePropertyValue 'bulk' -Force
        $bulkEvidence.fido2Methods = @()
        foreach ($row in $bulkEvidence.logAnalytics.userActivity) {
            if ($row.UserId -eq 'u4') {
                $row | Add-Member -NotePropertyName FirstPasskeySignIn -NotePropertyValue '2026-01-05T00:00:00Z' -Force
            }
        }
        $bulkEvidence.logAnalytics | Add-Member -NotePropertyName userPasskeyRegistrations -NotePropertyValue @(
            [pscustomobject]@{ UserId = 'u4'; FirstPasskeyRegistration = '2026-04-12T00:00:00Z' }
        ) -Force

        $bulk = New-PraAnalysis -Evidence $bulkEvidence -SkipWorkforceGroups
        $bulk.summary.registeredLast7Days | Should -Be 0
        $bulk.summary.registeredLast30Days | Should -Be 0
        $bulk.executive.activeSeries[0].registered | Should -Be $bulk.summary.activeWithPasskey
    }
}

