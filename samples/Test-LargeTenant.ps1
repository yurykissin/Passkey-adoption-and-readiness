[CmdletBinding()]
param(
    [ValidateRange(100000,500000)][int]$Users = 120000,
    [ValidateRange(1,99)][int]$AdoptionPercent = 62
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$modules = Join-Path $root 'scripts/modules'
Import-Module (Join-Path $modules 'PraCommon.psm1') -Force
Import-Module (Join-Path $modules 'PraAnalyze.psm1') -Force

$activeUsers = [math]::Floor($Users * 0.82)
$occasionalUsers = $Users - $activeUsers
$passkeyUsers = [math]::Floor($Users * $AdoptionPercent / 100)
$collected = [datetime]'2026-12-03T20:00:00Z'

Write-Host "Building synthetic evidence for $Users users..." -ForegroundColor Cyan
$directory = [System.Collections.Generic.List[object]]::new($Users)
$activity = [System.Collections.Generic.List[object]]::new($Users)
$methods = [System.Collections.Generic.List[object]]::new($passkeyUsers)
$memberships = [System.Collections.Generic.List[object]]::new($Users)
$experience = [System.Collections.Generic.List[object]]::new($Users)
$methodUsage = [System.Collections.Generic.List[object]]::new($Users)
$groupCount = 100
$groupCatalog = 1..$groupCount | ForEach-Object {
    [pscustomobject]@{ id="group-$_"; displayName="Workforce group $_"; memberCount=[math]::Ceiling($Users/$groupCount) }
}

for ($i = 1; $i -le $Users; $i++) {
    $id = 'user-{0:d6}' -f $i
    $directory.Add([pscustomobject]@{ id=$id; accountEnabled=$true; userType='Member' })
    $activity.Add([pscustomobject]@{
        UserId=$id
        SuccessfulSignIns=if ($i -le $activeUsers) { 25 } else { 3 }
    })
    $groupNumber=(($i-1)%$groupCount)+1
    $memberships.Add([pscustomobject]@{
        cohort="Workforce group $groupNumber"
        groupId="group-$groupNumber"
        userId=$id
    })
    $experience.Add([pscustomobject]@{
        UserId=$id
        InteractiveEvents=25
        SuccessfulInteractive=24
        FailedInteractive=1
        DurationSamples=0
        DurationTotalMs=0
        CaNotAppliedSuccess=1
        NoMfaEvidenceSuccess=2
    })
    $methodUsage.Add([pscustomobject]@{
        UserId=$id
        AuthenticationMethod=if ($i -le $passkeyUsers) { 'FIDO2 security key' } else { 'Password' }
        SignIns30=8
        SignIns60=16
        SignIns90=24
    })
    if ($i -le $passkeyUsers) {
        $daysAgo = $i % 180
        $methods.Add([pscustomobject]@{
            userId=$id
            id="method-$i"
            createdDateTime=$collected.AddDays(-$daysAgo).ToString('o')
            passkeyType=if ($i % 2) { 'synced' } else { 'deviceBound' }
        })
    }
}

$apps = 1..100 | ForEach-Object {
    [pscustomobject]@{
        AppId="app-$_"
        AppDisplayName="Application $_"
        Sessions=500000-($_*1000)
        PasskeySessions=300000-($_*500)
        SmsSessions=80000-($_*300)
        PasswordSessions=100000-($_*350)
        Users=60000-($_*100)
        PasskeyUsers=40000-($_*80)
        SmsUsers=15000-($_*50)
    }
}

$evidence = [ordered]@{
    collectedUtc=$collected.ToString('o')
    tenant=@{ id='synthetic-large-tenant' }
    collection=@{ days=180; fullPasskeyScan=$true; logAnalyticsSkipped=$false }
    users=@($directory)
    registrationDetails=@()
    fido2Methods=@($methods)
    cohortMembership=@($memberships)
    workforceGroups=@($groupCatalog)
    conditionalAccessPolicies=@()
    authenticationMethodsPolicy=@{}
    fido2Configuration=@{}
    riskyUsers=@()
    logAnalytics=@{
        authenticationMethodUsage=@(
            [pscustomobject]@{ AuthenticationMethod='FIDO2 security key'; SignIns30=$passkeyUsers*8; SignIns60=$passkeyUsers*16; SignIns90=$passkeyUsers*24 },
            [pscustomobject]@{ AuthenticationMethod='Password'; SignIns30=($Users-$passkeyUsers)*8; SignIns60=($Users-$passkeyUsers)*16; SignIns90=($Users-$passkeyUsers)*24 }
        )
        userAuthenticationMethodUsage=@($methodUsage)
        userActivity=@($activity)
        appUsage=@($apps)
        failureSummary=@()
        blockedUsers=@()
        registrationEvents=@()
        riskSummary=@()
        nonInteractiveFailures=@()
        userAppUsage=@()
        userFailureSummary=@()
        userSignInExperience=@($experience)
        userRegistrationEvents=@()
        userRiskSummary=@()
        userNonInteractiveFailures=@()
    }
}

$watch = [Diagnostics.Stopwatch]::StartNew()
$analysis = New-PraAnalysis -Evidence $evidence
$watch.Stop()

if ($analysis.summary.allUsers -ne $Users) { throw "Expected $Users measured users." }
if ($analysis.summary.currentPasskeyHolders -ne $passkeyUsers) { throw "Expected $passkeyUsers passkey holders." }
if ($analysis.applications.Count -ne 100) { throw 'Expected 100 application aggregates.' }
if ($analysis.executive.activeSeries.Count -lt 20) { throw 'Executive trend was not generated.' }
if ($analysis.workforceGroups.Count -ne $groupCount) { throw "Expected $groupCount workforce group analyses." }
if ($analysis.workforceGroups[0].analysis.summary.interactiveSignInEvents -le 0) { throw 'Scoped sign-in metrics were not generated.' }
if ($analysis.signInMethods.periods[0].signIns -ne $Users*8) { throw 'Organization sign-in method counts are incorrect.' }
if ($analysis.workforceGroups[0].analysis.signInMethods.periods[2].signIns -ne $analysis.workforceGroups[0].memberCount*24) {
    throw 'Scoped sign-in method counts are incorrect.'
}

Write-Host ("Large-tenant analysis passed: {0:n0} users, {1:n0} passkey holders, {2:n1}s." -f `
    $Users,$passkeyUsers,$watch.Elapsed.TotalSeconds) -ForegroundColor Green

