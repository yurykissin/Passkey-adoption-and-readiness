Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:PraGraph = 'https://graph.microsoft.com/v1.0'
$script:PraLogFile = $null
$script:PraLogAnalyticsTokenCache = $null
$script:PraLogAnalyticsHttpClient = $null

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
    if (-not (Get-Module Microsoft.Graph.Authentication)) {
        try {
            Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
        }
        catch {
            if (-not (Get-Module -ListAvailable Microsoft.Graph.Authentication)) {
                throw 'Microsoft.Graph.Authentication is not installed. Run scripts/Test-Prerequisites.ps1 -Install.'
            }
            throw
        }
    }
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

function Get-PraGraphBatchHttpClient {
    try {
        $ctx = Get-MgContext -ErrorAction SilentlyContinue
        if ($null -ne $ctx -and $ctx.GetType().FullName -like 'Microsoft.Graph.*') {
            return [Microsoft.Graph.PowerShell.Authentication.Helpers.HttpHelpers]::GetGraphHttpClient()
        }
    }
    catch { }
    return $null
}

function Invoke-PraGraphGetStreams {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Streams,
        [int]$MaxRetries = 6,
        [string]$Activity = 'Microsoft Graph exports'
    )
    $httpClient = Get-PraGraphBatchHttpClient
    $results = [ordered]@{}
    if ($null -eq $httpClient) {
        foreach ($spec in $Streams) {
            $name = [string](Get-PraValue $spec 'Name')
            $uri = [string](Get-PraValue $spec 'Uri')
            $headers = Get-PraValue $spec 'Headers'
            if ($null -eq $headers) { $headers = @{} }
            $optional = [bool](Get-PraValue $spec 'Optional')
            $label = [string](Get-PraValue $spec 'Activity')
            if (-not $label) { $label = "Exporting $name" }
            try {
                $items = @(Invoke-PraGraphGet -Uri $uri -Headers $headers -MaxRetries $MaxRetries -Activity $label)
                $results[$name] = [pscustomobject]@{ Name = $name; Items = $items; Error = $null }
            }
            catch {
                if ($optional) {
                    $results[$name] = [pscustomobject]@{ Name = $name; Items = @(); Error = $_.Exception.Message }
                }
                else { throw }
            }
        }
        return $results
    }

    $stateByName = [ordered]@{}
    $inFlight = @{}
    $totalStreams = $Streams.Count
    $completedStreams = 0
    $totalItems = 0L
    $totalPages = 0L

    $sendStreamRequest = {
        param($st)
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, [string]$st.NextUri)
        if ($null -ne $st.Headers) {
            foreach ($hKey in $st.Headers.Keys) {
                [void]$req.Headers.TryAddWithoutValidation([string]$hKey, [string]$st.Headers[$hKey])
            }
        }
        $task = $httpClient.SendAsync($req)
        $inFlight[$task] = @{ State = $st; Request = $req }
    }

    try {
        Write-PraProgress -Activity $Activity -Current 0 -Total $totalStreams `
            -Unit 'streams' -Detail 'Requesting Graph endpoints concurrently' -Id 2
        foreach ($spec in $Streams) {
            $name = [string](Get-PraValue $spec 'Name')
            $st = [ordered]@{
                Name = $name
                NextUri = [string](Get-PraValue $spec 'Uri')
                Headers = (Get-PraValue $spec 'Headers')
                Optional = [bool](Get-PraValue $spec 'Optional')
                Attempt = 0
                Items = [System.Collections.Generic.List[object]]::new()
                Error = $null
            }
            $stateByName[$name] = $st
            & $sendStreamRequest $st
        }

        while ($inFlight.Count -gt 0) {
            $taskArray = [System.Threading.Tasks.Task[]]::new($inFlight.Count)
            $idx = 0
            foreach ($t in $inFlight.Keys) { $taskArray[$idx++] = $t }
            $doneTask = [System.Threading.Tasks.Task]::WhenAny($taskArray).GetAwaiter().GetResult()
            $meta = $inFlight[$doneTask]
            $inFlight.Remove($doneTask)
            $meta.Request.Dispose()
            $st = $meta.State

            $resp = $null
            try {
                $resp = $doneTask.GetAwaiter().GetResult()
                $status = [int]$resp.StatusCode
                if ($status -in 429,503,504 -and $st.Attempt -lt $MaxRetries) {
                    $st.Attempt++
                    $seconds = Get-PraGraphRetryDelay -Headers $resp.Headers -Attempt $st.Attempt
                    Write-PraLog "Graph stream '$($st.Name)' returned $status. Retrying in $seconds seconds." 'WARN'
                    Start-Sleep -Seconds $seconds
                    & $sendStreamRequest $st
                    continue
                }
                $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                if (-not $resp.IsSuccessStatusCode) {
                    throw "Graph GET '$($st.Name)' failed ($status): $raw"
                }
                $st.Attempt = 0
                $parsed = if ($raw) { $raw | ConvertFrom-Json -Depth 30 } else { $null }
                $value = Get-PraValue $parsed 'value'
                if ($null -ne $value) {
                    foreach ($item in @($value)) {
                        $st.Items.Add($item)
                        $totalItems++
                    }
                }
                elseif ($null -ne $parsed) {
                    $hasValue = if ($parsed -is [System.Collections.IDictionary]) {
                        $parsed.Contains('value')
                    } else { $null -ne $parsed.PSObject.Properties['value'] }
                    if (-not $hasValue) {
                        $st.Items.Add($parsed)
                        $totalItems++
                    }
                }
                $totalPages++
                $nextLink = [string](Get-PraValue $parsed '@odata.nextLink')
                if ($nextLink) {
                    $st.NextUri = $nextLink
                    & $sendStreamRequest $st
                }
                else {
                    $completedStreams++
                }
                Write-PraProgress -Activity $Activity -Current $completedStreams -Total $totalStreams `
                    -Unit 'streams' -Detail "$totalItems items across $totalPages page(s)" -Id 2
            }
            catch {
                if ($st.Optional) {
                    $st.Error = $_.Exception.Message
                    $completedStreams++
                    Write-PraProgress -Activity $Activity -Current $completedStreams -Total $totalStreams `
                        -Unit 'streams' -Detail "$($st.Name) unavailable" -Id 2
                }
                else {
                    throw
                }
            }
            finally {
                if ($null -ne $resp) { $resp.Dispose() }
            }
        }
    }
    finally {
        foreach ($entry in $inFlight.Values) { $entry.Request.Dispose() }
        Write-PraProgress -Activity $Activity -Id 2 -Completed
    }

    foreach ($name in $stateByName.Keys) {
        $st = $stateByName[$name]
        $results[$name] = [pscustomobject]@{
            Name = $name
            Items = @($st.Items)
            Error = $st.Error
        }
    }
    return $results
}

function Invoke-PraGraphBatchGet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$RelativeUris,
        [ValidateRange(1,20)][int]$BatchSize = 20,
        [ValidateRange(1,16)][int]$MaxConcurrency = 8,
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
    $effectiveConcurrency = [math]::Max(1, $MaxConcurrency)
    $httpClient = if ($effectiveConcurrency -gt 1) { Get-PraGraphBatchHttpClient } else { $null }

    while ($pending.Count -gt 0) {
        $waveCount = if ($null -ne $httpClient) { $effectiveConcurrency } else { 1 }
        $waveBatches = [System.Collections.Generic.List[object]]::new()
        for ($w = 0; $w -lt $waveCount -and $pending.Count -gt 0; $w++) {
            $take = [math]::Min($BatchSize, $pending.Count)
            $items = @(for ($i = 0; $i -lt $take; $i++) { $pending.Dequeue() })
            $requests = @($items | ForEach-Object {
                    @{ id = $_.key; method = 'GET'; url = $_.uri }
                })
            $waveBatches.Add([pscustomobject]@{
                    Items = $items
                    Json = (@{ requests = $requests } | ConvertTo-Json -Depth 6 -Compress)
                })
        }
        if ($ProgressCallback) {
            & $ProgressCallback $completed $RelativeUris.Count @{
                succeeded = $results.Count; failed = $failed; retried = $retried; phase = 'Requesting Graph'
            }
        }

        $completedBatches = [System.Collections.Generic.List[object]]::new()
        $retryCount = 0
        $retryDelay = 0

        if ($null -ne $httpClient) {
            $inFlight = [System.Collections.Generic.List[object]]::new()
            try {
                foreach ($batch in $waveBatches) {
                    $req = [System.Net.Http.HttpRequestMessage]::new(
                        [System.Net.Http.HttpMethod]::Post,
                        "$script:PraGraph/`$batch"
                    )
                    $req.Content = [System.Net.Http.StringContent]::new(
                        $batch.Json,
                        [System.Text.Encoding]::UTF8,
                        'application/json'
                    )
                    $inFlight.Add([pscustomobject]@{
                            Items = $batch.Items
                            Request = $req
                            Task = $httpClient.SendAsync($req)
                        })
                }
                $taskArray = [System.Threading.Tasks.Task[]]::new($inFlight.Count)
                for ($t = 0; $t -lt $inFlight.Count; $t++) { $taskArray[$t] = $inFlight[$t].Task }
                [System.Threading.Tasks.Task]::WhenAll($taskArray).GetAwaiter().GetResult() | Out-Null

                foreach ($entry in $inFlight) {
                    $httpResp = $null
                    try {
                        $httpResp = $entry.Task.GetAwaiter().GetResult()
                        $httpStatus = [int]$httpResp.StatusCode
                        if ($httpStatus -in 429,503,504) {
                            $canRetryAny = $false
                            $maxAttempt = 1
                            foreach ($item in $entry.Items) {
                                if ($item.attempt -lt $MaxRetries) {
                                    $item.attempt++
                                    $pending.Enqueue($item)
                                    $retryCount++
                                    $retried++
                                    $canRetryAny = $true
                                    if ($item.attempt -gt $maxAttempt) { $maxAttempt = $item.attempt }
                                }
                                else {
                                    Write-PraLog "Batch GET failed ($httpStatus): $($item.uri)" 'WARN'
                                    $completed++
                                    $failed++
                                }
                            }
                            if ($canRetryAny) {
                                $delay = Get-PraGraphRetryDelay -Headers $httpResp.Headers -Attempt $maxAttempt
                                $retryDelay = [math]::Max($retryDelay, $delay)
                                Write-PraLog "Graph batch returned $httpStatus at $completed / $($RelativeUris.Count) users. Queued $($entry.Items.Count) user(s) for retry after $delay seconds." 'WARN'
                            }
                        }
                        elseif (-not $httpResp.IsSuccessStatusCode) {
                            $errText = $httpResp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                            throw "Graph batch failed ($httpStatus): $errText"
                        }
                        else {
                            $rawJson = $httpResp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                            $parsed = if ($rawJson) { $rawJson | ConvertFrom-Json -Depth 20 } else { $null }
                            $completedBatches.Add([pscustomobject]@{
                                    Items = $entry.Items
                                    Response = $parsed
                                })
                        }
                    }
                    finally {
                        if ($null -ne $httpResp) { $httpResp.Dispose() }
                    }
                }
            }
            finally {
                foreach ($entry in $inFlight) { $entry.Request.Dispose() }
            }
        }
        else {
            $singleBatch = $waveBatches[0]
            $attempt = 0
            while ($true) {
                try {
                    $response = Invoke-MgGraphRequest -Method POST -Uri "$script:PraGraph/`$batch" `
                        -Body $singleBatch.Json -ContentType 'application/json' -ErrorAction Stop
                    break
                }
                catch {
                    $attempt++
                    $httpResponse = Get-PraValue $_.Exception 'Response'
                    $status = Get-PraValue $httpResponse 'StatusCode'
                    if ($status -notin 429,503,504 -or $attempt -gt $MaxRetries) { throw }
                    $retried += $singleBatch.Items.Count
                    $headers = $null
                    if ($httpResponse -is [System.Collections.IDictionary]) { $headers = $httpResponse['Headers'] }
                    elseif ($httpResponse.PSObject.Properties['Headers']) { $headers = $httpResponse.Headers }
                    $seconds = Get-PraGraphRetryDelay -Headers $headers -Attempt $attempt
                    Write-PraLog "Graph batch returned $status at $completed / $($RelativeUris.Count) users. Retrying batch in $seconds seconds (retry $attempt / $MaxRetries)." 'WARN'
                    Start-Sleep -Seconds $seconds
                }
            }
            $completedBatches.Add([pscustomobject]@{
                    Items = $singleBatch.Items
                    Response = $response
                })
        }

        foreach ($batchResult in $completedBatches) {
            $responses = @(Get-PraValue $batchResult.Response 'responses')
            $responseById = @{}
            foreach ($part in $responses) {
                $partId = [string](Get-PraValue $part 'id')
                if ($partId) { $responseById[$partId] = $part }
            }
            foreach ($item in $batchResult.Items) {
                $part = if ($responseById.ContainsKey($item.key)) { $responseById[$item.key] } else { $null }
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
        }

        if ($null -ne $httpClient) {
            if ($retryCount -gt 0) {
                $effectiveConcurrency = [math]::Max(1, [int][math]::Floor($effectiveConcurrency / 2.0))
            }
            elseif ($effectiveConcurrency -lt $MaxConcurrency) {
                $effectiveConcurrency++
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
    if (-not (Get-Module Az.Accounts)) {
        try {
            Import-Module Az.Accounts -ErrorAction Stop
        }
        catch {
            if (-not (Get-Module -ListAvailable Az.Accounts)) {
                throw 'Az.Accounts is not installed. Run scripts/Test-Prerequisites.ps1 -Install.'
            }
            throw
        }
    }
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
        try {
            Update-AzConfig -CheckForUpgrade $false -DisplayBreakingChangeWarning $false -Scope Process -ErrorAction SilentlyContinue | Out-Null
        }
        catch { }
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
    $script:PraLogAnalyticsTokenCache = $null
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

function Get-PraLogAnalyticsToken {
    $now = [datetimeoffset]::UtcNow
    $azContext = Get-AzContext -ErrorAction SilentlyContinue
    $contextKey = if ($azContext) { "$($azContext.Tenant.Id)|$($azContext.Account.Id)" } else { '' }
    if ($null -ne $script:PraLogAnalyticsTokenCache -and
        $script:PraLogAnalyticsTokenCache.ContextKey -eq $contextKey -and
        $script:PraLogAnalyticsTokenCache.ExpiresOn -gt $now.AddMinutes(5)) {
        return $script:PraLogAnalyticsTokenCache.Token
    }
    $access = Get-AzAccessToken -ResourceUrl 'https://api.loganalytics.io' -ErrorAction Stop
    $token = Get-PraPlainToken (Get-PraValue $access 'Token')
    $expiresRaw = Get-PraValue $access 'ExpiresOn'
    $expiresOn = $now.AddMinutes(30)
    if ($expiresRaw -is [datetimeoffset]) { $expiresOn = $expiresRaw }
    elseif ($expiresRaw -is [datetime]) { $expiresOn = [datetimeoffset]$expiresRaw.ToUniversalTime() }
    $script:PraLogAnalyticsTokenCache = @{
        ContextKey = $contextKey
        Token = $token
        ExpiresOn = $expiresOn
    }
    return $token
}

function Get-PraLogAnalyticsHttpClient {
    if ($null -eq $script:PraLogAnalyticsHttpClient) {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [timespan]::FromMinutes(10)
        $script:PraLogAnalyticsHttpClient = $client
    }
    return $script:PraLogAnalyticsHttpClient
}

function ConvertFrom-PraLogAnalyticsTable {
    param($Table)
    if (-not $Table) { return @() }
    $names = @($Table.columns | ForEach-Object name)
    $objects = foreach ($row in @($Table.rows)) {
        $record = [ordered]@{}
        for ($i = 0; $i -lt $names.Count; $i++) { $record[$names[$i]] = $row[$i] }
        [pscustomobject]$record
    }
    return @($objects)
}

function ConvertFrom-PraLogAnalyticsResponse {
    param($Response)
    if (-not $Response -or -not $Response.tables -or $Response.tables.Count -eq 0) { return @() }
    return @(ConvertFrom-PraLogAnalyticsTable $Response.tables[0])
}

function Start-PraLogAnalyticsMultiQueryTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][string[]]$DatasetNames,
        [string]$Timespan = 'P180D'
    )
    $token = Get-PraLogAnalyticsToken
    $client = Get-PraLogAnalyticsHttpClient
    $uri = "https://api.loganalytics.io/v1/workspaces/$WorkspaceId/query"
    $body = @{ query = $Query; timespan = $Timespan } | ConvertTo-Json -Compress
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $uri)
    $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)
    $req.Content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
    return [pscustomobject]@{
        WorkspaceId = $WorkspaceId
        Uri = $uri
        Body = $body
        DatasetNames = $DatasetNames
        Request = $req
        Task = $client.SendAsync($req)
    }
}

function Complete-PraLogAnalyticsMultiQueryTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Handle,
        [int]$MaxRetries = 2
    )
    $req = $Handle.Request
    $task = $Handle.Task
    $attempt = 0
    try {
        while ($true) {
            $resp = $null
            try {
                $resp = $task.GetAwaiter().GetResult()
                $status = [int]$resp.StatusCode
                if ($status -in 429,503,504 -and $attempt -lt $MaxRetries) {
                    $attempt++
                    $seconds = Get-PraGraphRetryDelay -Headers $resp.Headers -Attempt $attempt
                    Write-PraLog "Log Analytics bundle returned $status. Retrying in $seconds seconds." 'WARN'
                    Start-Sleep -Seconds $seconds
                    $req.Dispose()
                    $token = Get-PraLogAnalyticsToken
                    $client = Get-PraLogAnalyticsHttpClient
                    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [string]$Handle.Uri)
                    $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)
                    $req.Content = [System.Net.Http.StringContent]::new([string]$Handle.Body, [System.Text.Encoding]::UTF8, 'application/json')
                    $task = $client.SendAsync($req)
                    continue
                }
                $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                if (-not $resp.IsSuccessStatusCode) {
                    return [pscustomobject]@{
                        Succeeded = $false
                        FatalWorkspaceError = [bool]($status -in 401, 403, 404)
                        Tables = $null
                        Error = "HTTP ${status}: $raw"
                    }
                }
                $parsed = if ($raw) { $raw | ConvertFrom-Json -Depth 20 } else { $null }
                $partialErr = Get-PraValue $parsed 'error'
                if ($null -ne $partialErr) {
                    $errCode = [string](Get-PraValue $partialErr 'code')
                    $errMsg = [string](Get-PraValue $partialErr 'message')
                    return [pscustomobject]@{
                        Succeeded = $false
                        FatalWorkspaceError = $false
                        Tables = $null
                        Error = "${errCode}: $errMsg"
                    }
                }
                $tables = @((Get-PraValue $parsed 'tables'))
                if ($tables.Count -ne $Handle.DatasetNames.Count) {
                    return [pscustomobject]@{
                        Succeeded = $false
                        FatalWorkspaceError = $false
                        Tables = $null
                        Error = "Expected $($Handle.DatasetNames.Count) result tables, received $($tables.Count)."
                    }
                }
                $mapped = [ordered]@{}
                for ($i = 0; $i -lt $Handle.DatasetNames.Count; $i++) {
                    $mapped[$Handle.DatasetNames[$i]] = @(ConvertFrom-PraLogAnalyticsTable $tables[$i])
                }
                return [pscustomobject]@{
                    Succeeded = $true
                    FatalWorkspaceError = $false
                    Tables = $mapped
                    Error = $null
                }
            }
            catch {
                return [pscustomobject]@{
                    Succeeded = $false
                    FatalWorkspaceError = $false
                    Tables = $null
                    Error = $_.Exception.Message
                }
            }
            finally {
                if ($null -ne $resp) { $resp.Dispose() }
            }
        }
    }
    finally {
        if ($null -ne $req) { $req.Dispose() }
    }
}

function Invoke-PraLogAnalyticsQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$Query,
        [string]$Timespan = 'P180D',
        [int]$MaxRetries = 3
    )
    $token = Get-PraLogAnalyticsToken
    $headers = @{ Authorization = "Bearer $token" }
    $body = @{ query = $Query; timespan = $Timespan } | ConvertTo-Json -Compress
    $uri = "https://api.loganalytics.io/v1/workspaces/$WorkspaceId/query"
    $attempt = 0
    while ($true) {
        try {
            $response = Invoke-RestMethod -Method POST -Uri $uri -Headers $headers `
                -ContentType 'application/json' -Body $body -ErrorAction Stop
            break
        }
        catch {
            $attempt++
            $httpResp = Get-PraValue $_.Exception 'Response'
            $status = Get-PraValue $httpResp 'StatusCode'
            if ($status -in 429,503,504 -and $attempt -le $MaxRetries) {
                $respHeaders = Get-PraValue $httpResp 'Headers'
                $seconds = Get-PraGraphRetryDelay -Headers $respHeaders -Attempt $attempt
                Write-PraLog "Log Analytics returned $status. Retrying in $seconds seconds." 'WARN'
                Start-Sleep -Seconds $seconds
                continue
            }
            $detail = [string]$_.ErrorDetails.Message
            if ($detail) { throw "Log Analytics query failed: $detail" }
            throw
        }
    }
    return @(ConvertFrom-PraLogAnalyticsResponse $response)
}

function Invoke-PraLogAnalyticsQueryBatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][object[]]$Queries,
        [string]$Timespan = 'P180D',
        [ValidateRange(1,5)][int]$MaxConcurrency = 4,
        [ValidateRange(0,5)][int]$MaxRetries = 3,
        [scriptblock]$OnCompleted
    )
    if ($Queries.Count -eq 0) { return @{} }
    $client = Get-PraLogAnalyticsHttpClient
    $uri = "https://api.loganalytics.io/v1/workspaces/$WorkspaceId/query"
    $queue = [System.Collections.Generic.Queue[object]]::new()
    foreach ($q in $Queries) {
        $queue.Enqueue([ordered]@{
                Name = [string](Get-PraValue $q 'Name')
                Query = [string](Get-PraValue $q 'Query')
                Attempt = 0
            })
    }
    $inFlight = @{}
    $outcomes = [ordered]@{}

    try {
        while ($queue.Count -gt 0 -or $inFlight.Count -gt 0) {
            while ($inFlight.Count -lt $MaxConcurrency -and $queue.Count -gt 0) {
                $item = $queue.Dequeue()
                $token = Get-PraLogAnalyticsToken
                $body = @{ query = $item.Query; timespan = $Timespan } | ConvertTo-Json -Compress
                $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $uri)
                $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)
                $req.Content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
                $task = $client.SendAsync($req)
                $inFlight[$task] = @{ Item = $item; Request = $req }
            }
            if ($inFlight.Count -eq 0) { break }

            $taskArray = [System.Threading.Tasks.Task[]]::new($inFlight.Count)
            $idx = 0
            foreach ($t in $inFlight.Keys) { $taskArray[$idx++] = $t }
            $finishedTask = [System.Threading.Tasks.Task]::WhenAny($taskArray).GetAwaiter().GetResult()
            $meta = $inFlight[$finishedTask]
            $inFlight.Remove($finishedTask)
            $meta.Request.Dispose()
            $item = $meta.Item

            $resp = $null
            $requeued = $false
            try {
                $resp = $finishedTask.GetAwaiter().GetResult()
                $status = [int]$resp.StatusCode
                if ($status -in 429,503,504 -and $item.Attempt -lt $MaxRetries) {
                    $item.Attempt++
                    $seconds = Get-PraGraphRetryDelay -Headers $resp.Headers -Attempt $item.Attempt
                    Write-PraLog "Log Analytics returned $status for '$($item.Name)'. Retrying in $seconds seconds (retry $($item.Attempt) / $MaxRetries)." 'WARN'
                    Start-Sleep -Seconds $seconds
                    $queue.Enqueue($item)
                    $requeued = $true
                }
                else {
                    $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                    if (-not $resp.IsSuccessStatusCode) {
                        throw "Log Analytics query failed ($status): $raw"
                    }
                    $parsed = if ($raw) { $raw | ConvertFrom-Json -Depth 20 } else { $null }
                    $rows = @(ConvertFrom-PraLogAnalyticsResponse $parsed)
                    $outcomes[$item.Name] = [pscustomobject]@{
                        Name = $item.Name
                        Rows = $rows
                        Error = $null
                    }
                }
            }
            catch {
                $outcomes[$item.Name] = [pscustomobject]@{
                    Name = $item.Name
                    Rows = @()
                    Error = $_.Exception.Message
                }
            }
            finally {
                if ($null -ne $resp) { $resp.Dispose() }
            }

            if (-not $requeued -and $OnCompleted) {
                & $OnCompleted $outcomes[$item.Name] $outcomes.Count $Queries.Count
            }
        }
    }
    finally {
        foreach ($entry in $inFlight.Values) { $entry.Request.Dispose() }
    }
    return $outcomes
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
    New-PraSnapshot, Connect-PraGraph, Invoke-PraGraphGet, Invoke-PraGraphGetStreams, `
    Invoke-PraGraphBatchGet, Connect-PraLogAnalytics, Invoke-PraLogAnalyticsQuery, `
    Invoke-PraLogAnalyticsQueryBatch, Start-PraLogAnalyticsMultiQueryTask, `
    Complete-PraLogAnalyticsMultiQueryTask, Get-PraGraphBatchHttpClient, `
    Get-PraLogAnalyticsHttpClient, Write-PraJson, New-PraManifest, Open-PraFile, Write-PraProgress

