[CmdletBinding()]
param([Parameter(Mandatory)][string]$SnapshotPath)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$snapshot = (Resolve-Path -LiteralPath $SnapshotPath).Path
$manifestPath = Join-Path $snapshot 'manifest.json'
if (-not (Test-Path -LiteralPath $manifestPath)) { throw "Missing $manifestPath" }
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
$errors = [System.Collections.Generic.List[string]]::new()
foreach ($entry in @($manifest.files)) {
    $path = Join-Path $snapshot $entry.path
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $errors.Add("Missing: $($entry.path)")
        continue
    }
    $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $entry.sha256) { $errors.Add("Changed: $($entry.path)") }
}
$manifestPaths = @($manifest.files | ForEach-Object path)
foreach ($file in Get-ChildItem -LiteralPath $snapshot -File -Recurse | Where-Object Name -ne 'manifest.json') {
    $relative = $file.FullName.Substring($snapshot.Length).TrimStart('/','\')
    if ($relative -notin $manifestPaths) { $errors.Add("Unexpected: $relative") }
}
if ($errors.Count -gt 0) { throw ($errors -join [Environment]::NewLine) }
Write-Host "Manifest verified: $($manifest.files.Count) files." -ForegroundColor Green
