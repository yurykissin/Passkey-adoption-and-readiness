Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-PraAutomaticWorkforceGroups {
    param([Parameter(Mandatory)][object[]]$Users)
    Write-PraLog 'Discovering Entra groups and direct user memberships.' 'INFO'
    $rows = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/groups/delta?$select=id,displayName,members' `
            -Activity 'Exporting workforce groups and memberships')
    $userIds = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($user in @($Users)) { [void]$userIds.Add([string](Get-PraValue $user 'id')) }
    $groups = @{}
    foreach ($row in $rows) {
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

function Get-PraPartitionedUserDetail {
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)]$Definition,
        [int]$Days
    )
    $activity = "Exporting $($Definition.Name)"
    try {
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
        [switch]$FullPasskeyScan,
        [switch]$SkipLogAnalytics
    )
    $context = Get-MgContext
    if (-not $context) { throw 'A Microsoft Graph context is required.' }

    Write-PraLog 'Collecting enabled and disabled users.' 'INFO'
    $users = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/users?$select=id,userPrincipalName,displayName,accountEnabled,userType&$top=999' `
            -Activity 'Exporting users')

    Write-PraLog 'Collecting authentication-method registration details.' 'INFO'
    $registration = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/reports/authenticationMethods/userRegistrationDetails?$top=999' `
            -Activity 'Exporting authentication-method registrations')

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
    Write-PraLog "Collecting current FIDO2/passkey methods for $($candidateIds.Count) candidate users." 'INFO'
    Write-PraLog 'Inventory uses sequential Graph batches of up to 20 users. Large inventories can take time; retry waits are logged. Evidence is saved after collection completes.' 'INFO'
    $uris = @($candidateIds | ForEach-Object { "/users/$_/authentication/fido2Methods" })
    $inventoryProgress = @{
        timer = [System.Diagnostics.Stopwatch]::StartNew()
        lastLogSeconds = -15
    }
    $batch = if ($uris.Count -gt 0) {
        try {
            @(Invoke-PraGraphBatchGet -RelativeUris $uris -ProgressCallback {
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
    $fido2 = [System.Collections.Generic.List[object]]::new()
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

    Write-PraLog 'Collecting current Conditional Access and authentication-method policy.' 'INFO'
    $caPolicies = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies' @{
            Prefer = 'include-unknown-enum-members'
        } -Activity 'Exporting Conditional Access policies')
    $authPolicy = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/policies/authenticationMethodsPolicy' `
            -Activity 'Exporting authentication-method policy') | Select-Object -First 1
    $fidoConfig = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/policies/authenticationMethodsPolicy/authenticationMethodConfigurations/fido2' `
            -Activity 'Exporting FIDO2 configuration') | Select-Object -First 1

    $riskyUsers = @()
    try {
        $riskyUsers = @(Invoke-PraGraphGet 'https://graph.microsoft.com/v1.0/identityProtection/riskyUsers?$top=500' `
                -Activity 'Exporting risky users')
    }
    catch { Write-PraLog "Risky-user collection unavailable: $($_.Exception.Message)" 'WARN' }

    $workforceGroups = @()
    $cohorts = @()
    try {
        $discovered = Get-PraAutomaticWorkforceGroups -Users $users
        $workforceGroups = @($discovered.catalog)
        $cohorts = @($discovered.memberships)
        if ($CohortMapPath) {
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
    }
    catch {
        Write-PraLog "Automatic workforce-group discovery unavailable: $($_.Exception.Message)" 'WARN'
    }

    $logData = [ordered]@{}
    if (-not $SkipLogAnalytics) {
        if (-not $WorkspaceId) { throw 'WorkspaceId is required unless -SkipLogAnalytics is used.' }
        $queries = Get-PraQueries -Days $Days
        $queryIndex = 0
        try {
            foreach ($name in $queries.Keys) {
                Write-PraLog "Running Log Analytics query: $name." 'INFO'
                Write-PraProgress -Activity 'Log Analytics exports' -Current $queryIndex `
                    -Total $queries.Count -Unit 'datasets' -Detail $name -Id 0
                try {
                    Write-PraProgress -Activity "Exporting $name" -Total 1 -Unit 'queries'
                    $logData[$name] = @(Invoke-PraLogAnalyticsQuery -WorkspaceId $WorkspaceId -Query $queries[$name] -Timespan "P${Days}D")
                    Write-PraProgress -Activity "Exporting $name" -Current 1 -Total 1 `
                        -Unit 'queries' -Detail "$($logData[$name].Count) rows received"
                }
                catch {
                    Write-PraLog "Log Analytics dataset '$name' unavailable: $($_.Exception.Message)" 'WARN'
                    $logData[$name] = @()
                }
                finally { Write-PraProgress -Activity "Exporting $name" -Completed }
                $queryIndex++
                Write-PraProgress -Activity 'Log Analytics exports' -Current $queryIndex `
                    -Total $queries.Count -Unit 'datasets' -Detail "$name processed (see log for errors)" -Id 0
            }
        }
        finally { Write-PraProgress -Activity 'Log Analytics exports' -Id 0 -Completed }
        if ($workforceGroups.Count -gt 0) {
            foreach ($definition in @(Get-PraUserDetailQueryDefinitions -Days $Days)) {
                try {
                    $logData[$definition.Name] = @(Get-PraPartitionedUserDetail `
                            -WorkspaceId $WorkspaceId -Definition $definition -Days $Days)
                }
                catch {
                    Write-PraLog "User-detail dataset '$($definition.Name)' unavailable: $($_.Exception.Message)" 'WARN'
                    $logData[$definition.Name] = @()
                }
            }
        }
    }

    return [ordered]@{
        schemaVersion = 1
        collectedUtc = (Get-Date).ToUniversalTime().ToString('o')
        tenant = [ordered]@{ id = $context.TenantId; account = $context.Account }
        collection = [ordered]@{
            days = $Days
            workspaceId = $WorkspaceId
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

