<#
.SYNOPSIS
    Read-only Microsoft Entra passkey rollout collection, deterministic analysis
    and self-contained HTML reporting.

.DESCRIPTION
    Collects current users, authentication-method registration data, current
    FIDO2/passkey methods, Conditional Access and authentication-method policy
    from Microsoft Graph. Optionally queries Azure Monitor Log Analytics for
    active-user cohorts, app-level passkey/SMS usage, failure codes, registration
    events and risk summaries. Automatically discovers Entra groups and builds
    complete offline group-filtered analyses. All tenant calls are reads.

.PARAMETER WorkspaceId
    Log Analytics workspace customer ID. Required unless -SkipLogAnalytics.

.PARAMETER CohortMapPath
    Optional JSON providing custom display names for discovered Entra groups.

.PARAMETER FromJson
    Fully offline mode. Load a previously collected evidence JSON file.

.PARAMETER FullPasskeyScan
    Query current FIDO2 methods for every enabled user. By default the tenant
    registration report screens candidates, which is much faster but can lag.

.EXAMPLE
    pwsh ./scripts/Invoke-PasskeyRolloutAnalyzer.ps1 -WorkspaceId <workspace-id>

.EXAMPLE
    pwsh ./scripts/Invoke-PasskeyRolloutAnalyzer.ps1 -FromJson ./samples/sample-evidence.json -NoOpen
#>
[CmdletBinding(DefaultParameterSetName='Interactive')]
param(
    [string]$OutputRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'output'),
    [string]$WorkspaceId,
    [ValidateRange(1,730)][int]$Days = 180,
    [string]$CohortMapPath,
    [switch]$FullPasskeyScan,
    [switch]$SkipLogAnalytics,
    [switch]$UseDeviceCode,
    [switch]$NoOpen,

    [Parameter(Mandatory, ParameterSetName='Offline')][string]$FromJson,

    [Parameter(ParameterSetName='Interactive')]
    [Parameter(Mandatory, ParameterSetName='AppCert')]
    [Parameter(Mandatory, ParameterSetName='AppSecret')]
    [string]$TenantId,
    [Parameter(Mandatory, ParameterSetName='AppCert')]
    [Parameter(Mandatory, ParameterSetName='AppSecret')]
    [string]$ClientId,
    [Parameter(Mandatory, ParameterSetName='AppCert')][string]$CertificateThumbprint,
    [Parameter(Mandatory, ParameterSetName='AppSecret')][securestring]$ClientSecret
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$modules = Join-Path $PSScriptRoot 'modules'
Import-Module (Join-Path $modules 'PraCommon.psm1') -Force
Import-Module (Join-Path $modules 'PraQueries.psm1') -Force
Import-Module (Join-Path $modules 'PraCollect.psm1') -Force
Import-Module (Join-Path $modules 'PraAnalyze.psm1') -Force
Import-Module (Join-Path $modules 'PraReport.psm1') -Force

# Local input validation happens before output allocation or authentication.
if ($PSCmdlet.ParameterSetName -eq 'Offline') {
    if (-not (Test-Path -LiteralPath $FromJson -PathType Leaf)) {
        throw "Offline evidence file not found: $FromJson"
    }
    $FromJson = (Resolve-Path -LiteralPath $FromJson).Path
}
elseif (-not $SkipLogAnalytics -and -not $WorkspaceId) {
    throw 'WorkspaceId is required for a full run. Use -SkipLogAnalytics for a current-state-only report.'
}
if ($CohortMapPath) {
    if (-not (Test-Path -LiteralPath $CohortMapPath -PathType Leaf)) {
        throw "Cohort map not found: $CohortMapPath. Omit -CohortMapPath, or copy samples/cohorts.json and replace every sample group ID."
    }
    $CohortMapPath = (Resolve-Path -LiteralPath $CohortMapPath).Path
    try {
        $cohortPreview = Get-Content -LiteralPath $CohortMapPath -Raw | ConvertFrom-Json -ErrorAction Stop
        if (-not $cohortPreview.cohorts) { throw "The file must contain a 'cohorts' array." }
    }
    catch { throw "Invalid cohort map '$CohortMapPath': $($_.Exception.Message)" }
}

$snapshot = New-PraSnapshot -OutputRoot $OutputRoot
Set-PraLogFile (Join-Path $snapshot 'run.log')
Write-PraLog "Snapshot: $snapshot" 'INFO'

try {
    if ($PSCmdlet.ParameterSetName -eq 'Offline') {
        Write-PraLog 'Offline mode. No tenant connection will be made.' 'INFO'
        $evidence = Get-Content -LiteralPath $FromJson -Raw | ConvertFrom-Json -Depth 30
    }
    else {
        $scopes = @(
            'User.Read.All',
            'GroupMember.Read.All',
            'UserAuthMethod-Passkey.Read.All',
            'AuditLog.Read.All',
            'Policy.Read.All',
            'Policy.Read.AuthenticationMethod',
            'IdentityRiskyUser.Read.All'
        )
        Write-PraLog 'Authentication uses separate Graph and Log Analytics token audiences; matching cached contexts are reused.' 'INFO'
        if ($PSCmdlet.ParameterSetName -eq 'AppCert') {
            Connect-PraGraph -TenantId $TenantId -ClientId $ClientId `
                -CertificateThumbprint $CertificateThumbprint | Out-Null
        }
        elseif ($PSCmdlet.ParameterSetName -eq 'AppSecret') {
            Connect-PraGraph -TenantId $TenantId -ClientId $ClientId `
                -ClientSecret $ClientSecret | Out-Null
        }
        else {
            Connect-PraGraph -Scopes $scopes -TenantId $TenantId -UseDeviceCode:$UseDeviceCode | Out-Null
        }
        $graphContext = Get-MgContext
        if (-not $SkipLogAnalytics) {
            if ($PSCmdlet.ParameterSetName -eq 'AppCert') {
                Connect-PraLogAnalytics -AppTenantId $TenantId -ClientId $ClientId `
                    -CertificateThumbprint $CertificateThumbprint | Out-Null
            }
            elseif ($PSCmdlet.ParameterSetName -eq 'AppSecret') {
                Connect-PraLogAnalytics -SecretTenantId $TenantId -SecretClientId $ClientId `
                    -ClientSecret $ClientSecret | Out-Null
            }
            else {
                Connect-PraLogAnalytics -TenantId $graphContext.TenantId `
                    -AccountId $graphContext.Account -UseDeviceCode:$UseDeviceCode | Out-Null
            }
        }
        $evidence = Get-PraTenantEvidence -WorkspaceId $WorkspaceId -Days $Days `
            -CohortMapPath $CohortMapPath -FullPasskeyScan:$FullPasskeyScan `
            -SkipLogAnalytics:$SkipLogAnalytics
    }

    $evidencePath = Join-Path $snapshot 'raw/evidence.json'
    Write-PraJson $evidence $evidencePath

    $history = [System.Collections.Generic.List[object]]::new()
    foreach ($file in @(Get-ChildItem -LiteralPath $OutputRoot -Filter summary.json -File -Recurse |
        Where-Object { $_.FullName -notlike "$snapshot*" } | Sort-Object LastWriteTime)) {
        try {
            $old = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
            $history.Add([pscustomobject]@{
                date = $old.generatedUtc
                activeAdoption = $old.activeAdoption
                allAdoption = $old.allAdoption
                currentPasskeyHolders = $old.currentPasskeyHolders
            })
        }
        catch { }
    }
    $analysis = New-PraAnalysis -Evidence $evidence -History @($history)
    Write-PraJson $analysis (Join-Path $snapshot 'analysis/analysis.json')
    Write-PraJson $analysis.summary (Join-Path $snapshot 'report/summary.json')
    Write-PraJson $analysis.applications (Join-Path $snapshot 'report/applications.json')
    Export-PraTables -Analysis $analysis -ReportPath (Join-Path $snapshot 'report')

    $html = Join-Path $snapshot 'visual/index.html'
    New-PraReport -Analysis $analysis -AssetsPath (Join-Path $root 'assets') -OutputFile $html
    $version = (Get-Content -LiteralPath (Join-Path $root 'VERSION') -Raw).Trim()
    Write-PraLog "Run complete. Report: $html" 'OK'
    New-PraManifest -Snapshot $snapshot -Version $version | Out-Null
    if (-not $NoOpen) { Open-PraFile $html }
    Write-Host "`nReport: $html" -ForegroundColor Green
}
catch {
    Write-PraLog $_.Exception.Message 'ERROR'
    throw
}

