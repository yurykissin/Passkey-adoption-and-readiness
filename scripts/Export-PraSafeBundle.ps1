[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SnapshotPath,
    [string]$OutputPath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$snapshot = (Resolve-Path -LiteralPath $SnapshotPath).Path
$analysisPath = Join-Path $snapshot 'analysis/analysis.json'
if (-not (Test-Path -LiteralPath $analysisPath)) { throw "Missing $analysisPath" }
$analysis = Get-Content -LiteralPath $analysisPath -Raw | ConvertFrom-Json -Depth 30
$safeSummary = [ordered]@{}
foreach ($property in $analysis.summary.PSObject.Properties) {
    if ($property.Name -notin 'tenantId') { $safeSummary[$property.Name] = $property.Value }
}
$safe = [ordered]@{
    schemaVersion = 1
    generatedUtc = $analysis.summary.generatedUtc
    sensitivity = 'Aggregate review artifact. Treat as confidential.'
    summary = $safeSummary
    cohorts = @($analysis.cohorts)
    applications = @($analysis.applications | ForEach-Object {
        [ordered]@{
            applicationAlias = 'app-' + ([array]::IndexOf(@($analysis.applications), $_) + 1).ToString('000')
            sessions = $_.sessions
            passkeySessions = $_.passkeySessions
            smsSessions = $_.smsSessions
            passkeyShare = $_.passkeyShare
            smsOpportunityUsers = $_.smsOpportunityUsers
        }
    })
    failureCodes = @($analysis.failureCodes)
    riskPolicies = @($analysis.riskPolicies | ForEach-Object {
        [ordered]@{
            state = $_.state
            userRiskLevels = $_.userRiskLevels
            controls = $_.controls
            passwordChange = $_.passwordChange
            riskRemediation = $_.riskRemediation
        }
    })
    executive = $analysis.executive
    trend = @($analysis.trend)
    limitations = @($analysis.limitations)
}
if (-not $OutputPath) { $OutputPath = Join-Path $snapshot 'safe/passkey-rollout-safe.json' }
$safe | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $OutputPath -Encoding utf8
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'modules/PraCommon.psm1') -Force
$versionPath = Join-Path $root 'VERSION'
$version = if (Test-Path -LiteralPath $versionPath) { (Get-Content -LiteralPath $versionPath -Raw).Trim() } else { 'unknown' }
New-PraManifest -Snapshot $snapshot -Version $version | Out-Null
Write-Host "Safe aggregate bundle: $OutputPath" -ForegroundColor Green

