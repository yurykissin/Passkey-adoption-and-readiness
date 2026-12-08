Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-PraPercent {
    param([double]$Numerator, [double]$Denominator)
    if ($Denominator -le 0) { return 0.0 }
    return [math]::Round(100.0 * $Numerator / $Denominator, 1)
}

function Get-PraArray {
    param($Object, [string]$Name)
    return @((Get-PraValue $Object $Name))
}

function Get-PraSum {
    param([object[]]$Rows, [Parameter(Mandatory)][string]$Property)
    $total = 0.0
    foreach ($row in @($Rows)) {
        $value = Get-PraValue $row $Property
        if ($null -ne $value) { $total += [double]$value }
    }
    return $total
}

function Get-PraDate {
    param($Value)
    if (-not $Value) { return $null }
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParse(
        [string]$Value,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal,
        [ref]$parsed
    )) { return $parsed.ToUniversalTime() }
    return $null
}

function New-PraUserRowIndex {
    param([object[]]$Rows, [string]$IdProperty = 'UserId')
    $index = @{}
    foreach ($row in @($Rows)) {
        $id = [string](Get-PraValue $row $IdProperty)
        if (-not $id) { continue }
        if (-not $index.ContainsKey($id)) {
            $index[$id] = [System.Collections.Generic.List[object]]::new()
        }
        $index[$id].Add($row)
    }
    return $index
}

function Get-PraIndexedRows {
    param($Index, [System.Collections.Generic.HashSet[string]]$MemberIds)
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($id in $MemberIds) {
        if (-not $Index.ContainsKey($id)) { continue }
        foreach ($row in $Index[$id]) { $rows.Add($row) }
    }
    return @($rows)
}

function New-PraLogIndexes {
    param($Logs)
    return [ordered]@{
        userActivity = New-PraUserRowIndex @((Get-PraValue $Logs 'userActivity'))
        userPasskeyRegistrations = New-PraUserRowIndex @((Get-PraValue $Logs 'userPasskeyRegistrations'))
        userAuthenticationMethodUsage = New-PraUserRowIndex @((Get-PraValue $Logs 'userAuthenticationMethodUsage'))
        userAppUsage = New-PraUserRowIndex @((Get-PraValue $Logs 'userAppUsage'))
        userFailureSummary = New-PraUserRowIndex @((Get-PraValue $Logs 'userFailureSummary'))
        userSignInExperience = New-PraUserRowIndex @((Get-PraValue $Logs 'userSignInExperience'))
        userRegistrationEvents = New-PraUserRowIndex @((Get-PraValue $Logs 'userRegistrationEvents'))
        userRiskSummary = New-PraUserRowIndex @((Get-PraValue $Logs 'userRiskSummary'))
        userNonInteractiveFailures = New-PraUserRowIndex @((Get-PraValue $Logs 'userNonInteractiveFailures'))
    }
}

function Get-PraScopedLogData {
    param($Indexes, [System.Collections.Generic.HashSet[string]]$MemberIds)
    $scoped = [ordered]@{
        userActivity = @(Get-PraIndexedRows $Indexes.userActivity $MemberIds)
        userPasskeyRegistrations = @(Get-PraIndexedRows $Indexes.userPasskeyRegistrations $MemberIds)
        authenticationMethodUsage = @(Get-PraIndexedRows $Indexes.userAuthenticationMethodUsage $MemberIds)
        appUsage = @(Get-PraIndexedRows $Indexes.userAppUsage $MemberIds)
        blockedUsers = @()
        registrationEvents = @()
        riskSummary = @()
        nonInteractiveFailures = @()
    }

    $failureDetail = @(Get-PraIndexedRows $Indexes.userFailureSummary $MemberIds)
    $failureRows = [System.Collections.Generic.List[object]]::new()
    foreach ($group in @($failureDetail | Group-Object {
        "$(Get-PraValue $_ 'ResultType')`u{001f}$(Get-PraValue $_ 'ResultDescription')`u{001f}$(Get-PraValue $_ 'AppId')`u{001f}$(Get-PraValue $_ 'AppDisplayName')"
    })) {
        $first = @($group.Group)[0]
        $failureRows.Add([pscustomobject]@{
            ResultType = Get-PraValue $first 'ResultType'
            ResultDescription = Get-PraValue $first 'ResultDescription'
            AppId = Get-PraValue $first 'AppId'
            AppDisplayName = Get-PraValue $first 'AppDisplayName'
            Events = Get-PraSum @($group.Group) 'Events'
            Users = @($group.Group | ForEach-Object { Get-PraValue $_ 'UserId' } | Sort-Object -Unique).Count
            FirstSeen = @($group.Group | ForEach-Object { Get-PraValue $_ 'FirstSeen' } | Sort-Object | Select-Object -First 1)[0]
            LastSeen = @($group.Group | ForEach-Object { Get-PraValue $_ 'LastSeen' } | Sort-Object | Select-Object -Last 1)[0]
        })
    }
    $scoped.failureSummary = @($failureRows)
    $scoped.blockedUsers = @($failureDetail | Where-Object {
        [string](Get-PraValue $_ 'ResultType') -in '50055','50173','50199','53003'
    } | ForEach-Object {
        [pscustomobject]@{
            UserId = Get-PraValue $_ 'UserId'
            ResultType = Get-PraValue $_ 'ResultType'
            Events = Get-PraValue $_ 'Events'
            FirstSeen = Get-PraValue $_ 'FirstSeen'
            LastSeen = Get-PraValue $_ 'LastSeen'
            Apps = @((Get-PraValue $_ 'AppDisplayName'))
        }
    })

    $experienceRows = @(Get-PraIndexedRows $Indexes.userSignInExperience $MemberIds)
    if ($experienceRows.Count -gt 0) {
        $durationSamples = Get-PraSum $experienceRows 'DurationSamples'
        $durationTotal = Get-PraSum $experienceRows 'DurationTotalMs'
        $averageDuration = if ($durationSamples -gt 0) { [math]::Round($durationTotal / $durationSamples) } else { 0 }
        $scoped.signInExperience = @([pscustomobject]@{
            InteractiveEvents = Get-PraSum $experienceRows 'InteractiveEvents'
            SuccessfulInteractive = Get-PraSum $experienceRows 'SuccessfulInteractive'
            FailedInteractive = Get-PraSum $experienceRows 'FailedInteractive'
            FailedUsers = @($experienceRows | Where-Object { [long](Get-PraValue $_ 'FailedInteractive') -gt 0 }).Count
            DurationSamples = $durationSamples
            MedianDurationMs = $averageDuration
            P95DurationMs = 0
            DurationStatistic = 'average'
            CaNotAppliedSuccess = Get-PraSum $experienceRows 'CaNotAppliedSuccess'
            CaNotAppliedUsers = @($experienceRows | Where-Object { [long](Get-PraValue $_ 'CaNotAppliedSuccess') -gt 0 }).Count
            NoMfaEvidenceSuccess = Get-PraSum $experienceRows 'NoMfaEvidenceSuccess'
            NoMfaEvidenceUsers = @($experienceRows | Where-Object { [long](Get-PraValue $_ 'NoMfaEvidenceSuccess') -gt 0 }).Count
        })
    }
    else { $scoped.signInExperience = @() }

    $registrationDetail = @(Get-PraIndexedRows $Indexes.userRegistrationEvents $MemberIds)
    $registrationRows = [System.Collections.Generic.List[object]]::new()
    foreach ($group in @($registrationDetail | Group-Object {
        "$(Get-PraValue $_ 'Week')`u{001f}$(Get-PraValue $_ 'ActivityDisplayName')`u{001f}$(Get-PraValue $_ 'Result')"
    })) {
        $first = @($group.Group)[0]
        $registrationRows.Add([pscustomobject]@{
            Week = Get-PraValue $first 'Week'
            ActivityDisplayName = Get-PraValue $first 'ActivityDisplayName'
            Result = Get-PraValue $first 'Result'
            Events = Get-PraSum @($group.Group) 'Events'
            Successful = Get-PraSum @($group.Group) 'Successful'
        })
    }
    $scoped.registrationEvents = @($registrationRows)

    $riskDetail = @(Get-PraIndexedRows $Indexes.userRiskSummary $MemberIds)
    $riskRows = [System.Collections.Generic.List[object]]::new()
    foreach ($group in @($riskDetail | Group-Object {
        "$(Get-PraValue $_ 'RiskLevel')`u{001f}$(Get-PraValue $_ 'RiskState')`u{001f}$(Get-PraValue $_ 'RiskDetail')"
    })) {
        $first = @($group.Group)[0]
        $riskRows.Add([pscustomobject]@{
            RiskLevel = Get-PraValue $first 'RiskLevel'
            RiskState = Get-PraValue $first 'RiskState'
            RiskDetail = Get-PraValue $first 'RiskDetail'
            Events = Get-PraSum @($group.Group) 'Events'
            Users = @($group.Group | ForEach-Object { Get-PraValue $_ 'UserId' } | Sort-Object -Unique).Count
            FirstSeen = @($group.Group | ForEach-Object { Get-PraValue $_ 'FirstSeen' } | Sort-Object | Select-Object -First 1)[0]
            LastSeen = @($group.Group | ForEach-Object { Get-PraValue $_ 'LastSeen' } | Sort-Object | Select-Object -Last 1)[0]
        })
    }
    $scoped.riskSummary = @($riskRows)

    $nonInteractiveDetail = @(Get-PraIndexedRows $Indexes.userNonInteractiveFailures $MemberIds)
    $nonInteractiveRows = [System.Collections.Generic.List[object]]::new()
    foreach ($group in @($nonInteractiveDetail | Group-Object {
        "$(Get-PraValue $_ 'ResultType')`u{001f}$(Get-PraValue $_ 'ResultDescription')`u{001f}$(Get-PraValue $_ 'AppId')`u{001f}$(Get-PraValue $_ 'AppDisplayName')"
    })) {
        $first = @($group.Group)[0]
        $nonInteractiveRows.Add([pscustomobject]@{
            ResultType = Get-PraValue $first 'ResultType'
            ResultDescription = Get-PraValue $first 'ResultDescription'
            AppId = Get-PraValue $first 'AppId'
            AppDisplayName = Get-PraValue $first 'AppDisplayName'
            Events = Get-PraSum @($group.Group) 'Events'
            Users = @($group.Group | ForEach-Object { Get-PraValue $_ 'UserId' } | Sort-Object -Unique).Count
            FirstSeen = @($group.Group | ForEach-Object { Get-PraValue $_ 'FirstSeen' } | Sort-Object | Select-Object -First 1)[0]
            LastSeen = @($group.Group | ForEach-Object { Get-PraValue $_ 'LastSeen' } | Sort-Object | Select-Object -Last 1)[0]
        })
    }
    $scoped.nonInteractiveFailures = @($nonInteractiveRows)
    return $scoped
}

function New-PraAnalysis {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Evidence,
        [object[]]$History = @(),
        [switch]$SkipWorkforceGroups
    )
    $users = Get-PraArray $Evidence 'users'
    $methods = Get-PraArray $Evidence 'fido2Methods'
    $memberships = Get-PraArray $Evidence 'cohortMembership'
    $logs = Get-PraValue $Evidence 'logAnalytics'
    if (-not $logs) { $logs = @{} }

    $enabledIds = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($user in $users) {
        if ((Get-PraValue $user 'accountEnabled') -ne $false) {
            [void]$enabledIds.Add([string](Get-PraValue $user 'id'))
        }
    }
    $registrationDetails = Get-PraArray $Evidence 'registrationDetails'
    $reportedIds = [System.Collections.Generic.HashSet[string]]::new()
    $methodUsers = @{}
    $bulkPasskeyIds = [System.Collections.Generic.HashSet[string]]::new()
    $bulkPasskeyMethodCount = 0
    foreach ($registration in $registrationDetails) {
        $id = [string](Get-PraValue $registration 'id')
        $registeredMethods = Get-PraValue $registration 'methodsRegistered'
        if (-not $enabledIds.Contains($id)) { continue }
        [void]$reportedIds.Add($id)
        foreach ($method in @($registeredMethods)) {
            $methodName = [string]$method
            if (-not $methodName) { continue }
            if (-not $methodUsers.ContainsKey($methodName)) {
                $methodUsers[$methodName] = [System.Collections.Generic.HashSet[string]]::new()
            }
            if ($methodUsers[$methodName].Add($id) -and $methodName -match '(?i)passkey|fido') {
                [void]$bulkPasskeyIds.Add($id)
                $bulkPasskeyMethodCount++
            }
        }
    }
    $registrationCount = 0
    foreach ($ids in $methodUsers.Values) { $registrationCount += $ids.Count }
    $configuredMethods = @(
        foreach ($methodName in $methodUsers.Keys) {
            [pscustomobject]@{
                method = $methodName
                users = $methodUsers[$methodName].Count
                share = Get-PraPercent $methodUsers[$methodName].Count $registrationCount
            }
        }
    )

    $activityMap = @{}
    $firstPasskeySignInMap = @{}
    foreach ($row in @((Get-PraValue $logs 'userActivity'))) {
        $id = [string](Get-PraValue $row 'UserId')
        if ($id) {
            $activityMap[$id] = [int](Get-PraValue $row 'SuccessfulSignIns')
            $firstPkSignIn = Get-PraDate (Get-PraValue $row 'FirstPasskeySignIn')
            if ($firstPkSignIn -and (-not $firstPasskeySignInMap.ContainsKey($id) -or $firstPkSignIn -lt $firstPasskeySignInMap[$id])) {
                $firstPasskeySignInMap[$id] = $firstPkSignIn
            }
        }
    }

    $collectionMeta = Get-PraValue $Evidence 'collection'
    $inventoryMode = [string](Get-PraValue $collectionMeta 'passkeyInventoryMode')
    $useBulkPasskeyReport = ($inventoryMode -eq 'bulk' -and @($methods).Count -eq 0)

    $passkeyIds = [System.Collections.Generic.HashSet[string]]::new()
    $passkeyCreated = @{}
    $currentPasskeyMethodCount = @($methods).Count
    if ($useBulkPasskeyReport) {
        foreach ($id in $bulkPasskeyIds) { [void]$passkeyIds.Add($id) }
        $currentPasskeyMethodCount = $bulkPasskeyMethodCount
        foreach ($row in @((Get-PraValue $logs 'userPasskeyRegistrations'))) {
            $id = [string](Get-PraValue $row 'UserId')
            if (-not $id -or -not $passkeyIds.Contains($id)) { continue }
            $regDate = Get-PraDate (Get-PraValue $row 'FirstPasskeyRegistration')
            if (-not $regDate) { continue }
            if ($firstPasskeySignInMap.ContainsKey($id) -and $firstPasskeySignInMap[$id] -lt $regDate) {
                continue
            }
            if (-not $passkeyCreated.ContainsKey($id) -or $regDate -lt $passkeyCreated[$id]) {
                $passkeyCreated[$id] = $regDate
            }
        }
    }
    else {
        foreach ($method in $methods) {
            $id = [string](Get-PraValue $method 'userId')
            if ($id) {
                [void]$passkeyIds.Add($id)
                $created = Get-PraDate (Get-PraValue $method 'createdDateTime')
                if ($created -and (-not $passkeyCreated.ContainsKey($id) -or $created -lt $passkeyCreated[$id])) {
                    $passkeyCreated[$id] = $created
                }
            }
        }
    }
    $allIds = @($enabledIds | Where-Object { $activityMap.ContainsKey($_) -and $activityMap[$_] -ge 1 })
    $activeIds = @($allIds | Where-Object { $activityMap[$_] -ge 10 })
    $occasionalIds = @($allIds | Where-Object { $activityMap[$_] -ge 1 -and $activityMap[$_] -le 9 })
    $allUserCount = @($allIds).Count
    $activeUserCount = @($activeIds).Count
    $occasionalUserCount = @($occasionalIds).Count

    function Count-Passkey([object[]]$Ids) {
        return @($Ids | Where-Object { $passkeyIds.Contains([string]$_) }).Count
    }
    $allPasskey = Count-Passkey $allIds
    $activePasskey = Count-Passkey $activeIds
    $occasionalPasskey = Count-Passkey $occasionalIds

    $cohortRows = [System.Collections.Generic.List[object]]::new()
    foreach ($group in @($memberships | Group-Object cohort)) {
        $ids = @($group.Group | ForEach-Object { [string](Get-PraValue $_ 'userId') } |
            Where-Object { $enabledIds.Contains($_) -and $activityMap.ContainsKey($_) -and $activityMap[$_] -ge 10 } |
            Sort-Object -Unique)
        $withPasskey = Count-Passkey $ids
        $cohortRows.Add([pscustomobject]@{
            cohort = $group.Name
            activeUsers = $ids.Count
            withPasskey = $withPasskey
            adoption = Get-PraPercent $withPasskey $ids.Count
        })
    }

    $appRows = [System.Collections.Generic.List[object]]::new()
    foreach ($group in @(@((Get-PraValue $logs 'appUsage')) | Group-Object AppId)) {
        $sessions = 0; $passkey = 0; $sms = 0; $password = 0
        $appUsers = 0; $passkeyUsers = 0; $smsUsers = 0
        $legacyOpportunityUsers = [System.Collections.Generic.HashSet[string]]::new()
        $name = $group.Name
        foreach ($row in $group.Group) {
            $sessions += [int](Get-PraValue $row 'Sessions')
            $passkey += [int](Get-PraValue $row 'PasskeySessions')
            $sms += [int](Get-PraValue $row 'SmsSessions')
            $password += [int](Get-PraValue $row 'PasswordSessions')
            $rowUsers = Get-PraValue $row 'Users'
            $rowPasskeyUsers = Get-PraValue $row 'PasskeyUsers'
            $rowSmsUsers = Get-PraValue $row 'SmsUsers'
            if ($null -ne $rowUsers) { $appUsers += [int]$rowUsers }
            if ($null -ne $rowPasskeyUsers) { $passkeyUsers += [int]$rowPasskeyUsers }
            if ($null -ne $rowSmsUsers) { $smsUsers += [int]$rowSmsUsers }
            $uid = [string](Get-PraValue $row 'UserId')
            if ($uid) {
                $appUsers++
                if ([int](Get-PraValue $row 'PasskeySessions') -gt 0) { $passkeyUsers++ }
                if ([int](Get-PraValue $row 'SmsSessions') -gt 0) {
                    $smsUsers++
                    if ($passkeyIds.Contains($uid)) { [void]$legacyOpportunityUsers.Add($uid) }
                }
            }
            $display = [string](Get-PraValue $row 'AppDisplayName')
            if ($display) { $name = $display }
        }
        $methodTotal = $passkey + $sms
        $appRows.Add([pscustomobject]@{
            appId = $group.Name
            appDisplayName = $name
            sessions = $sessions
            passkeySessions = $passkey
            smsSessions = $sms
            passwordSessions = $password
            users = $appUsers
            passkeyUsers = $passkeyUsers
            smsUsers = $smsUsers
            passkeyShare = Get-PraPercent $passkey $methodTotal
            smsOpportunityUsers = $legacyOpportunityUsers.Count
        })
    }

    $failureRows = @((Get-PraValue $logs 'failureSummary') | Sort-Object { -[int](Get-PraValue $_ 'Events') })
    $experienceRows = @((Get-PraValue $logs 'signInExperience'))
    $experience = if ($experienceRows.Count -gt 0) { $experienceRows[0] } else { $null }
    $interactiveEvents = if ($experience) { [long](Get-PraValue $experience 'InteractiveEvents') } else { 0 }
    $successfulInteractive = if ($experience) { [long](Get-PraValue $experience 'SuccessfulInteractive') } else { 0 }
    $failedInteractive = if ($experience) { [long](Get-PraValue $experience 'FailedInteractive') } else { 0 }
    $caNotAppliedSuccess = if ($experience) { [long](Get-PraValue $experience 'CaNotAppliedSuccess') } else { 0 }
    $noMfaEvidenceSuccess = if ($experience) { [long](Get-PraValue $experience 'NoMfaEvidenceSuccess') } else { 0 }
    $blockedRows = @((Get-PraValue $logs 'blockedUsers'))
    $failureCodes = foreach ($code in 50055,50173,50199,53003) {
        $matching = @($blockedRows | Where-Object { [string](Get-PraValue $_ 'ResultType') -eq [string]$code })
        [pscustomobject]@{
            code = $code
            events = Get-PraSum $matching 'Events'
            users = @($matching | ForEach-Object { Get-PraValue $_ 'UserId' } | Sort-Object -Unique).Count
        }
    }

    $riskPolicies = [System.Collections.Generic.List[object]]::new()
    foreach ($policy in Get-PraArray $Evidence 'conditionalAccessPolicies') {
        $grant = Get-PraValue $policy 'grantControls'
        $controls = @((Get-PraValue $grant 'builtInControls'))
        $conditions = Get-PraValue $policy 'conditions'
        $riskLevels = @((Get-PraValue $conditions 'userRiskLevels'))
        if ($controls -contains 'passwordChange' -or $controls -contains 'riskRemediation' -or $riskLevels.Count -gt 0) {
            $riskPolicies.Add([pscustomobject]@{
                id = Get-PraValue $policy 'id'
                displayName = Get-PraValue $policy 'displayName'
                state = Get-PraValue $policy 'state'
                userRiskLevels = ($riskLevels -join ', ')
                controls = ($controls -join ', ')
                passwordChange = ($controls -contains 'passwordChange')
                riskRemediation = ($controls -contains 'riskRemediation')
            })
        }
    }

    $registrationEvents = @((Get-PraValue $logs 'registrationEvents'))
    $riskSummary = @((Get-PraValue $logs 'riskSummary'))
    $nonInteractive = @((Get-PraValue $logs 'nonInteractiveFailures'))
    $riskUsers = Get-PraArray $Evidence 'riskyUsers'
    $collected = Get-PraDate (Get-PraValue $Evidence 'collectedUtc')
    if (-not $collected) { $collected = (Get-Date).ToUniversalTime() }
    $generated = $collected.ToString('o')
    $windowDays = [int](Get-PraValue (Get-PraValue $Evidence 'collection') 'days')
    if ($windowDays -le 0) { $windowDays = 180 }

    $methodUsageRows = @((Get-PraValue $logs 'authenticationMethodUsage') | Where-Object { $null -ne $_ })
    $methodUsageGroups = @($methodUsageRows | Group-Object AuthenticationMethod)
    $methodPeriods = @(
        foreach ($days in 30,60,90) {
            $counts = @(
                foreach ($group in $methodUsageGroups) {
                    $signIns = Get-PraSum @($group.Group) "SignIns$days"
                    if ($signIns -gt 0) {
                        [pscustomobject]@{ method = $group.Name; signIns = $signIns }
                    }
                }
            )
            $total = Get-PraSum $counts 'signIns'
            [pscustomobject]@{
                days = $days
                available = ($windowDays -ge $days -and $methodUsageRows.Count -gt 0)
                signIns = $total
                methods = @($counts | Sort-Object -Property @{ Expression = 'signIns'; Descending = $true }, method |
                    ForEach-Object {
                        [pscustomobject]@{
                            method = $_.method
                            signIns = $_.signIns
                            share = Get-PraPercent $_.signIns $total
                        }
                    })
            }
        }
    )

    $endDate = $collected.Date
    $startDate = $endDate.AddDays(-1 * ($windowDays - 1))
    $grainDays = if ($windowDays -le 60) { 1 } elseif ($windowDays -le 400) { 7 } else { 30 }
    $pointDates = [System.Collections.Generic.List[datetime]]::new()
    $cursor = $startDate
    while ($cursor -lt $endDate) {
        $pointDates.Add($cursor)
        $cursor = $cursor.AddDays($grainDays)
    }
    if ($pointDates.Count -eq 0 -or $pointDates[$pointDates.Count - 1] -ne $endDate) {
        $pointDates.Add($endDate)
    }

    function Get-PopulationTimeline {
        param([object[]]$PopulationIds)
        $population = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($id in @($PopulationIds)) { [void]$population.Add([string]$id) }
        $knownDates = [System.Collections.Generic.List[datetime]]::new()
        $unknown = 0
        foreach ($id in $passkeyIds) {
            if (-not $population.Contains($id)) { continue }
            if ($passkeyCreated.ContainsKey($id)) { $knownDates.Add($passkeyCreated[$id].Date) }
            else { $unknown++ }
        }
        $sorted = @($knownDates | Sort-Object)
        $pointer = 0
        while ($pointer -lt $sorted.Count -and $sorted[$pointer] -lt $startDate) { $pointer++ }
        $baseline = $unknown + $pointer
        $previousPointer = $pointer
        $rows = [System.Collections.Generic.List[object]]::new()
        foreach ($date in $pointDates) {
            while ($pointer -lt $sorted.Count -and $sorted[$pointer] -le $date) { $pointer++ }
            $registered = $unknown + $pointer
            $rows.Add([pscustomobject]@{
                date = $date.ToString('yyyy-MM-dd')
                registered = $registered
                remaining = [math]::Max(0, $population.Count - $registered)
                adoption = Get-PraPercent $registered $population.Count
                newRegistrations = $pointer - $previousPointer
            })
            $previousPointer = $pointer
        }
        return [ordered]@{
            population = $population.Count
            baselineRegistered = $baseline
            points = @($rows)
        }
    }

    $activeTimeline = Get-PopulationTimeline $activeIds
    $allTimeline = Get-PopulationTimeline $allIds
    $activeCurrent = @($activeTimeline.points | Select-Object -Last 1)[0]
    $allCurrent = @($allTimeline.points | Select-Object -Last 1)[0]
    $targetPercent = 90
    $targetUsers = [math]::Ceiling($activeUserCount * $targetPercent / 100.0)
    $usersToTarget = [math]::Max(0, $targetUsers - $activePasskey)
    $recent7Start = $endDate.AddDays(-6)
    $recent30Start = $endDate.AddDays(-29)
    $activeCreatedDates = @($activeIds | Where-Object { $passkeyCreated.ContainsKey([string]$_) } |
        ForEach-Object { $passkeyCreated[[string]$_].Date })
    $registeredLast7 = @($activeCreatedDates | Where-Object { $_ -ge $recent7Start -and $_ -le $endDate }).Count
    $registeredLast30 = @($activeCreatedDates | Where-Object { $_ -ge $recent30Start -and $_ -le $endDate }).Count
    $weeklyVelocity = [math]::Round($registeredLast30 / (30.0 / 7.0), 1)
    $estimatedWeeks = if ($usersToTarget -gt 0 -and $weeklyVelocity -gt 0) {
        [math]::Ceiling($usersToTarget / $weeklyVelocity)
    } elseif ($usersToTarget -eq 0) { 0 } else { $null }

    $summary = [ordered]@{
        generatedUtc = $generated
        tenantId = Get-PraValue (Get-PraValue $Evidence 'tenant') 'id'
        windowDays = $windowDays
        enabledUsers = $enabledIds.Count
        allUsers = $allUserCount
        allWithPasskey = $allPasskey
        allAdoption = Get-PraPercent $allPasskey $allUserCount
        activeUsers = $activeUserCount
        activeWithPasskey = $activePasskey
        activeAdoption = Get-PraPercent $activePasskey $activeUserCount
        occasionalUsers = $occasionalUserCount
        occasionalWithPasskey = $occasionalPasskey
        occasionalAdoption = Get-PraPercent $occasionalPasskey $occasionalUserCount
        currentPasskeyHolders = $passkeyIds.Count
        currentPasskeyMethods = $currentPasskeyMethodCount
        riskyUsers = @($riskUsers).Count
        applicationsMeasured = $appRows.Count
        smsOpportunityUsers = Get-PraSum @($appRows) 'smsOpportunityUsers'
        smsUsersAcrossApps = Get-PraSum @($appRows) 'smsUsers'
        registeredLast7Days = $registeredLast7
        registeredLast30Days = $registeredLast30
        weeklyRegistrationVelocity = $weeklyVelocity
        signInExperienceAvailable = [bool]$experience
        interactiveSignInEvents = $interactiveEvents
        successfulInteractiveSignIns = $successfulInteractive
        failedInteractiveSignIns = $failedInteractive
        failedInteractiveRate = Get-PraPercent $failedInteractive $interactiveEvents
        usersWithFailedInteractiveSignIns = if ($experience) { [long](Get-PraValue $experience 'FailedUsers') } else { 0 }
        signInDurationSamples = if ($experience) { [long](Get-PraValue $experience 'DurationSamples') } else { 0 }
        medianSignInDurationMs = if ($experience) { [long](Get-PraValue $experience 'MedianDurationMs') } else { 0 }
        p95SignInDurationMs = if ($experience) { [long](Get-PraValue $experience 'P95DurationMs') } else { 0 }
        signInDurationStatistic = if ($experience -and (Get-PraValue $experience 'DurationStatistic')) {
            [string](Get-PraValue $experience 'DurationStatistic')
        } else { 'percentile' }
        caNotAppliedSuccessfulSignIns = $caNotAppliedSuccess
        caNotAppliedRate = Get-PraPercent $caNotAppliedSuccess $successfulInteractive
        usersWithCaNotAppliedSignIns = if ($experience) { [long](Get-PraValue $experience 'CaNotAppliedUsers') } else { 0 }
        noMfaEvidenceSuccessfulSignIns = $noMfaEvidenceSuccess
        noMfaEvidenceRate = Get-PraPercent $noMfaEvidenceSuccess $successfulInteractive
        usersWithNoMfaEvidenceSignIns = if ($experience) { [long](Get-PraValue $experience 'NoMfaEvidenceUsers') } else { 0 }
        targetPercent = $targetPercent
        targetUsers = $targetUsers
        usersToTarget = $usersToTarget
        estimatedWeeksToTarget = $estimatedWeeks
    }
    $trend = @($History) + @([pscustomobject]@{
        date = $generated
        activeAdoption = $summary.activeAdoption
        allAdoption = $summary.allAdoption
        currentPasskeyHolders = $summary.currentPasskeyHolders
    })

    $logAnalyticsSkipped = [bool](Get-PraValue $collectionMeta 'logAnalyticsSkipped')
    $seriesSource = if ($useBulkPasskeyReport) {
        if ($logAnalyticsSkipped) {
            'Bulk registration report (userRegistrationDetails); historical registration timestamps skipped'
        } else {
            'Bulk registration report (userRegistrationDetails) with AuditLogs passkey registration timestamps'
        }
    } else {
        'Current FIDO2 methods createdDateTime; reconstructed for methods that still exist'
    }

    $limitations = [System.Collections.Generic.List[string]]::new()
    if ($logAnalyticsSkipped) {
        $limitations.Add('Log Analytics was skipped. Activity cohorts, application usage and failure metrics are incomplete.')
    }
    if ($useBulkPasskeyReport) {
        $limitations.Add('Current passkey holders were identified in bulk from the authentication-method registration report (which can lag by up to 36 hours), skipping per-user FIDO2 Graph calls. Method counts reflect registered passkey types rather than individual keys; use -DetailedPasskeyInventory or -FullPasskeyScan for per-key metadata.')
    }
    elseif (-not (Get-PraValue $collectionMeta 'fullPasskeyScan')) {
        $limitations.Add('Passkey detail calls were screened by the authentication-method registration report, which can lag by up to 36 hours.')
    }
    $limitations.Add('CorrelationId is a client-provided correlation aid, not a guaranteed unique authentication-attempt identifier.')
    $limitations.Add('Sign-in logs do not reveal passkey provider, login_hint, prompt, WebView use or application library version.')
    $limitations.Add('DurationMs is Entra sign-in event processing duration, not a complete user-perceived sign-in time measurement.')
    $limitations.Add('Conditional Access notApplied counts successful interactive events where no policy had both the user and application in scope. It does not prove that the user is globally outside Conditional Access.')
    $limitations.Add('No MFA evidence is a conservative sign-in-log classification. Token claims, strong methods and delayed AuthenticationDetails can affect interpretation; it does not prove that the user has never completed MFA.')
    $limitations.Add('Survey, helpdesk, customer sentiment and projected outcomes require external evidence.')
    if ($useBulkPasskeyReport) {
        if ($logAnalyticsSkipped) {
            $limitations.Add('Within-window registration dates were unavailable because Log Analytics and per-user FIDO2 method reads were both skipped.')
        }
        else {
            $limitations.Add('The within-window adoption curve in bulk mode uses retained AuditLogs passkey registration timestamps for current holders. Retention shorter than the selected window places older registrations in the baseline; recurring snapshots provide exact state history.')
        }
    }
    else {
        $limitations.Add('The within-window adoption curve is reconstructed from createdDateTime on methods that still exist today. Deleted methods and historical changes to the active-user denominator are not reconstructable; retained recurring snapshots provide exact state history.')
    }

    $result = [ordered]@{
        schemaVersion = 1
        summary = $summary
        configuredAuthMethods = [ordered]@{
            reportedUsers = $reportedIds.Count
            registrations = $registrationCount
            methods = @($configuredMethods | Sort-Object -Property @{ Expression = 'users'; Descending = $true }, method)
        }
        signInMethods = [ordered]@{
            available = ($methodUsageRows.Count -gt 0)
            windowDays = [math]::Min($windowDays, 90)
            periods = $methodPeriods
        }
        cohorts = @($cohortRows)
        applications = @($appRows | Sort-Object smsOpportunityUsers -Descending)
        failureCodes = @($failureCodes)
        failures = @($failureRows)
        riskPolicies = @($riskPolicies)
        registrationEvents = @($registrationEvents)
        riskSummary = @($riskSummary)
        nonInteractiveFailures = @($nonInteractive)
        trend = @($trend)
        executive = [ordered]@{
            windowStart = $startDate.ToString('yyyy-MM-dd')
            windowEnd = $endDate.ToString('yyyy-MM-dd')
            grainDays = $grainDays
            targetPercent = $targetPercent
            targetUsers = $targetUsers
            usersToTarget = $usersToTarget
            registeredLast7Days = $registeredLast7
            registeredLast30Days = $registeredLast30
            weeklyRegistrationVelocity = $weeklyVelocity
            estimatedWeeksToTarget = $estimatedWeeks
            activeSeries = @($activeTimeline.points)
            allSeries = @($allTimeline.points)
            seriesSource = $seriesSource
        }
        limitations = @($limitations)
        configuration = [ordered]@{
            authenticationMethodsPolicy = Get-PraValue $Evidence 'authenticationMethodsPolicy'
            fido2Configuration = Get-PraValue $Evidence 'fido2Configuration'
        }
    }
    if (-not $SkipWorkforceGroups) {
        $catalog = Get-PraArray $Evidence 'workforceGroups'
        $membershipRows = Get-PraArray $Evidence 'cohortMembership'
        $membersByGroup = @{}
        foreach ($membership in $membershipRows) {
            $membershipGroupId = [string](Get-PraValue $membership 'groupId')
            if (-not $membershipGroupId) { continue }
            if (-not $membersByGroup.ContainsKey($membershipGroupId)) {
                $membersByGroup[$membershipGroupId] = [System.Collections.Generic.HashSet[string]]::new()
            }
            [void]$membersByGroup[$membershipGroupId].Add([string](Get-PraValue $membership 'userId'))
        }
        $userIndex = @{}
        foreach ($user in $users) { $userIndex[[string](Get-PraValue $user 'id')] = $user }
        $methodIndex = New-PraUserRowIndex $methods 'userId'
        $registrationIndex = New-PraUserRowIndex $registrationDetails 'id'
        $riskyUserIndex = @{}
        foreach ($riskyUser in $riskUsers) { $riskyUserIndex[[string](Get-PraValue $riskyUser 'id')] = $riskyUser }
        $logIndexes = New-PraLogIndexes $logs
        $groupResults = [System.Collections.Generic.List[object]]::new()
        foreach ($group in $catalog) {
            $groupId = [string](Get-PraValue $group 'id')
            if ($membersByGroup.ContainsKey($groupId)) {
                $memberIds = $membersByGroup[$groupId]
            }
            else { $memberIds = [System.Collections.Generic.HashSet[string]]::new() }
            if ($memberIds.Count -eq 0) { continue }
            $scopedUsers = [System.Collections.Generic.List[object]]::new()
            $scopedMethods = [System.Collections.Generic.List[object]]::new()
            $scopedRiskyUsers = [System.Collections.Generic.List[object]]::new()
            foreach ($memberId in $memberIds) {
                if ($userIndex.ContainsKey($memberId)) { $scopedUsers.Add($userIndex[$memberId]) }
                if ($methodIndex.ContainsKey($memberId)) {
                    foreach ($method in $methodIndex[$memberId]) { $scopedMethods.Add($method) }
                }
                if ($riskyUserIndex.ContainsKey($memberId)) { $scopedRiskyUsers.Add($riskyUserIndex[$memberId]) }
            }
            $scopedEvidence = [ordered]@{
                collectedUtc = Get-PraValue $Evidence 'collectedUtc'
                tenant = Get-PraValue $Evidence 'tenant'
                collection = Get-PraValue $Evidence 'collection'
                users = @($scopedUsers)
                registrationDetails = @(Get-PraIndexedRows $registrationIndex $memberIds)
                fido2Methods = @($scopedMethods)
                cohortMembership = @()
                workforceGroups = @()
                conditionalAccessPolicies = Get-PraArray $Evidence 'conditionalAccessPolicies'
                authenticationMethodsPolicy = Get-PraValue $Evidence 'authenticationMethodsPolicy'
                fido2Configuration = Get-PraValue $Evidence 'fido2Configuration'
                riskyUsers = @($scopedRiskyUsers)
                logAnalytics = Get-PraScopedLogData -Indexes $logIndexes -MemberIds $memberIds
            }
            $groupAnalysis = New-PraAnalysis -Evidence $scopedEvidence -SkipWorkforceGroups
            $groupResults.Add([pscustomobject]@{
                id = $groupId
                displayName = Get-PraValue $group 'displayName'
                memberCount = $memberIds.Count
                analysis = $groupAnalysis
            })
        }
        $result.workforceGroups = @($groupResults)
    }
    else { $result.workforceGroups = @() }
    return $result
}

Export-ModuleMember -Function New-PraAnalysis

