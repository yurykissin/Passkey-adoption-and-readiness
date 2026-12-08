Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertFrom-PraGroupDeltaRows {
    param(
        [Parameter()][AllowEmptyCollection()][object[]]$Rows = @(),
        [Parameter()][AllowEmptyCollection()][object[]]$Users = @()
    )
    $userIds = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($user in @($Users)) { [void]$userIds.Add([string](Get-PraValue $user 'id')) }
    $groups = @{}
    foreach ($row in @($Rows)) {
        $groupId = [string](Get-PraValue $row 'id')
        if (-not $groupId) { continue }
        if (-not $groups.ContainsKey($groupId)) {
            $groups[$groupId] = [ordered]@{
                id = $groupId
                displayName = [string](Get-PraValue $row 'displayName')
                members = [System.Collections.Generic.HashSet[string]]::new()
            }
        }
        elseif (Get-PraValue $row 'displayName') {
            $groups[$groupId].displayName = [string](Get-PraValue $row 'displayName')
        }
        $members = Get-PraValue $row 'members@delta'
        if ($null -eq $members) { $members = Get-PraValue $row 'members' }
        foreach ($member in @($members)) {
            $memberId = [string](Get-PraValue $member 'id')
            if (-not $memberId) { continue }
            if (Get-PraValue $member '@removed') {
                [void]$groups[$groupId].members.Remove($memberId)
            }
            else { [void]$groups[$groupId].members.Add($memberId) }
        }
    }

    $catalog = [System.Collections.Generic.List[object]]::new()
    $memberships = [System.Collections.Generic.List[object]]::new()
    $current = 0
    try {
        Write-PraProgress -Activity 'Resolving workforce memberships' -Total $groups.Count -Unit 'groups'
        foreach ($entry in @($groups.Values | Sort-Object displayName, id)) {
            $resolvedUsers = [System.Collections.Generic.HashSet[string]]::new()
            $seenGroups = [System.Collections.Generic.HashSet[string]]::new()
            $pendingGroups = [System.Collections.Generic.Stack[string]]::new()
            $pendingGroups.Push($entry.id)
            while ($pendingGroups.Count -gt 0) {
                $currentGroupId = $pendingGroups.Pop()
                if (-not $seenGroups.Add($currentGroupId)) { continue }
                foreach ($memberId in $groups[$currentGroupId].members) {
                    if ($userIds.Contains($memberId)) { [void]$resolvedUsers.Add($memberId) }
                    elseif ($groups.ContainsKey($memberId)) { $pendingGroups.Push($memberId) }
                }
            }
            $current++
            Write-PraProgress -Activity 'Resolving workforce memberships' -Current $current `
                -Total $groups.Count -Unit 'groups'
            if ($resolvedUsers.Count -eq 0) { continue }
            $name = if ($entry.displayName) { $entry.displayName } else { $entry.id }
            $catalog.Add([pscustomobject]@{
                    id = $entry.id
                    displayName = $name
                    memberCount = $resolvedUsers.Count
                })
            foreach ($userId in $resolvedUsers) {
                $memberships.Add([pscustomobject]@{
                        cohort = $name
                        groupId = $entry.id
                        userId = $userId
                    })
            }
        }
    }
    finally { Write-PraProgress -Activity 'Resolving workforce memberships' -Completed }
    Write-PraLog "Discovered $($catalog.Count) Entra groups containing $($memberships.Count) direct user memberships." 'OK'
    return [ordered]@{ catalog=@($catalog); memberships=@($memberships) }
}

function Get-PraAutomaticWorkforceGroups {
    param([Parameter(Mandatory)][object[]]$Users)
    Write-PraLog 'Discovering Entra groups and direct user memberships.' 'INFO'
    $rows = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/groups/delta?$select=id,displayName,members' `
            -Activity 'Exporting workforce groups and memberships')
    return (ConvertFrom-PraGroupDeltaRows -Rows $rows -Users $Users)
}

function Format-PraTimestampKey {
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime.ToString('o') }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('o') }
    $text = [string]$Value
    if (-not $text) { return '' }
    $dto = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse(
            $text,
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal,
            [ref]$dto)) {
        return $dto.UtcDateTime.ToString('o')
    }
    return $text
}

function Resolve-PraBaselineInventory {
    param([string]$BaselineEvidencePath, [string]$TenantId)
    if (-not $BaselineEvidencePath) { return $null }
    $resolvedPath = $BaselineEvidencePath
    if (Test-Path -LiteralPath $BaselineEvidencePath -PathType Container) {
        $resolvedPath = Join-Path $BaselineEvidencePath 'raw/evidence.json'
    }
    if (-not (Test-Path -LiteralPath $resolvedPath -PathType Leaf)) {
        Write-PraLog "Baseline evidence not found at '$resolvedPath'; running full candidate inventory." 'WARN'
        return $null
    }
    $baseline = Get-Content -LiteralPath $resolvedPath -Raw | ConvertFrom-Json -Depth 30
    $baselineTenant = [string](Get-PraValue (Get-PraValue $baseline 'tenant') 'id')
    if ($TenantId -and $baselineTenant -and $baselineTenant -ne $TenantId) {
        Write-PraLog "Baseline evidence tenant '$baselineTenant' does not match current tenant '$TenantId'; ignoring baseline." 'WARN'
        return $null
    }
    $baselineCollection = Get-PraValue $baseline 'collection'
    $baselineMode = [string](Get-PraValue $baselineCollection 'passkeyInventoryMode')
    if ($baselineMode -eq 'bulk') {
        Write-PraLog 'Baseline evidence used bulk registration mode without per-user FIDO2 methods; running candidate inventory.' 'WARN'
        return $null
    }
    $lastUpdated = @{}
    foreach ($reg in @((Get-PraValue $baseline 'registrationDetails'))) {
        $uid = [string](Get-PraValue $reg 'id')
        $stamp = Format-PraTimestampKey (Get-PraValue $reg 'lastUpdatedDateTime')
        if ($uid -and $stamp) { $lastUpdated[$uid] = $stamp }
    }
    $methodsByUser = @{}
    foreach ($method in @((Get-PraValue $baseline 'fido2Methods'))) {
        $uid = [string](Get-PraValue $method 'userId')
        if (-not $uid) { continue }
        if (-not $methodsByUser.ContainsKey($uid)) {
            $methodsByUser[$uid] = [System.Collections.Generic.List[object]]::new()
        }
        $methodsByUser[$uid].Add($method)
    }
    return [pscustomobject]@{
        LastUpdated = $lastUpdated
        MethodsByUser = $methodsByUser
    }
}

function Get-PraPartitionedUserDetail {
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)]$Definition,
        [int]$Days,
        [switch]$SkipProbe
    )
    $activity = "Exporting $($Definition.Name)"
    try {
        $probeQuery = [string](Get-PraValue $Definition 'ProbeQuery')
        if (-not $SkipProbe -and $probeQuery) {
            Write-PraProgress -Activity $activity -Total 1 -Unit 'queries'
            $probeRows = @(Invoke-PraLogAnalyticsQuery -WorkspaceId $WorkspaceId `
                    -Query $probeQuery -Timespan "P${Days}D")
            if ($probeRows.Count -le 300000) {
                Write-PraProgress -Activity $activity -Current 1 -Total 1 `
                    -Unit 'queries' -Detail "$($probeRows.Count) rows received"
                return @($probeRows)
            }
        }
        Write-PraProgress -Activity $activity -Total 1 -Unit 'count queries'
        $countRows = @(Invoke-PraLogAnalyticsQuery -WorkspaceId $WorkspaceId `
                -Query $Definition.CountQuery -Timespan "P${Days}D")
        $estimatedRows = if ($countRows.Count -gt 0) { [long](Get-PraValue $countRows[0] 'Count') } else { 0 }
        if ($estimatedRows -le 0) {
            Write-PraProgress -Activity $activity -Total 0 -Unit 'partitions'
            return @()
        }
        $partitions = [math]::Max(1, [math]::Ceiling($estimatedRows / 300000.0))
        if ($partitions -gt 128) {
            throw "Dataset '$($Definition.Name)' requires $partitions partitions for $estimatedRows rows, above the safety limit of 128."
        }
        Write-PraLog "Collecting $($Definition.Name): $estimatedRows estimated rows across $partitions partition(s)." 'INFO'
        $results = [System.Collections.Generic.List[object]]::new()
        for ($partition = 0; $partition -lt $partitions; $partition++) {
            Write-PraProgress -Activity $activity -Current $partition -Total $partitions `
                -Unit 'partitions' -Detail "$($results.Count) rows received"
            $query = $Definition.QueryTemplate.
            Replace('__PARTITIONS__', [string]$partitions).
            Replace('__PARTITION__', [string]$partition)
            foreach ($row in @(Invoke-PraLogAnalyticsQuery -WorkspaceId $WorkspaceId `
                        -Query $query -Timespan "P${Days}D")) {
                $results.Add($row)
            }
            Write-PraProgress -Activity $activity -Current ($partition + 1) -Total $partitions `
                -Unit 'partitions' -Detail "$($results.Count) rows received"
        }
        return @($results)
    }
    finally { Write-PraProgress -Activity $activity -Completed }
}

function Get-PraTenantEvidence {
    [CmdletBinding()]
    param(
        [string]$WorkspaceId,
        [int]$Days = 180,
        [string]$CohortMapPath,
        [switch]$DetailedPasskeyInventory,
        [switch]$FullPasskeyScan,
        [string]$BaselineEvidencePath,
        [ValidateRange(1,16)][int]$BatchConcurrency = 8,
        [ValidateRange(1,5)][int]$LogAnalyticsConcurrency = 4,
        [switch]$SkipLogAnalytics
    )
    $context = Get-MgContext
    if (-not $context) { throw 'A Microsoft Graph context is required.' }
    if (-not $SkipLogAnalytics -and -not $WorkspaceId) {
        throw 'WorkspaceId is required unless -SkipLogAnalytics is used.'
    }

    $inventoryMode = if ($FullPasskeyScan) { 'full' }
    elseif ($DetailedPasskeyInventory) { 'detailed' }
    else { 'bulk' }

    $laMultiHandle = $null
    try {
        if (-not $SkipLogAnalytics) {
            $laBundle = Get-PraCombinedLogAnalyticsBundle -Days $Days
            try {
                Write-PraLog 'Starting single-pass Log Analytics query in parallel with Microsoft Graph exports.' 'INFO'
                $laMultiHandle = Start-PraLogAnalyticsMultiQueryTask -WorkspaceId $WorkspaceId `
                    -Query $laBundle.Query -DatasetNames $laBundle.DatasetNames -Timespan "P${Days}D"
            }
            catch {
                Write-PraLog "Parallel Log Analytics start unavailable ($($_.Exception.Message)); will run concurrent per-dataset queries." 'WARN'
            }
        }

        $users = @()
        $registration = @()
        $caPolicies = @()
        $authPolicy = $null
        $fidoConfig = $null
        $riskyUsers = @()
        $workforceGroups = @()
        $cohorts = @()

        $useConcurrentGraph = $null -ne (Get-PraGraphBatchHttpClient)
        if ($useConcurrentGraph) {
            Write-PraLog 'Collecting Microsoft Graph users, registrations, policies, risk, and groups concurrently.' 'INFO'
            $graphStreams = Invoke-PraGraphGetStreams -Activity 'Microsoft Graph exports' -Streams @(
                @{ Name = 'users'; Uri = 'https://graph.microsoft.com/v1.0/users?$select=id,userPrincipalName,displayName,accountEnabled,userType&$top=999' }
                @{ Name = 'registration'; Uri = 'https://graph.microsoft.com/v1.0/reports/authenticationMethods/userRegistrationDetails?$top=999' }
                @{ Name = 'caPolicies'; Uri = 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies'; Headers = @{ Prefer = 'include-unknown-enum-members' } }
                @{ Name = 'authPolicy'; Uri = 'https://graph.microsoft.com/v1.0/policies/authenticationMethodsPolicy' }
                @{ Name = 'riskyUsers'; Uri = 'https://graph.microsoft.com/v1.0/identityProtection/riskyUsers?$top=500'; Optional = $true }
                @{ Name = 'groups'; Uri = 'https://graph.microsoft.com/v1.0/groups/delta?$select=id,displayName,members'; Optional = $true }
            )
            $users = @($graphStreams.users.Items)
            $registration = @($graphStreams.registration.Items)
            $caPolicies = @($graphStreams.caPolicies.Items)
            $authPolicy = @($graphStreams.authPolicy.Items) | Select-Object -First 1
            $fidoConfig = @((Get-PraValue $authPolicy 'authenticationMethodConfigurations')) |
                Where-Object { [string](Get-PraValue $_ 'id') -ieq 'fido2' } |
                Select-Object -First 1
            if ($null -eq $fidoConfig) {
                $fidoConfig = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/policies/authenticationMethodsPolicy/authenticationMethodConfigurations/fido2' `
                        -Activity 'Exporting FIDO2 configuration') | Select-Object -First 1
            }
            if ($graphStreams.riskyUsers.Error) {
                Write-PraLog "Risky-user collection unavailable: $($graphStreams.riskyUsers.Error)" 'WARN'
            }
            else {
                $riskyUsers = @($graphStreams.riskyUsers.Items)
            }
            if ($graphStreams.groups.Error) {
                Write-PraLog "Automatic workforce-group discovery unavailable: $($graphStreams.groups.Error)" 'WARN'
            }
            else {
                try {
                    $discovered = ConvertFrom-PraGroupDeltaRows -Rows @($graphStreams.groups.Items) -Users $users
                    $workforceGroups = @($discovered.catalog)
                    $cohorts = @($discovered.memberships)
                }
                catch {
                    Write-PraLog "Automatic workforce-group discovery unavailable: $($_.Exception.Message)" 'WARN'
                }
            }
        }
        else {
            Write-PraLog 'Collecting enabled and disabled users.' 'INFO'
            $users = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/users?$select=id,userPrincipalName,displayName,accountEnabled,userType&$top=999' `
                    -Activity 'Exporting users')

            Write-PraLog 'Collecting authentication-method registration details.' 'INFO'
            $registration = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/reports/authenticationMethods/userRegistrationDetails?$top=999' `
                    -Activity 'Exporting authentication-method registrations')

            Write-PraLog 'Collecting current Conditional Access and authentication-method policy.' 'INFO'
            $caPolicies = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies' @{
                    Prefer = 'include-unknown-enum-members'
                } -Activity 'Exporting Conditional Access policies')
            $authPolicy = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/policies/authenticationMethodsPolicy' `
                    -Activity 'Exporting authentication-method policy') | Select-Object -First 1
            $fidoConfig = @((Get-PraValue $authPolicy 'authenticationMethodConfigurations')) |
                Where-Object { [string](Get-PraValue $_ 'id') -ieq 'fido2' } |
                Select-Object -First 1
            if ($null -eq $fidoConfig) {
                $fidoConfig = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/policies/authenticationMethodsPolicy/authenticationMethodConfigurations/fido2' `
                        -Activity 'Exporting FIDO2 configuration') | Select-Object -First 1
            }

            try {
                $riskyUsers = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/identityProtection/riskyUsers?$top=500' `
                        -Activity 'Exporting risky users')
            }
            catch { Write-PraLog "Risky-user collection unavailable: $($_.Exception.Message)" 'WARN' }

            try {
                $discovered = Get-PraAutomaticWorkforceGroups -Users $users
                $workforceGroups = @($discovered.catalog)
                $cohorts = @($discovered.memberships)
            }
            catch {
                Write-PraLog "Automatic workforce-group discovery unavailable: $($_.Exception.Message)" 'WARN'
            }
        }

        if ($CohortMapPath -and $workforceGroups.Count -gt 0) {
            try {
                $map = Get-Content -LiteralPath $CohortMapPath -Raw | ConvertFrom-Json
                foreach ($cohort in @($map.cohorts)) {
                    $groupId = [string]$cohort.groupId
                    $name = [string]$cohort.name
                    if (-not $groupId -or -not $name) { continue }
                    foreach ($group in @($workforceGroups | Where-Object {
                                [string](Get-PraValue $_ 'id') -eq $groupId
                            })) {
                        $group.displayName = $name
                    }
                    foreach ($membership in @($cohorts | Where-Object {
                                [string](Get-PraValue $_ 'groupId') -eq $groupId
                            })) {
                        $membership.cohort = $name
                    }
                }
            }
            catch {
                Write-PraLog "Cohort map override unavailable: $($_.Exception.Message)" 'WARN'
            }
        }

        $fido2 = [System.Collections.Generic.List[object]]::new()
        if ($inventoryMode -eq 'bulk') {
            $reportedPasskeyUsers = @($registration | Where-Object {
                    (@(Get-PraValue $_ 'methodsRegistered') -join ' ') -match '(?i)passkey|fido'
                }).Count
            Write-PraLog "Using fast bulk passkey detection from registration report ($reportedPasskeyUsers reported holder(s)); skipping per-user FIDO2 Graph queries. Use -DetailedPasskeyInventory or -FullPasskeyScan for per-key metadata." 'INFO'
        }
        else {
            $candidateIds = if ($FullPasskeyScan) {
                @($users | Where-Object { (Get-PraValue $_ 'accountEnabled') -ne $false } |
                        ForEach-Object { [string](Get-PraValue $_ 'id') })
            }
            else {
                @($registration | Where-Object {
                        (@(Get-PraValue $_ 'methodsRegistered') -join ' ') -match '(?i)passkey|fido'
                    } | ForEach-Object { [string](Get-PraValue $_ 'id') })
            }
            $candidateIds = @($candidateIds | Where-Object { $_ } | Sort-Object -Unique)

            $queryIds = $candidateIds
            if ($inventoryMode -eq 'detailed' -and $BaselineEvidencePath) {
                $baseline = Resolve-PraBaselineInventory -BaselineEvidencePath $BaselineEvidencePath -TenantId $context.TenantId
                if ($null -ne $baseline) {
                    $currentUpdated = @{}
                    foreach ($reg in $registration) {
                        $uid = [string](Get-PraValue $reg 'id')
                        $stamp = Format-PraTimestampKey (Get-PraValue $reg 'lastUpdatedDateTime')
                        if ($uid -and $stamp) { $currentUpdated[$uid] = $stamp }
                    }
                    $remaining = [System.Collections.Generic.List[string]]::new()
                    $reusedUsers = 0
                    foreach ($uid in $candidateIds) {
                        if ($currentUpdated.ContainsKey($uid) -and
                            $baseline.LastUpdated.ContainsKey($uid) -and
                            $currentUpdated[$uid] -eq $baseline.LastUpdated[$uid]) {
                            $reusedUsers++
                            if ($baseline.MethodsByUser.ContainsKey($uid)) {
                                foreach ($m in $baseline.MethodsByUser[$uid]) { $fido2.Add($m) }
                            }
                        }
                        else { $remaining.Add($uid) }
                    }
                    $queryIds = @($remaining)
                    Write-PraLog "Reused passkey inventory for $reusedUsers unchanged user(s) from baseline; querying $($queryIds.Count) candidate user(s)." 'INFO'
                }
            }

            Write-PraLog "Collecting current FIDO2/passkey methods for $($queryIds.Count) candidate user(s) using up to $BatchConcurrency concurrent Graph batches of 20." 'INFO'
            $uris = @($queryIds | ForEach-Object { "/users/$_/authentication/fido2Methods" })
            $inventoryProgress = @{
                timer = [System.Diagnostics.Stopwatch]::StartNew()
                lastLogSeconds = -15
            }
            $batch = if ($uris.Count -gt 0) {
                try {
                    @(Invoke-PraGraphBatchGet -RelativeUris $uris -MaxConcurrency $BatchConcurrency -ProgressCallback {
                            param($done, $total, $stats)
                            $elapsed = $inventoryProgress.timer.Elapsed
                            $eta = if ($done -gt 0) {
                                [timespan]::FromSeconds($elapsed.TotalSeconds * ($total - $done) / $done).ToString('d\.hh\:mm\:ss')
                            } else { 'estimating' }
                            $status = "$done / $total users processed; $($stats.succeeded) succeeded; $($stats.failed) failed; $($stats.retried) retries; elapsed $($elapsed.ToString('d\.hh\:mm\:ss')); ETA $eta. $($stats.phase)."
                            Write-PraProgress -Activity 'Passkey method inventory' -Current $done -Total $total `
                                -Unit 'users' -Detail $status
                            if (($done -eq $total -and $stats.phase -eq 'Batch completed') -or
                                $elapsed.TotalSeconds - $inventoryProgress.lastLogSeconds -ge 15) {
                                Write-PraLog "Passkey method inventory: $status" 'INFO'
                                $inventoryProgress.lastLogSeconds = $elapsed.TotalSeconds
                            }
                        })
                }
                finally {
                    $inventoryProgress.timer.Stop()
                    Write-PraProgress -Activity 'Passkey method inventory' -Completed
                }
            } else {
                $inventoryProgress.timer.Stop()
                Write-PraProgress -Activity 'Passkey method inventory' -Total 0 -Unit 'users'
                Write-PraProgress -Activity 'Passkey method inventory' -Completed
                @()
            }
            foreach ($result in $batch) {
                $userId = ($result.Uri -split '/')[2]
                foreach ($method in @((Get-PraValue $result.Body 'value'))) {
                    $fido2.Add([pscustomobject]@{
                            userId = $userId
                            id = Get-PraValue $method 'id'
                            createdDateTime = Get-PraValue $method 'createdDateTime'
                            aaGuid = Get-PraValue $method 'aaGuid'
                            model = Get-PraValue $method 'model'
                            passkeyType = Get-PraValue $method 'passkeyType'
                            lastUsedDateTime = Get-PraValue $method 'lastUsedDateTime'
                        })
                }
            }
        }

        $logData = [ordered]@{}
        if (-not $SkipLogAnalytics) {
            $queries = Get-PraQueries -Days $Days
            $partitionDefs = [ordered]@{}
            $passkeyRegDef = Get-PraPasskeyRegistrationQueryDefinition -Days $Days
            $partitionDefs[$passkeyRegDef.Name] = $passkeyRegDef
            if ($workforceGroups.Count -gt 0) {
                foreach ($definition in @(Get-PraUserDetailQueryDefinitions -Days $Days)) {
                    $partitionDefs[$definition.Name] = $definition
                }
            }

            $wantedNames = [System.Collections.Generic.List[string]]::new()
            foreach ($name in $queries.Keys) { $wantedNames.Add($name) }
            foreach ($defName in $partitionDefs.Keys) { $wantedNames.Add($defName) }

            $overflowDefs = [System.Collections.Generic.List[object]]::new()
            $bundleResolved = $false

            if ($null -ne $laMultiHandle) {
                try {
                    Write-PraProgress -Activity 'Log Analytics exports' -Current 0 `
                        -Total $wantedNames.Count -Unit 'datasets' -Detail 'Awaiting single-pass query' -Id 0
                    $multiOutcome = Complete-PraLogAnalyticsMultiQueryTask -Handle $laMultiHandle
                    $laMultiHandle = $null
                    if ($multiOutcome.Succeeded) {
                        $bundleResolved = $true
                        foreach ($name in $wantedNames) {
                            $rows = @((Get-PraValue $multiOutcome.Tables $name))
                            if ($partitionDefs.Contains($name) -and $rows.Count -gt 300000) {
                                $overflowDefs.Add($partitionDefs[$name])
                            }
                            else {
                                $logData[$name] = $rows
                            }
                        }
                        Write-PraProgress -Activity 'Log Analytics exports' -Current $wantedNames.Count `
                            -Total $wantedNames.Count -Unit 'datasets' -Detail 'Single-pass bundle completed' -Id 0
                        Write-PraLog "Completed $($wantedNames.Count) Log Analytics datasets in a single multi-table query." 'OK'
                    }
                    elseif ($multiOutcome.FatalWorkspaceError) {
                        $bundleResolved = $true
                        Write-PraLog "Log Analytics workspace unavailable ($($multiOutcome.Error))." 'WARN'
                        foreach ($name in $wantedNames) { $logData[$name] = @() }
                    }
                    else {
                        Write-PraLog "Single-pass Log Analytics query unavailable ($($multiOutcome.Error)); falling back to concurrent per-dataset queries." 'INFO'
                    }
                }
                finally {
                    Write-PraProgress -Activity 'Log Analytics exports' -Id 0 -Completed
                }
            }

            if (-not $bundleResolved) {
                $batchRequests = [System.Collections.Generic.List[object]]::new()
                foreach ($name in $queries.Keys) {
                    $batchRequests.Add([pscustomobject]@{ Name = $name; Query = $queries[$name] })
                }
                foreach ($defName in $partitionDefs.Keys) {
                    $batchRequests.Add([pscustomobject]@{ Name = $defName; Query = $partitionDefs[$defName].ProbeQuery })
                }

                Write-PraLog "Running $($batchRequests.Count) Log Analytics queries (concurrency: $LogAnalyticsConcurrency)." 'INFO'
                try {
                    Write-PraProgress -Activity 'Log Analytics exports' -Current 0 `
                        -Total $batchRequests.Count -Unit 'datasets' -Detail 'Submitting queries' -Id 0
                    $outcomes = Invoke-PraLogAnalyticsQueryBatch -WorkspaceId $WorkspaceId `
                        -Queries @($batchRequests) -Timespan "P${Days}D" `
                        -MaxConcurrency $LogAnalyticsConcurrency -OnCompleted {
                            param($outcome, $doneCount, $totalCount)
                            $detail = if ($outcome.Error) { "$($outcome.Name) unavailable" }
                            else { "$($outcome.Name) ($($outcome.Rows.Count) rows)" }
                            Write-PraProgress -Activity 'Log Analytics exports' -Current $doneCount `
                                -Total $totalCount -Unit 'datasets' -Detail $detail -Id 0
                        }
                    foreach ($req in $batchRequests) {
                        $name = $req.Name
                        $outcome = Get-PraValue $outcomes $name
                        if (-not $outcome -or $outcome.Error) {
                            $errMsg = if ($outcome) { $outcome.Error } else { 'No response returned.' }
                            Write-PraLog "Log Analytics dataset '$name' unavailable: $errMsg" 'WARN'
                            $logData[$name] = @()
                            continue
                        }
                        if ($partitionDefs.Contains($name) -and @($outcome.Rows).Count -gt 300000) {
                            $overflowDefs.Add($partitionDefs[$name])
                        }
                        else {
                            $logData[$name] = @($outcome.Rows)
                        }
                    }
                }
                finally { Write-PraProgress -Activity 'Log Analytics exports' -Id 0 -Completed }
            }

            foreach ($definition in $overflowDefs) {
                try {
                    $logData[$definition.Name] = @(Get-PraPartitionedUserDetail `
                            -WorkspaceId $WorkspaceId -Definition $definition -Days $Days -SkipProbe)
                }
                catch {
                    Write-PraLog "User-detail dataset '$($definition.Name)' unavailable: $($_.Exception.Message)" 'WARN'
                    $logData[$definition.Name] = @()
                }
            }
        }
    }
    finally {
        if ($null -ne $laMultiHandle -and $null -ne $laMultiHandle.Request) {
            try { $laMultiHandle.Request.Dispose() } catch { }
        }
    }

    return [ordered]@{
        schemaVersion = 1
        collectedUtc = (Get-Date).ToUniversalTime().ToString('o')
        tenant = [ordered]@{ id = $context.TenantId; account = $context.Account }
        collection = [ordered]@{
            days = $Days
            workspaceId = $WorkspaceId
            passkeyInventoryMode = $inventoryMode
            detailedPasskeyInventory = [bool]($inventoryMode -in @('detailed','full'))
            fullPasskeyScan = [bool]$FullPasskeyScan
            logAnalyticsSkipped = [bool]$SkipLogAnalytics
        }
        users = @($users)
        registrationDetails = @($registration)
        fido2Methods = @($fido2)
        cohortMembership = @($cohorts)
        workforceGroups = @($workforceGroups)
        conditionalAccessPolicies = @($caPolicies)
        authenticationMethodsPolicy = $authPolicy
        fido2Configuration = $fidoConfig
        riskyUsers = @($riskyUsers)
        logAnalytics = $logData
    }
}

Export-ModuleMember -Function Get-PraTenantEvidence

