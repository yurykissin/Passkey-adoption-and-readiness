BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/modules/PraCommon.psm1') -Force
    $script:AddedGraphStub = -not (Get-Command Invoke-MgGraphRequest -ErrorAction SilentlyContinue)
    if ($script:AddedGraphStub) {
        function global:Invoke-MgGraphRequest {
            param($Method, $Uri, $Body, $ContentType)
            throw 'Graph requests must be mocked in offline tests.'
        }
    }
    $script:AddedContextStub = -not (Get-Command Get-MgContext -ErrorAction SilentlyContinue)
    if ($script:AddedContextStub) {
        function global:Get-MgContext { throw 'Graph context must be mocked in offline tests.' }
    }
}

AfterAll {
    if ($script:AddedGraphStub) { Remove-Item Function:\Invoke-MgGraphRequest }
    if ($script:AddedContextStub) { Remove-Item Function:\Get-MgContext }
}

Describe 'Graph batch inventory' {
    BeforeEach {
        Mock Start-Sleep -ModuleName PraCommon {}
        Mock Write-PraLog -ModuleName PraCommon {}
        Mock Invoke-MgGraphRequest -ModuleName PraCommon {
            param($Body)
            $requests = @((ConvertFrom-Json $Body).requests)
            @{ responses = @($requests | ForEach-Object {
                @{ id = $_.id; status = 200; body = @{ value = @() } }
            }) }
        }
    }

    It 'batches users without duplication and reports progress before and after each request' {
        $updates = [System.Collections.Generic.List[object]]::new()
        $callback = {
            param($done, $total, $stats)
            $updates.Add(@{ done = $done; total = $total; stats = $stats })
        }.GetNewClosure()
        $uris = @(1..25 | ForEach-Object { "/users/$_/authentication/fido2Methods" })
        $results = @(Invoke-PraGraphBatchGet -RelativeUris $uris -ProgressCallback $callback)
        $results.Count | Should -Be 25
        @($results.Uri | Sort-Object -Unique).Count | Should -Be 25
        $updates.Count | Should -Be 4
        $updates[0].done | Should -Be 0
        $updates[0].stats.phase | Should -Be 'Requesting Graph'
        $updates[-1].done | Should -Be 25
        $updates[-1].stats.succeeded | Should -Be 25
        Should -Invoke Invoke-MgGraphRequest -ModuleName PraCommon -Times 2 -Exactly
    }

    It 'honors a throttled subrequest retry delay and retries only that user' {
        Mock Invoke-MgGraphRequest -ModuleName PraCommon {
            param($Body)
            $requests = @((ConvertFrom-Json $Body).requests)
            if ($requests.Count -eq 2) {
                return @{ responses = @(
                    @{ id = '0'; status = 429; headers = @{ 'Retry-After' = '17' } },
                    @{ id = '1'; status = 200; body = @{ value = @() } }
                ) }
            }
            $requests.Count | Should -Be 1
            $requests[0].id | Should -Be '0'
            @{ responses = @(@{ id = '0'; status = 200; body = @{ value = @() } }) }
        }
        $results = @(Invoke-PraGraphBatchGet -RelativeUris @('/users/a', '/users/b'))
        $results.Count | Should -Be 2
        Should -Invoke Start-Sleep -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Seconds -eq 17 }
        Should -Invoke Write-PraLog -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $Level -eq 'WARN' -and $Message -like '*queued for retry*'
        }
    }

    It 'bounds retries and explicitly warns about missing inventory results' {
        Mock Invoke-MgGraphRequest -ModuleName PraCommon {
            @{ responses = @(@{ id = '0'; status = 503 }) }
        }
        $results = @(Invoke-PraGraphBatchGet -RelativeUris @('/users/a') -MaxRetries 2)
        $results.Count | Should -Be 0
        Should -Invoke Invoke-MgGraphRequest -ModuleName PraCommon -Times 3 -Exactly
        Should -Invoke Start-Sleep -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
        Should -Invoke Start-Sleep -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Seconds -eq 4 }
        Should -Invoke Write-PraLog -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $Level -eq 'WARN' -and $Message -like '*inventory incomplete: 1 / 1*'
        }
    }

    It 'retries a transient failure of the whole batch and honors HTTP retry headers' {
        $script:GraphCalls = 0
        Mock Invoke-MgGraphRequest -ModuleName PraCommon {
            $script:GraphCalls++
            if ($script:GraphCalls -eq 1) {
                $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                [void]$response.Headers.TryAddWithoutValidation('Retry-After', '23')
                $exception = [System.Exception]::new('Throttled')
                $exception | Add-Member -NotePropertyName Response -NotePropertyValue $response
                throw $exception
            }
            @{ responses = @(@{ id = '0'; status = 200; body = @{ value = @() } }) }
        }
        $results = @(Invoke-PraGraphBatchGet -RelativeUris @('/users/a'))
        $results.Count | Should -Be 1
        Should -Invoke Invoke-MgGraphRequest -ModuleName PraCommon -Times 2 -Exactly
        Should -Invoke Start-Sleep -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Seconds -eq 23 }
    }

    It 'does not retry nontransient batch errors' {
        Mock Invoke-MgGraphRequest -ModuleName PraCommon {
            $exception = [System.Exception]::new('Forbidden')
            $exception | Add-Member -NotePropertyName Response -NotePropertyValue @{ StatusCode = 403 }
            throw $exception
        }
        { Invoke-PraGraphBatchGet -RelativeUris @('/users/a') } | Should -Throw '*Forbidden*'
        Should -Invoke Invoke-MgGraphRequest -ModuleName PraCommon -Times 1 -Exactly
        Should -Invoke Start-Sleep -ModuleName PraCommon -Times 0 -Exactly
    }

    It 'executes concurrent Graph $batch waves via HttpClient without unthrottled sleep and retries 429s' {
        if (-not ('PraTestBatchHandler' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

public sealed class PraTestBatchHandler : HttpMessageHandler {
    private int _inFlight;
    public int MaxInFlight;
    public int TotalCalls;
    private int _throttledOnce;

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
        int now = Interlocked.Increment(ref _inFlight);
        int prevMax;
        while (now > (prevMax = MaxInFlight)) {
            Interlocked.CompareExchange(ref MaxInFlight, now, prevMax);
        }
        Interlocked.Increment(ref TotalCalls);
        try {
            await Task.Delay(40, cancellationToken).ConfigureAwait(false);
            string body = await request.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
            using JsonDocument doc = JsonDocument.Parse(body);
            var sb = new StringBuilder("{\"responses\":[");
            bool first = true;
            foreach (JsonElement item in doc.RootElement.GetProperty("requests").EnumerateArray()) {
                if (!first) sb.Append(',');
                first = false;
                string id = item.GetProperty("id").GetString();
                if (id == "0" && Interlocked.CompareExchange(ref _throttledOnce, 1, 0) == 0) {
                    sb.Append("{\"id\":\"").Append(id).Append("\",\"status\":429,\"headers\":{\"Retry-After\":\"6\"}}");
                } else {
                    sb.Append("{\"id\":\"").Append(id).Append("\",\"status\":200,\"body\":{\"value\":[]}}");
                }
            }
            sb.Append("]}");
            return new HttpResponseMessage(HttpStatusCode.OK) {
                Content = new StringContent(sb.ToString(), Encoding.UTF8, "application/json")
            };
        } finally {
            Interlocked.Decrement(ref _inFlight);
        }
    }
}
'@
        }
        $handler = [PraTestBatchHandler]::new()
        $client = [System.Net.Http.HttpClient]::new($handler)
        try {
            Mock Get-PraGraphBatchHttpClient -ModuleName PraCommon { $client }
            $uris = @(1..60 | ForEach-Object { "/users/$_/authentication/fido2Methods" })
            $results = @(Invoke-PraGraphBatchGet -RelativeUris $uris -BatchSize 20 -MaxConcurrency 3)
            $results.Count | Should -Be 60
            @($results.Uri | Sort-Object -Unique).Count | Should -Be 60
            $handler.MaxInFlight | Should -BeGreaterThan 1
            $handler.TotalCalls | Should -Be 4
            Should -Invoke Start-Sleep -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Seconds -eq 6 }
        }
        finally {
            $client.Dispose()
            $handler.Dispose()
        }
    }
}

Describe 'Passkey inventory collection progress' {
    BeforeAll {
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/modules/PraQueries.psm1') -Force
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/modules/PraCollect.psm1') -Force
    }

    It 'skips per-user Graph batch calls by default in fast bulk mode' {
        Mock Get-MgContext -ModuleName PraCollect { @{ TenantId = 'synthetic'; Account = 'test' } }
        Mock Get-PraAutomaticWorkforceGroups -ModuleName PraCollect { @{ catalog = @(); memberships = @() } }
        Mock Write-PraLog -ModuleName PraCollect {}
        Mock Write-PraProgress -ModuleName PraCollect {}
        Mock Invoke-PraGraphGet -ModuleName PraCollect {
            param($Uri)
            if ($Uri -like '*/users?*') { return @{ id = 'a'; accountEnabled = $true } }
            if ($Uri -like '*userRegistrationDetails?*') { return @{ id = 'a'; methodsRegistered = @('fido2') } }
            return @()
        }
        Mock Invoke-MgGraphRequest -ModuleName PraCommon { throw 'Batch endpoint should not be called in bulk mode.' }
        $evidence = Get-PraTenantEvidence -SkipLogAnalytics
        $evidence.collection.passkeyInventoryMode | Should -Be 'bulk'
        $evidence.collection.detailedPasskeyInventory | Should -BeFalse
        $evidence.fido2Methods.Count | Should -Be 0
        Should -Invoke Invoke-MgGraphRequest -ModuleName PraCommon -Times 0 -Exactly
    }

    It 'logs elapsed time and result counts and clears the progress display in detailed mode' {
        Mock Get-MgContext -ModuleName PraCollect { @{ TenantId = 'synthetic'; Account = 'test' } }
        Mock Get-PraAutomaticWorkforceGroups -ModuleName PraCollect { @{ catalog = @(); memberships = @() } }
        Mock Write-PraLog -ModuleName PraCollect {}
        Mock Write-PraProgress -ModuleName PraCollect {}
        Mock Invoke-PraGraphGet -ModuleName PraCollect {
            param($Uri)
            if ($Uri -like '*/users?*') { return @{ id = 'a'; accountEnabled = $true } }
            if ($Uri -like '*userRegistrationDetails?*') { return @{ id = 'a'; methodsRegistered = @('fido2') } }
            return @()
        }
        Mock Invoke-MgGraphRequest -ModuleName PraCommon {
            @{ responses = @(@{
                id = '0'; status = 200
                body = @{ value = @(@{ id = 'key'; model = 'Synthetic key' }) }
            }) }
        }
        $evidence = Get-PraTenantEvidence -DetailedPasskeyInventory -SkipLogAnalytics
        $evidence.collection.passkeyInventoryMode | Should -Be 'detailed'
        $evidence.fido2Methods.Count | Should -Be 1
        $evidence.fido2Methods[0].userId | Should -Be 'a'
        Should -Invoke Write-PraLog -ModuleName PraCollect -Times 1 -Exactly -ParameterFilter {
            $Message -like '*1 / 1 users processed; 1 succeeded; 0 failed;*elapsed*ETA*'
        }
        Should -Invoke Write-PraProgress -ModuleName PraCollect -Times 1 -Exactly -ParameterFilter {
            $Current -eq 1 -and $Total -eq 1 -and -not $Completed
        }
        Should -Invoke Write-PraProgress -ModuleName PraCollect -Times 1 -Exactly -ParameterFilter { $Completed }
    }

    It 'reuses unchanged baseline FIDO2 methods and queries only updated or new candidates' {
        $baselineFile = Join-Path $TestDrive 'baseline-evidence.json'
        @{
            tenant = @{ id = 'synthetic' }
            collection = @{ passkeyInventoryMode = 'detailed' }
            registrationDetails = @(
                @{ id = 'unchanged'; methodsRegistered = @('fido2'); lastUpdatedDateTime = '2026-06-01T00:00:00Z' },
                @{ id = 'updated'; methodsRegistered = @('fido2'); lastUpdatedDateTime = '2026-06-01T00:00:00Z' }
            )
            fido2Methods = @(
                @{ userId = 'unchanged'; id = 'cached-key'; createdDateTime = '2026-05-01T00:00:00Z'; model = 'CachedKey' },
                @{ userId = 'updated'; id = 'stale-key'; createdDateTime = '2026-05-01T00:00:00Z'; model = 'StaleKey' }
            )
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $baselineFile -Encoding utf8

        Mock Get-MgContext -ModuleName PraCollect { @{ TenantId = 'synthetic'; Account = 'test' } }
        Mock Get-PraAutomaticWorkforceGroups -ModuleName PraCollect { @{ catalog = @(); memberships = @() } }
        Mock Write-PraLog -ModuleName PraCollect {}
        Mock Write-PraProgress -ModuleName PraCollect {}
        Mock Invoke-PraGraphGet -ModuleName PraCollect {
            param($Uri)
            if ($Uri -like '*/users?*') {
                return @(
                    @{ id = 'unchanged'; accountEnabled = $true },
                    @{ id = 'updated'; accountEnabled = $true },
                    @{ id = 'newuser'; accountEnabled = $true }
                )
            }
            if ($Uri -like '*userRegistrationDetails?*') {
                return @(
                    @{ id = 'unchanged'; methodsRegistered = @('fido2'); lastUpdatedDateTime = '2026-06-01T00:00:00Z' },
                    @{ id = 'updated'; methodsRegistered = @('fido2'); lastUpdatedDateTime = '2026-06-02T00:00:00Z' },
                    @{ id = 'newuser'; methodsRegistered = @('passKeyDeviceBound'); lastUpdatedDateTime = '2026-06-02T00:00:00Z' }
                )
            }
            return @()
        }
        $script:RequestedBatchUrls = @()
        Mock Invoke-MgGraphRequest -ModuleName PraCommon {
            param($Body)
            $reqs = @((ConvertFrom-Json $Body).requests)
            $script:RequestedBatchUrls += @($reqs.url)
            @{ responses = @($reqs | ForEach-Object {
                $uid = ($_.url -split '/')[2]
                @{ id = $_.id; status = 200; body = @{ value = @(@{ id = "fresh-$uid"; model = 'FreshKey' }) } }
            }) }
        }

        $evidence = Get-PraTenantEvidence -DetailedPasskeyInventory -BaselineEvidencePath $baselineFile -SkipLogAnalytics
        $script:RequestedBatchUrls | Should -Not -Contain '/users/unchanged/authentication/fido2Methods'
        $script:RequestedBatchUrls.Count | Should -Be 2
        $evidence.fido2Methods.Count | Should -Be 3
        @($evidence.fido2Methods | Where-Object userId -eq 'unchanged')[0].id | Should -Be 'cached-key'
        @($evidence.fido2Methods | Where-Object userId -eq 'updated')[0].id | Should -Be 'fresh-updated'
        @($evidence.fido2Methods | Where-Object userId -eq 'newuser')[0].id | Should -Be 'fresh-newuser'
    }
}

Describe 'Paged Graph export progress' {
    BeforeEach {
        Mock Write-Progress -ModuleName PraCommon {}
        Mock Invoke-MgGraphRequest -ModuleName PraCommon {
            param($Uri)
            if ($Uri -eq 'https://example.test/first') {
                return @{
                    value = @(@{ id = 'a' })
                    '@odata.count' = 2
                    '@odata.nextLink' = 'https://example.test/last'
                }
            }
            return @{ value = @(@{ id = 'b' }) }
        }
    }

    It 'shows received items against the service count and finishes at 100 percent' {
        $rows = @(Invoke-PraGraphGet -Uri 'https://example.test/first' -Activity 'Users')
        $rows.Count | Should -Be 2
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $PercentComplete -eq 50 -and $Activity -like '*1 / 2 items (50%)*'
        }
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $PercentComplete -eq 100 -and $Status -like '2 / 2 items (100%)*' -and -not $Completed
        }
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Completed }
    }

    It 'does not invent totals when Graph omits the count, including an empty final page' {
        Mock Invoke-MgGraphRequest -ModuleName PraCommon {
            param($Uri)
            if ($Uri -eq 'https://example.test/first') {
                return @{ value = @(@{ id = 'a' }); '@odata.nextLink' = 'https://example.test/last' }
            }
            return @{ value = @() }
        }
        $rows = @(Invoke-PraGraphGet -Uri 'https://example.test/first')
        $rows.Count | Should -Be 1
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $PercentComplete -eq -1 -and $Status -like '1 / unknown*'
        }
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter {
            $PercentComplete -eq 100 -and $Status -like '1 / 1*' -and -not $Completed
        }
    }

    It 'clears progress and propagates an export failure without displaying success' {
        Mock Invoke-MgGraphRequest -ModuleName PraCommon { throw 'Synthetic failure' }
        { Invoke-PraGraphGet -Uri 'https://example.test/first' } | Should -Throw '*Synthetic failure*'
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 1 -Exactly -ParameterFilter { $Completed }
        Should -Invoke Write-Progress -ModuleName PraCommon -Times 0 -Exactly -ParameterFilter {
            $PercentComplete -eq 100 -and -not $Completed
        }
    }
}

Describe 'Partitioned Log Analytics export progress' {
    It 'reports completed partitions and clears progress after an error' {
        Mock Write-PraLog -ModuleName PraCollect {}
        Mock Write-PraProgress -ModuleName PraCollect {}
        Mock Invoke-PraLogAnalyticsQuery -ModuleName PraCollect {
            param($Query)
            switch ($Query) {
                'count' { return @{ Count = 300001 } }
                'partition 0 of 2' { return @{ userId = 'a' } }
                default { throw 'Partition failed' }
            }
        }
        InModuleScope PraCollect {
            $definition = @{ Name = 'UserDetail'; CountQuery = 'count'; QueryTemplate = 'partition __PARTITION__ of __PARTITIONS__' }
            { Get-PraPartitionedUserDetail -WorkspaceId 'synthetic' -Definition $definition -Days 30 } |
                Should -Throw '*Partition failed*'
        }
        Should -Invoke Write-PraProgress -ModuleName PraCollect -Times 2 -Exactly -ParameterFilter {
            $Current -eq 1 -and $Total -eq 2 -and -not $Completed
        }
        Should -Invoke Write-PraProgress -ModuleName PraCollect -Times 1 -Exactly -ParameterFilter { $Completed }
        Should -Invoke Write-PraProgress -ModuleName PraCollect -Times 0 -Exactly -ParameterFilter {
            $Current -eq 2 -and $Total -eq 2 -and -not $Completed
        }
    }

    It 'collects small user-detail datasets in a single probe query without a separate count scan' {
        Mock Write-PraLog -ModuleName PraCollect {}
        Mock Write-PraProgress -ModuleName PraCollect {}
        Mock Invoke-PraLogAnalyticsQuery -ModuleName PraCollect {
            param($Query)
            if ($Query -eq 'probe') { return @(@{ UserId = 'u1' }, @{ UserId = 'u2' }) }
            throw 'CountQuery or partition query should not run when probe fits in one pass.'
        }
        $rows = InModuleScope PraCollect {
            $definition = @{
                Name = 'UserDetail'
                ProbeQuery = 'probe'
                CountQuery = 'count'
                QueryTemplate = 'partition __PARTITION__ of __PARTITIONS__'
            }
            @(Get-PraPartitionedUserDetail -WorkspaceId 'synthetic' -Definition $definition -Days 30)
        }
        $rows.Count | Should -Be 2
        Should -Invoke Invoke-PraLogAnalyticsQuery -ModuleName PraCollect -Times 1 -Exactly
    }

    It 'executes Log Analytics queries concurrently while reusing a cached bearer token' {
        if (-not ('PraTestLaHandler' -as [type])) {
            Add-Type -TypeDefinition @'
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public sealed class PraTestLaHandler : HttpMessageHandler {
    private int _inFlight;
    public int MaxInFlight;

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
        int now = Interlocked.Increment(ref _inFlight);
        int prev;
        while (now > (prev = MaxInFlight)) {
            Interlocked.CompareExchange(ref MaxInFlight, now, prev);
        }
        try {
            await Task.Delay(35, cancellationToken).ConfigureAwait(false);
            const string payload = "{\"tables\":[{\"columns\":[{\"name\":\"UserId\"}],\"rows\":[[\"u1\"]]}]}";
            return new HttpResponseMessage(HttpStatusCode.OK) {
                Content = new StringContent(payload, Encoding.UTF8, "application/json")
            };
        } finally {
            Interlocked.Decrement(ref _inFlight);
        }
    }
}
'@
        }
        $laHandler = [PraTestLaHandler]::new()
        $laClient = [System.Net.Http.HttpClient]::new($laHandler)
        $addedAzContext = -not (Get-Command Get-AzContext -ErrorAction SilentlyContinue)
        $addedAzToken = -not (Get-Command Get-AzAccessToken -ErrorAction SilentlyContinue)
        if ($addedAzContext) { function global:Get-AzContext { $null } }
        if ($addedAzToken) { function global:Get-AzAccessToken { param($ResourceUrl) throw 'Unmocked' } }
        try {
            InModuleScope PraCommon { $script:PraLogAnalyticsTokenCache = $null }
            Mock Get-AzContext -ModuleName PraCommon { @{ Tenant = @{ Id = 't1' }; Account = @{ Id = 'a1' } } }
            Mock Get-AzAccessToken -ModuleName PraCommon {
                @{ Token = 'synthetic-token'; ExpiresOn = [datetimeoffset]::UtcNow.AddHours(1) }
            }
            Mock Get-PraLogAnalyticsHttpClient -ModuleName PraCommon { $laClient }

            $queries = @(1..6 | ForEach-Object { @{ Name = "q$_"; Query = "SigninLogs | take $_" } })
            $completedNames = [System.Collections.Generic.List[string]]::new()
            $outcomes = Invoke-PraLogAnalyticsQueryBatch -WorkspaceId 'ws-test' -Queries $queries `
                -MaxConcurrency 3 -OnCompleted { param($o) $completedNames.Add($o.Name) }
            $outcomes.Count | Should -Be 6
            $completedNames.Count | Should -Be 6
            $laHandler.MaxInFlight | Should -BeGreaterThan 1
            $outcomes['q1'].Rows[0].UserId | Should -Be 'u1'
            Should -Invoke Get-AzAccessToken -ModuleName PraCommon -Times 1 -Exactly
        }
        finally {
            InModuleScope PraCommon { $script:PraLogAnalyticsTokenCache = $null }
            $laClient.Dispose()
            $laHandler.Dispose()
            if ($addedAzContext) { Remove-Item Function:\Get-AzContext }
            if ($addedAzToken) { Remove-Item Function:\Get-AzAccessToken }
        }
    }

    It 'overlaps concurrent Graph streams with single-pass Log Analytics multi-table collection' {
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/modules/PraQueries.psm1') -Force
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/modules/PraCollect.psm1') -Force
        if (-not ('PraTestStreamGraphHandler' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public sealed class PraTestStreamGraphHandler : HttpMessageHandler {
    private int _inFlight;
    public int MaxInFlight;
    public int FidoConfigCalls;

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
        int now = Interlocked.Increment(ref _inFlight);
        int prev;
        while (now > (prev = MaxInFlight)) {
            Interlocked.CompareExchange(ref MaxInFlight, now, prev);
        }
        try {
            await Task.Delay(40, cancellationToken).ConfigureAwait(false);
            string url = request.RequestUri.ToString();
            string payload;
            if (url.Contains("/users?")) {
                payload = "{\"value\":[{\"id\":\"u1\",\"accountEnabled\":true}],\"@odata.nextLink\":\"https://graph.microsoft.com/v1.0/usersPage2\"}";
            } else if (url.Contains("/usersPage2")) {
                payload = "{\"value\":[{\"id\":\"u2\",\"accountEnabled\":true}]}";
            } else if (url.Contains("userRegistrationDetails")) {
                payload = "{\"value\":[{\"id\":\"u1\",\"methodsRegistered\":[\"fido2\"]}]}";
            } else if (url.Contains("authenticationMethodConfigurations/fido2")) {
                Interlocked.Increment(ref FidoConfigCalls);
                payload = "{\"id\":\"Fido2\",\"state\":\"enabled\"}";
            } else if (url.Contains("authenticationMethodsPolicy")) {
                payload = "{\"id\":\"authenticationMethodsPolicy\",\"authenticationMethodConfigurations\":[{\"id\":\"Fido2\",\"state\":\"enabled\"}]}";
            } else if (url.Contains("riskyUsers")) {
                return new HttpResponseMessage(HttpStatusCode.Forbidden) {
                    Content = new StringContent("{\"error\":{\"message\":\"No P2\"}}", Encoding.UTF8, "application/json")
                };
            } else if (url.Contains("groups/delta")) {
                payload = "{\"value\":[{\"id\":\"g1\",\"displayName\":\"Pilot\",\"members@delta\":[{\"id\":\"u1\"}]}]}";
            } else {
                payload = "{\"value\":[]}";
            }
            return new HttpResponseMessage(HttpStatusCode.OK) {
                Content = new StringContent(payload, Encoding.UTF8, "application/json")
            };
        } finally {
            Interlocked.Decrement(ref _inFlight);
        }
    }
}

public sealed class PraTestMultiLaHandler : HttpMessageHandler {
    public int Calls;
    private readonly int _tableCount;
    private readonly bool _returnPartialError;

    public PraTestMultiLaHandler(int tableCount, bool returnPartialError) {
        _tableCount = tableCount;
        _returnPartialError = returnPartialError;
    }

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
        int callNum = Interlocked.Increment(ref Calls);
        await Task.Delay(50, cancellationToken).ConfigureAwait(false);
        if (_returnPartialError && callNum == 1) {
            const string errPayload = "{\"error\":{\"code\":\"PartialError\",\"message\":\"Row limit exceeded\"},\"tables\":[]}";
            return new HttpResponseMessage(HttpStatusCode.OK) {
                Content = new StringContent(errPayload, Encoding.UTF8, "application/json")
            };
        }
        if (_returnPartialError) {
            const string singlePayload = "{\"tables\":[{\"columns\":[{\"name\":\"UserId\"}],\"rows\":[[\"u1\"]]}]}";
            return new HttpResponseMessage(HttpStatusCode.OK) {
                Content = new StringContent(singlePayload, Encoding.UTF8, "application/json")
            };
        }
        var sb = new StringBuilder("{\"tables\":[");
        for (int i = 0; i < _tableCount; i++) {
            if (i > 0) sb.Append(',');
            sb.Append("{\"columns\":[{\"name\":\"UserId\"}],\"rows\":[[\"u1\"]]}");
        }
        sb.Append("]}");
        return new HttpResponseMessage(HttpStatusCode.OK) {
            Content = new StringContent(sb.ToString(), Encoding.UTF8, "application/json")
        };
    }
}
'@
        }

        $bundle = Get-PraCombinedLogAnalyticsBundle -Days 180
        $gHandler = [PraTestStreamGraphHandler]::new()
        $gClient = [System.Net.Http.HttpClient]::new($gHandler)
        $mHandler = [PraTestMultiLaHandler]::new($bundle.DatasetNames.Count, $false)
        $mClient = [System.Net.Http.HttpClient]::new($mHandler)

        $addedAzContext = -not (Get-Command Get-AzContext -ErrorAction SilentlyContinue)
        $addedAzToken = -not (Get-Command Get-AzAccessToken -ErrorAction SilentlyContinue)
        if ($addedAzContext) { function global:Get-AzContext { $null } }
        if ($addedAzToken) { function global:Get-AzAccessToken { param($ResourceUrl) throw 'Unmocked' } }
        try {
            InModuleScope PraCommon { $script:PraLogAnalyticsTokenCache = $null }
            Mock Get-MgContext -ModuleName PraCollect { @{ TenantId = 'synthetic'; Account = 'test' } }
            Mock Write-PraLog -ModuleName PraCollect {}
            Mock Write-PraLog -ModuleName PraCommon {}
            Mock Write-PraProgress -ModuleName PraCollect {}
            Mock Write-PraProgress -ModuleName PraCommon {}
            Mock Get-AzContext -ModuleName PraCommon { @{ Tenant = @{ Id = 't1' }; Account = @{ Id = 'a1' } } }
            Mock Get-AzAccessToken -ModuleName PraCommon {
                @{ Token = 'synthetic-token'; ExpiresOn = [datetimeoffset]::UtcNow.AddHours(1) }
            }
            Mock Get-PraGraphBatchHttpClient -ModuleName PraCommon { $gClient }
            Mock Get-PraGraphBatchHttpClient -ModuleName PraCollect { $gClient }
            Mock Get-PraLogAnalyticsHttpClient -ModuleName PraCommon { $mClient }

            $evidence = Get-PraTenantEvidence -WorkspaceId 'ws-test' -Days 180
            $gHandler.MaxInFlight | Should -BeGreaterThan 1
            $gHandler.FidoConfigCalls | Should -Be 0
            $mHandler.Calls | Should -Be 1
            $evidence.users.Count | Should -Be 2
            $evidence.fido2Configuration.state | Should -Be 'enabled'
            $evidence.workforceGroups.Count | Should -Be 1
            $evidence.logAnalytics.Keys.Count | Should -Be 17
        }
        finally {
            InModuleScope PraCommon { $script:PraLogAnalyticsTokenCache = $null }
            $gClient.Dispose(); $gHandler.Dispose()
            $mClient.Dispose(); $mHandler.Dispose()
            if ($addedAzContext) { Remove-Item Function:\Get-AzContext }
            if ($addedAzToken) { Remove-Item Function:\Get-AzAccessToken }
        }
    }

    It 'falls back to per-dataset concurrent queries when single-pass bundle reports PartialError' {
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/modules/PraQueries.psm1') -Force
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/modules/PraCollect.psm1') -Force
        $bundle = Get-PraCombinedLogAnalyticsBundle -Days 180
        $gHandler = [PraTestStreamGraphHandler]::new()
        $gClient = [System.Net.Http.HttpClient]::new($gHandler)
        $mHandler = [PraTestMultiLaHandler]::new($bundle.DatasetNames.Count, $true)
        $mClient = [System.Net.Http.HttpClient]::new($mHandler)

        $addedAzContext = -not (Get-Command Get-AzContext -ErrorAction SilentlyContinue)
        $addedAzToken = -not (Get-Command Get-AzAccessToken -ErrorAction SilentlyContinue)
        if ($addedAzContext) { function global:Get-AzContext { $null } }
        if ($addedAzToken) { function global:Get-AzAccessToken { param($ResourceUrl) throw 'Unmocked' } }
        try {
            InModuleScope PraCommon { $script:PraLogAnalyticsTokenCache = $null }
            Mock Get-MgContext -ModuleName PraCollect { @{ TenantId = 'synthetic'; Account = 'test' } }
            Mock Write-PraLog -ModuleName PraCollect {}
            Mock Write-PraLog -ModuleName PraCommon {}
            Mock Write-PraProgress -ModuleName PraCollect {}
            Mock Write-PraProgress -ModuleName PraCommon {}
            Mock Get-AzContext -ModuleName PraCommon { @{ Tenant = @{ Id = 't1' }; Account = @{ Id = 'a1' } } }
            Mock Get-AzAccessToken -ModuleName PraCommon {
                @{ Token = 'synthetic-token'; ExpiresOn = [datetimeoffset]::UtcNow.AddHours(1) }
            }
            Mock Get-PraGraphBatchHttpClient -ModuleName PraCommon { $gClient }
            Mock Get-PraGraphBatchHttpClient -ModuleName PraCollect { $gClient }
            Mock Get-PraLogAnalyticsHttpClient -ModuleName PraCommon { $mClient }

            $evidence = Get-PraTenantEvidence -WorkspaceId 'ws-test' -Days 180
            $mHandler.Calls | Should -Be 18
            $evidence.logAnalytics.Keys.Count | Should -Be 17
        }
        finally {
            InModuleScope PraCommon { $script:PraLogAnalyticsTokenCache = $null }
            $gClient.Dispose(); $gHandler.Dispose()
            $mClient.Dispose(); $mHandler.Dispose()
            if ($addedAzContext) { Remove-Item Function:\Get-AzContext }
            if ($addedAzToken) { Remove-Item Function:\Get-AzAccessToken }
        }
    }
}
