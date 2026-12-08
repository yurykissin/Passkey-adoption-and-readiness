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
}

Describe 'Passkey inventory collection progress' {
    BeforeAll {
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/modules/PraCollect.psm1') -Force
    }

    It 'logs elapsed time and result counts and clears the progress display' {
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
        $evidence = Get-PraTenantEvidence -SkipLogAnalytics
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
}
