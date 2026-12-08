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
    try {
        Write-PraProgress -Activity 'Exporting HTML report' -Total 3 -Unit 'steps' -Detail 'Loading assets'
        $template = Get-Content -LiteralPath (Join-Path $AssetsPath 'template.html') -Raw
        $styles = Get-Content -LiteralPath (Join-Path $AssetsPath 'styles.css') -Raw
        $script = Get-Content -LiteralPath (Join-Path $AssetsPath 'app.js') -Raw
        Write-PraProgress -Activity 'Exporting HTML report' -Current 1 -Total 3 -Unit 'steps' -Detail 'Building report'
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
        Write-PraProgress -Activity 'Exporting HTML report' -Current 2 -Total 3 -Unit 'steps' -Detail 'Writing HTML'
        $html | Set-Content -LiteralPath $OutputFile -Encoding utf8
        Write-PraProgress -Activity 'Exporting HTML report' -Current 3 -Total 3 -Unit 'steps'
    }
    finally { Write-PraProgress -Activity 'Exporting HTML report' -Completed }
    Write-PraLog "HTML report written: $OutputFile" 'OK'
}

function Export-PraTables {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Analysis,
        [Parameter(Mandatory)][string]$ReportPath
    )
    $names = @('cohorts','applications','failureCodes','failures','riskPolicies','registrationEvents','riskSummary','nonInteractiveFailures','trend')
    $current = 0
    try {
        Write-PraProgress -Activity 'Exporting CSV tables' -Total $names.Count -Unit 'tables'
        foreach ($name in $names) {
            $rows = @(Get-PraValue $Analysis $name | Where-Object { $null -ne $_ })
            if ($rows.Count -gt 0) {
                $rows | Export-Csv -LiteralPath (Join-Path $ReportPath "$name.csv") -NoTypeInformation -Encoding utf8
            }
            $current++
            $detail = if ($rows.Count -gt 0) { "$name.csv ($($rows.Count) rows)" } else { "$name (empty, skipped)" }
            Write-PraProgress -Activity 'Exporting CSV tables' -Current $current -Total $names.Count `
                -Unit 'tables' -Detail $detail
        }
    }
    finally { Write-PraProgress -Activity 'Exporting CSV tables' -Completed }
}

Export-ModuleMember -Function New-PraReport, Export-PraTables

