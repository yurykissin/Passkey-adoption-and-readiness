Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function New-PraReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Analysis,
        [Parameter(Mandatory)][string]$AssetsPath,
        [Parameter(Mandatory)][string]$OutputFile,
        [string]$Title = 'Passkey Rollout Analyzer'
    )
    $template = Get-Content -LiteralPath (Join-Path $AssetsPath 'template.html') -Raw
    $styles = Get-Content -LiteralPath (Join-Path $AssetsPath 'styles.css') -Raw
    $script = Get-Content -LiteralPath (Join-Path $AssetsPath 'app.js') -Raw
    $json = $Analysis | ConvertTo-Json -Depth 30 -Compress
    $json = $json.Replace('</script>', '<\/script>')
    $summary = Get-PraValue $Analysis 'summary'
    $html = $template.
        Replace('__TITLE__', [Net.WebUtility]::HtmlEncode($Title)).
        Replace('__STYLES__', $styles).
        Replace('__APP_JS__', $script).
        Replace('__DATA_JSON__', $json).
        Replace('__TENANT__', [Net.WebUtility]::HtmlEncode([string](Get-PraValue $summary 'tenantId'))).
        Replace('__GENERATED__', [Net.WebUtility]::HtmlEncode([string](Get-PraValue $summary 'generatedUtc')))
    $html | Set-Content -LiteralPath $OutputFile -Encoding utf8
    Write-PraLog "HTML report written: $OutputFile" 'OK'
}

function Export-PraTables {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Analysis,
        [Parameter(Mandatory)][string]$ReportPath
    )
    foreach ($name in 'cohorts','applications','failureCodes','failures','riskPolicies','registrationEvents','riskSummary','nonInteractiveFailures','trend') {
        $rows = @((Get-PraValue $Analysis $name))
        if ($rows.Count -gt 0) {
            $rows | Export-Csv -LiteralPath (Join-Path $ReportPath "$name.csv") -NoTypeInformation -Encoding utf8
        }
    }
}

Export-ModuleMember -Function New-PraReport, Export-PraTables

