[CmdletBinding()]
param([switch]$Install)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -lt 7) { throw 'PowerShell 7 or later is required.' }

foreach ($module in 'Microsoft.Graph.Authentication','Az.Accounts') {
    if (-not (Get-Module -ListAvailable $module)) {
        if (-not $Install) { throw "$module is missing. Re-run with -Install." }
        Install-Module $module -Scope CurrentUser -Force -AllowClobber
    }
    Write-Host "[OK] $module" -ForegroundColor Green
}
Write-Host '[OK] PowerShell prerequisites are ready.' -ForegroundColor Green

