Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:PraGraph = 'https://graph.microsoft.com/v1.0'
$script:PraLogFile = $null

function Write-PraLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO','OK','WARN','ERROR')][string]$Level = 'INFO'
    )
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $color = switch ($Level) {
        'OK' { 'Green' }
        'WARN' { 'Yellow' }
        'ERROR' { 'Red' }
        default { 'Cyan' }
    }
    Write-Host $line -ForegroundColor $color
    if ($script:PraLogFile) { Add-Content -LiteralPath $script:PraLogFile -Value $line -Encoding utf8 }
}

function Set-PraLogFile {
    param([Parameter(Mandatory)][string]$Path)
    $script:PraLogFile = $Path
}

function Get-PraValue {
    param($Object, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Write-PraProgress {
    param(
        [Parameter(Mandatory)][string]$Activity,
        [long]$Current = 0,
        [long]$Total = -1,
        [string]$Unit = 'items',
        [string]$Detail,
        [int]$Id = 1,
        [switch]$Completed
    )
    $percent = if ($Total -gt 0) { [math]::Min(100, 100.0 * $Current / $Total) }
    elseif ($Total -eq 0) { 100 } else { -1 }
    $status = if ($Total -ge 0) {
        '{0} / {1} {2} ({3:0}%)' -f $Current, $Total, $Unit, $percent
    } else { "$Current / unknown $Unit (--%)" }
    $label = "$Activity - $status"
    if ($Detail) { $status += " - $Detail" }
    Write-Progress -Id $Id -Activity $label -Status $status `
        -PercentComplete $percent -Completed:$Completed
}

function New-PraSnapshot {
    param([Parameter(Mandatory)][string]$OutputRoot)
    if (-not (Test-Path -LiteralPath $OutputRoot)) {
        New-Item -ItemType Directory -Path $OutputRoot -Force | Out-Null
    }
    $root = (Resolve-Path -LiteralPath $OutputRoot).Path
    for ($i = 0; $i -lt 10; $i++) {
        $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss-fff')
        if ($i -gt 0) { $stamp += '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) }
        try {
            $path = (New-Item -ItemType Directory -Path (Join-Path $root $stamp) -ErrorAction Stop).FullName
            foreach ($name in 'raw','analysis','report','visual','safe') {
                New-Item -ItemType Directory -Path (Join-Path $path $name) | Out-Null
            }
            return $path
        }
        catch [System.IO.IOException] { Start-Sleep -Milliseconds 3 }
    }
    throw "Could not allocate a unique snapshot folder under $root."
}

function Connect-PraGraph {
    [CmdletBinding(DefaultParameterSetName='Interactive')]
    param(
        [Parameter(ParameterSetName='Interactive')][string[]]$Scopes,
        [Parameter(ParameterSetName='Interactive')][switch]$UseDeviceCode,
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
    if (-not (Get-Module -ListAvailable Microsoft.Graph.Authentication)) {
        throw 'Microsoft.Graph.Authentication is not installed. Run scripts/Test-Prerequisites.ps1 -Install.'
    }
    Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
    $existing = Get-MgContext -ErrorAction SilentlyContinue
    if ($PSCmdlet.ParameterSetName -eq 'Interactive' -and $existing -and (-not $TenantId -or $existing.TenantId -eq $TenantId)) {
        $required = @($Scopes | Where-Object { $_ })
        $missing = @($required | Where-Object { $_ -notin @($existing.Scopes) })
        if ($missing.Count -eq 0) {
            Write-PraLog "Reusing Microsoft Graph context for tenant $($existing.TenantId)." 'OK'
            return $existing
        }
    }
    switch ($PSCmdlet.ParameterSetName) {
        'AppCert' {
            Connect-MgGraph -TenantId $TenantId -ClientId $ClientId `
                -CertificateThumbprint $CertificateThumbprint -NoWelcome | Out-Null
        }
        'AppSecret' {
            $credential = [pscredential]::new($ClientId, $ClientSecret)
            Connect-MgGraph -TenantId $TenantId -ClientSecretCredential $credential -NoWelcome | Out-Null
        }
        default {
            $args = @{ Scopes = $Scopes; NoWelcome = $true }
            if ($TenantId) { $args.TenantId = $TenantId }
            if ($UseDeviceCode) { $args.UseDeviceAuthentication = $true }
            Connect-MgGraph @args | Out-Null
        }
    }
    $context = Get-MgContext
    if (-not $context) { throw 'Microsoft Graph authentication did not produce a context.' }
    Write-PraLog "Connected to Graph tenant $($context.TenantId)." 'OK'
    return $context
}

function Invoke-PraGraphGet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$Headers = @{},
        [int]$MaxRetries = 6,
        [string]$Activity = 'Microsoft Graph export'
    )
    $items = [System.Collections.Generic.List[object]]::new()
    $next = $Uri
    $total = -1L
    $pages = 0
    try {
        Write-PraProgress -Activity $Activity -Current 0 -Detail 'Requesting first page' -Id 2
        while ($next) {
            $attempt = 0
            while ($true) {
                try {
                    $response = Invoke-MgGraphRequest -Method GET -Uri $next -Headers $Headers -ErrorAction Stop
                    break
                }
                catch {
                    $attempt++
                    $status = $null
                    try { $status = [int]$_.Exception.Response.StatusCode } catch { }
                    if ($status -in 429,503,504 -and $attempt -le $MaxRetries) {
                        $seconds = [math]::Min(60, [math]::Pow(2, $attempt))
                        Write-PraLog "Graph returned $status. Retrying in $seconds seconds." 'WARN'
                        Start-Sleep -Seconds $seconds
                        continue
                    }
                    throw
                }
            }
            $count = Get-PraValue $response '@odata.count'
            if ($null -ne $count) { $total = [long]$count }
            $value = Get-PraValue $response 'value'
            if ($null -ne $value) {
                foreach ($item in @($value)) { $items.Add($item) }
            }
            elseif ($null -ne $response) {
                $hasValue = if ($response -is [System.Collections.IDictionary]) {
                    $response.Contains('value')
                } else { $null -ne $response.PSObject.Properties['value'] }
                if (-not $hasValue) { $items.Add($response) }
            }
            $next = Get-PraValue $response '@odata.nextLink'
            $pages++
            if (-not $next) { $total = $items.Count }
            Write-PraProgress -Activity $Activity -Current $items.Count -Total $total `
                -Detail "$pages page(s) received" -Id 2
        }
    }
    finally {
        Write-PraProgress -Activity $Activity -Id 2 -Completed
    }
    return @($items)
}

function Get-PraGraphRetryDelay {
    param($Headers, [int]$Attempt)
    $delay = [math]::Min(60, [math]::Pow(2, $Attempt))
    $retryAfter = $null
    if ($Headers -is [System.Net.Http.Headers.HttpHeaders]) {
        $values = $null
        if ($Headers.TryGetValues('Retry-After', [ref]$values)) {
            $retryAfter = @($values)[0]
        }
    }
    else { $retryAfter = Get-PraValue $Headers 'Retry-After' }
    if ($null -ne $retryAfter) {
        $seconds = 0.0
        $date = [datetimeoffset]::MinValue
        if ([double]::TryParse([string]$retryAfter, [ref]$seconds)) {
            $delay = [math]::Max($delay, $seconds)
        }
        elseif ([datetimeoffset]::TryParse([string]$retryAfter, [ref]$date)) {
            $delay = [math]::Max($delay, ($date - [datetimeoffset]::UtcNow).TotalSeconds)
        }
    }
    return [int][math]::Ceiling($delay)
}

function Invoke-PraGraphBatchGet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$RelativeUris,
        [ValidateRange(1,20)][int]$BatchSize = 20,
        [ValidateRange(0,10)][int]$MaxRetries = 4,
        [scriptblock]$ProgressCallback
    )
    $results = [System.Collections.Generic.List[object]]::new()
    $pending = [System.Collections.Generic.Queue[object]]::new()
    for ($i = 0; $i -lt $RelativeUris.Count; $i++) {
        $pending.Enqueue([ordered]@{ key = [string]$i; uri = $RelativeUris[$i]; attempt = 0 })
    }
    $completed = 0
    $failed = 0
    $retried = 0
    while ($pending.Count -gt 0) {
        $take = [math]::Min($BatchSize, $pending.Count)
        $batchItems = @(for ($i = 0; $i -lt $take; $i++) { $pending.Dequeue() })
        $requests = @($batchItems | ForEach-Object {
                @{ id = $_.key; method = 'GET'; url = $_.uri }
            })
        if ($ProgressCallback) {
            & $ProgressCallback $completed $RelativeUris.Count @{
                succeeded = $results.Count; failed = $failed; retried = $retried; phase = 'Requesting Graph'
            }
        }
        $attempt = 0
        while ($true) {
            try {
                $response = Invoke-MgGraphRequest -Method POST -Uri "$script:PraGraph/`$batch" `
                    -Body (@{ requests = $requests } | ConvertTo-Json -Depth 6) `
                    -ContentType 'application/json' -ErrorAction Stop
                break
            }
            catch {
                $attempt++
                $httpResponse = Get-PraValue $_.Exception 'Response'
                $status = Get-PraValue $httpResponse 'StatusCode'
                if ($status -notin 429,503,504 -or $attempt -gt $MaxRetries) { throw }
                $retried += $batchItems.Count
                $headers = $null
                if ($httpResponse -is [System.Collections.IDictionary]) { $headers = $httpResponse['Headers'] }
                elseif ($httpResponse.PSObject.Properties['Headers']) { $headers = $httpResponse.Headers }
                $seconds = Get-PraGraphRetryDelay -Headers $headers -Attempt $attempt
                Write-PraLog "Graph batch returned $status at $completed / $($RelativeUris.Count) users. Retrying batch in $seconds seconds (retry $attempt / $MaxRetries)." 'WARN'
                Start-Sleep -Seconds $seconds
            }
        }
        $responses = @(Get-PraValue $response 'responses')
        $retryCount = 0
        $retryDelay = 0
        foreach ($item in $batchItems) {
            $part = @($responses | Where-Object { [string](Get-PraValue $_ 'id') -eq $item.key }) | Select-Object -First 1
            $status = if ($part) { [int](Get-PraValue $part 'status') } else { 0 }
            if ($status -ge 200 -and $status -lt 300) {
                $results.Add([pscustomobject]@{
                        Key = $item.key
                        Uri = $item.uri
                        Body = Get-PraValue $part 'body'
                    })
                $completed++
            }
            elseif ($status -in 429,503,504 -and $item.attempt -lt $MaxRetries) {
                $item.attempt++
                $pending.Enqueue($item)
                $retryCount++
                $retried++
                $retryDelay = [math]::Max($retryDelay, (Get-PraGraphRetryDelay `
                            -Headers (Get-PraValue $part 'headers') -Attempt $item.attempt))
            }
            else {
                Write-PraLog "Batch GET failed ($status): $($item.uri)" 'WARN'
                $completed++
                $failed++
            }
        }
        if ($ProgressCallback) {
            & $ProgressCallback $completed $RelativeUris.Count @{
                succeeded = $results.Count; failed = $failed; retried = $retried; phase = 'Batch completed'
            }
        }
        if ($retryCount -gt 0) {
            Write-PraLog "Graph throttling/transient errors: $retryCount user request(s) queued for retry; waiting $retryDelay seconds. $completed / $($RelativeUris.Count) users processed." 'WARN'
            Start-Sleep -Seconds $retryDelay
        }
        elseif ($pending.Count -gt 0) { Start-Sleep -Milliseconds 500 }
    }
    if ($failed -gt 0) {
        Write-PraLog "Graph inventory incomplete: $failed / $($RelativeUris.Count) user request(s) failed. Missing results must not be interpreted as users without passkeys." 'WARN'
    }
    return @($results)
}

function Connect-PraLogAnalytics {
    [CmdletBinding(DefaultParameterSetName='Interactive')]
    param(
        [Parameter(ParameterSetName='Interactive')][string]$TenantId,
        [Parameter(ParameterSetName='Interactive')][string]$AccountId,
        [Parameter(ParameterSetName='Interactive')][switch]$UseDeviceCode,
        [Parameter(Mandatory, ParameterSetName='AppCert')][string]$AppTenantId,
        [Parameter(Mandatory, ParameterSetName='AppCert')][string]$ClientId,
        [Parameter(Mandatory, ParameterSetName='AppCert')][string]$CertificateThumbprint,
        [Parameter(Mandatory, ParameterSetName='AppSecret')][string]$SecretTenantId,
        [Parameter(Mandatory, ParameterSetName='AppSecret')][string]$SecretClientId,
        [Parameter(Mandatory, ParameterSetName='AppSecret')][securestring]$ClientSecret
    )
    if (-not (Get-Module -ListAvailable Az.Accounts)) {
        throw 'Az.Accounts is not installed. Run scripts/Test-Prerequisites.ps1 -Install.'
    }
    Import-Module Az.Accounts -ErrorAction Stop
    try {
        Update-AzConfig -CheckForUpgrade $false -DisplayBreakingChangeWarning $false -Scope Process -ErrorAction SilentlyContinue | Out-Null
    }
    catch { }
    $expectedTenant = switch ($PSCmdlet.ParameterSetName) {
        'AppCert' { $AppTenantId }
        'AppSecret' { $SecretTenantId }
        default { $TenantId }
    }
    $context = Get-AzContext -ErrorAction SilentlyContinue
    $canReuse = $context -and (-not $expectedTenant -or $context.Tenant.Id -eq $expectedTenant)
    if ($canReuse -and $PSCmdlet.ParameterSetName -eq 'AppCert') {
        $canReuse = $context.Account.Type -eq 'ServicePrincipal' -and $context.Account.Id -eq $ClientId
    }
    elseif ($canReuse -and $PSCmdlet.ParameterSetName -eq 'AppSecret') {
        $canReuse = $context.Account.Type -eq 'ServicePrincipal' -and $context.Account.Id -eq $SecretClientId
    }
    if (-not $canReuse) {
        switch ($PSCmdlet.ParameterSetName) {
            'AppCert' {
                $context = Connect-AzAccount -ServicePrincipal -Tenant $AppTenantId `
                    -ApplicationId $ClientId -CertificateThumbprint $CertificateThumbprint `
                    -SkipContextPopulation -WarningAction SilentlyContinue -ErrorAction Stop
            }
            'AppSecret' {
                $credential = [pscredential]::new($SecretClientId, $ClientSecret)
                $context = Connect-AzAccount -ServicePrincipal -Tenant $SecretTenantId `
                    -Credential $credential -SkipContextPopulation `
                    -WarningAction SilentlyContinue -ErrorAction Stop
            }
            default {
                $args = @{ SkipContextPopulation = $true; WarningAction = 'SilentlyContinue' }
                if ($TenantId) { $args.Tenant = $TenantId }
                if ($AccountId) { $args.AccountId = $AccountId }
                if ($UseDeviceCode) { $args.UseDeviceAuthentication = $true }
                $context = Connect-AzAccount @args -ErrorAction Stop
            }
        }
    }
    else {
        Write-PraLog "Reusing Azure context for tenant $($context.Tenant.Id)." 'OK'
    }
    $resolved = Get-AzContext -ErrorAction Stop
    Write-PraLog "Azure context ready for tenant $($resolved.Tenant.Id)." 'OK'
    return $resolved
}

function Get-PraPlainToken {
    param([Parameter(Mandatory)]$Token)
    if ($Token -is [securestring]) {
        $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Token)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
    }
    return [string]$Token
}

function Invoke-PraLogAnalyticsQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$Query,
        [string]$Timespan = 'P180D'
    )
    $access = Get-AzAccessToken -ResourceUrl 'https://api.loganalytics.io' -ErrorAction Stop
    $token = Get-PraPlainToken (Get-PraValue $access 'Token')
    $headers = @{ Authorization = "Bearer $token" }
    $body = @{ query = $Query; timespan = $Timespan } | ConvertTo-Json
    $uri = "https://api.loganalytics.io/v1/workspaces/$WorkspaceId/query"
    try {
        $response = Invoke-RestMethod -Method POST -Uri $uri -Headers $headers `
            -ContentType 'application/json' -Body $body -ErrorAction Stop
    }
    catch {
        $detail = [string]$_.ErrorDetails.Message
        if ($detail) { throw "Log Analytics query failed: $detail" }
        throw
    }
    if (-not $response.tables -or $response.tables.Count -eq 0) { return @() }
    $table = $response.tables[0]
    $names = @($table.columns | ForEach-Object name)
    $objects = foreach ($row in @($table.rows)) {
        $record = [ordered]@{}
        for ($i = 0; $i -lt $names.Count; $i++) { $record[$names[$i]] = $row[$i] }
        [pscustomobject]$record
    }
    return @($objects)
}

function Write-PraJson {
    param([Parameter(Mandatory)]$Value, [Parameter(Mandatory)][string]$Path)
    $activity = "Exporting JSON: $([System.IO.Path]::GetFileName($Path))"
    try {
        Write-PraProgress -Activity $activity -Current 0 -Total 1 -Unit 'files' -Id 3
        $Value | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $Path -Encoding utf8
        Write-PraProgress -Activity $activity -Current 1 -Total 1 -Unit 'files' -Id 3
    }
    finally { Write-PraProgress -Activity $activity -Id 3 -Completed }
}

function New-PraManifest {
    param([Parameter(Mandatory)][string]$Snapshot, [string]$Version = 'unknown')
    $sourceFiles = @(Get-ChildItem -LiteralPath $Snapshot -File -Recurse |
            Where-Object { $_.Name -ne 'manifest.json' } |
            Sort-Object FullName)
    $current = 0
    try {
        Write-PraProgress -Activity 'Exporting integrity manifest' -Total $sourceFiles.Count -Unit 'files' -Id 1
        $files = foreach ($file in $sourceFiles) {
            [ordered]@{
                path = $file.FullName.Substring($Snapshot.Length).TrimStart('/','\')
                bytes = $file.Length
                sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            }
            $current++
            Write-PraProgress -Activity 'Exporting integrity manifest' -Current $current `
                -Total $sourceFiles.Count -Unit 'files' -Detail $file.Name -Id 1
        }
    }
    finally { Write-PraProgress -Activity 'Exporting integrity manifest' -Id 1 -Completed }
    $manifest = [ordered]@{
        schemaVersion = 1
        toolVersion = $Version
        generatedUtc = (Get-Date).ToUniversalTime().ToString('o')
        sensitivity = 'Contains tenant security and identity data. Keep local.'
        files = @($files)
    }
    Write-PraJson $manifest (Join-Path $Snapshot 'manifest.json')
    return $manifest
}

function Open-PraFile {
    param([Parameter(Mandatory)][string]$Path)
    try {
        if ($IsWindows) { Start-Process $Path | Out-Null }
        elseif ($IsMacOS) { & /usr/bin/open $Path }
        elseif (Get-Command xdg-open -ErrorAction SilentlyContinue) { & xdg-open $Path }
    }
    catch { Write-PraLog "Could not open report automatically: $($_.Exception.Message)" 'WARN' }
}

Export-ModuleMember -Function Write-PraLog, Set-PraLogFile, Get-PraValue, `
    New-PraSnapshot, Connect-PraGraph, Invoke-PraGraphGet, Invoke-PraGraphBatchGet, `
    Connect-PraLogAnalytics, Invoke-PraLogAnalyticsQuery, Write-PraJson, `
    New-PraManifest, Open-PraFile, Write-PraProgress

