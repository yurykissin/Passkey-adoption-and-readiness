Set-StrictMode -Version Latest

function Get-PraAuthenticationMethodUsageQuery {
    param([int]$Days, [switch]$ByUser)
    $methodDays = [math]::Min($Days, 90)
    $grouping = if ($ByUser) { 'UserId, AuthenticationMethod' } else { 'AuthenticationMethod' }
    return @"
SigninLogs
| where TimeGenerated >= ago(${methodDays}d)
| where ResultType == 0 and IsInteractive == true and isnotempty(UserId)
__PARTITION_FILTER__
| extend Steps=todynamic(AuthenticationDetails)
| extend Steps=array_concat(
    dynamic([{"authenticationMethod":"Not recorded","succeeded":true}]),
    iff(array_length(Steps) > 0, Steps, dynamic([])))
| mv-apply with_itemindex=StepIndex Step=Steps to typeof(dynamic) on (
    where tobool(Step.succeeded) == true
    | extend StepTime=coalesce(todatetime(Step.authenticationStepDateTime), datetime(0001-01-01))
    | order by StepTime desc, StepIndex desc
    | take 1
    | project AuthenticationMethod=iff(isempty(tostring(Step.authenticationMethod)), "Not recorded", tostring(Step.authenticationMethod))
)
| summarize SignIns30=countif(TimeGenerated >= ago(30d)),
            SignIns60=countif(TimeGenerated >= ago(60d)),
            SignIns90=count()
  by $grouping
"@
}

function Get-PraQueries {
    param([int]$Days = 180)
    $window = "${Days}d"
    return [ordered]@{
        authenticationMethodUsage = (Get-PraAuthenticationMethodUsageQuery -Days $Days).Replace('__PARTITION_FILTER__', '')
        userActivity = @"
SigninLogs
| where TimeGenerated >= ago($window)
| where ResultType == 0
| where isnotempty(UserId)
| summarize SuccessfulSignIns=count(),
            FirstSuccessfulSignIn=min(TimeGenerated),
            LastSuccessfulSignIn=max(TimeGenerated)
  by UserId
"@
        appUsage = @"
let sessions =
SigninLogs
| where TimeGenerated >= ago($window)
| where isnotempty(UserId) and isnotempty(AppId)
| extend AuthText=tostring(AuthenticationDetails)
| summarize HasSuccess=countif(ResultType == 0) > 0,
            AuthRows=make_set(AuthText, 32),
            FirstSeen=min(TimeGenerated),
            LastSeen=max(TimeGenerated)
  by UserId, AppId, AppDisplayName, CorrelationId;
sessions
| where HasSuccess
| extend AuthText=strcat_array(AuthRows, " ")
| summarize Sessions=count(),
            PasskeySessions=countif(AuthText has "Passkey" or AuthText has "FIDO"),
            SmsSessions=countif(AuthText has "SMS" or AuthText has "text message"),
            PasswordSessions=countif(AuthText has "Password"),
            Users=dcount(UserId),
            PasskeyUsers=dcountif(UserId, AuthText has "Passkey" or AuthText has "FIDO"),
            SmsUsers=dcountif(UserId, AuthText has "SMS" or AuthText has "text message")
  by AppId, AppDisplayName
"@
        failureSummary = @"
SigninLogs
| where TimeGenerated >= ago($window)
| where ResultType != 0
| summarize Events=count(), Users=dcount(UserId),
            FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated)
  by ResultType, ResultDescription, AppId, AppDisplayName
"@
        signInExperience = @"
SigninLogs
| where TimeGenerated >= ago($window)
| where IsInteractive == true and isnotempty(UserId)
| extend AuthText=tolower(strcat(tostring(AuthenticationDetails), " ", tostring(AuthenticationMethodsUsed)))
| extend SuccessfulDuration=iff(ResultType == 0 and DurationMs > 0, DurationMs, long(null))
| extend HasMfaEvidence=
    AuthenticationRequirement =~ "multiFactorAuthentication"
    or AuthText has "multifactor"
    or AuthText has "mfa"
    or AuthText has "fido"
    or AuthText has "windows hello"
    or AuthText has "passwordless"
    or AuthText has "authenticator"
    or AuthText has "text message"
    or AuthText has "sms"
    or AuthText has "oath"
    or AuthText has "phone call"
    or AuthText has "satisfied by claim"
    or AuthText has "strong authentication"
| summarize InteractiveEvents=count(),
            SuccessfulInteractive=countif(ResultType == 0),
            FailedInteractive=countif(ResultType != 0),
            FailedUsers=dcountif(UserId, ResultType != 0),
            DurationSamples=countif(ResultType == 0 and DurationMs > 0),
            MedianDurationMs=percentile(SuccessfulDuration, 50),
            P95DurationMs=percentile(SuccessfulDuration, 95),
            CaNotAppliedSuccess=countif(ResultType == 0 and ConditionalAccessStatus =~ "notApplied"),
            CaNotAppliedUsers=dcountif(UserId, ResultType == 0 and ConditionalAccessStatus =~ "notApplied"),
            NoMfaEvidenceSuccess=countif(ResultType == 0 and HasMfaEvidence == false),
            NoMfaEvidenceUsers=dcountif(UserId, ResultType == 0 and HasMfaEvidence == false)
"@
        blockedUsers = @"
SigninLogs
| where TimeGenerated >= ago($window)
| where ResultType in (50055, 50173, 50199, 53003)
| summarize Events=count(), FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated),
            Apps=make_set(AppDisplayName, 20)
  by UserId, ResultType
"@
        registrationEvents = @"
AuditLogs
| where TimeGenerated >= ago($window)
| where ActivityDisplayName has "security info"
    or ActivityDisplayName has "authentication method"
    or ActivityDisplayName has "FIDO"
    or ActivityDisplayName has "passkey"
| summarize Events=count(), Successful=countif(Result =~ "success")
  by Week=startofweek(TimeGenerated), ActivityDisplayName, Result
| order by Week asc
"@
        riskSummary = @"
AADRiskyUsers
| where TimeGenerated >= ago($window)
| summarize Events=count(), Users=dcount(Id),
            FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated)
  by RiskLevel, RiskState, RiskDetail
"@
        nonInteractiveFailures = @"
AADNonInteractiveUserSignInLogs
| where TimeGenerated >= ago($window)
| where tostring(ResultType) !in ("0", "Success", "success")
| summarize Events=count(), Users=dcount(UserId),
            FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated)
  by ResultType, ResultDescription, AppId, AppDisplayName
"@
    }
}

function Get-PraUserDetailQueryDefinitions {
    param([int]$Days = 180)
    $window = "${Days}d"
    $partition = '| where hash(UserId, __PARTITIONS__) == __PARTITION__'

    $appSource = @"
let sessions =
SigninLogs
| where TimeGenerated >= ago($window)
| where isnotempty(UserId) and isnotempty(AppId)
__PARTITION_FILTER__
| extend AuthText=tostring(AuthenticationDetails)
| summarize HasSuccess=countif(ResultType == 0) > 0,
            AuthRows=make_set(AuthText, 32)
  by UserId, AppId, AppDisplayName, CorrelationId;
sessions
| where HasSuccess
| extend AuthText=strcat_array(AuthRows, " ")
| summarize Sessions=count(),
            PasskeySessions=countif(AuthText has "Passkey" or AuthText has "FIDO"),
            SmsSessions=countif(AuthText has "SMS" or AuthText has "text message"),
            PasswordSessions=countif(AuthText has "Password")
  by UserId, AppId, AppDisplayName
"@

    $failureSource = @"
SigninLogs
| where TimeGenerated >= ago($window)
| where ResultType != 0 and isnotempty(UserId)
__PARTITION_FILTER__
| summarize Events=count(), FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated)
  by UserId, ResultType, ResultDescription, AppId, AppDisplayName
"@

    $experienceSource = @"
SigninLogs
| where TimeGenerated >= ago($window)
| where IsInteractive == true and isnotempty(UserId)
__PARTITION_FILTER__
| extend AuthText=tolower(strcat(tostring(AuthenticationDetails), " ", tostring(AuthenticationMethodsUsed)))
| extend HasMfaEvidence=
    AuthenticationRequirement =~ "multiFactorAuthentication"
    or AuthText has "multifactor"
    or AuthText has "mfa"
    or AuthText has "fido"
    or AuthText has "windows hello"
    or AuthText has "passwordless"
    or AuthText has "authenticator"
    or AuthText has "text message"
    or AuthText has "sms"
    or AuthText has "oath"
    or AuthText has "phone call"
    or AuthText has "satisfied by claim"
    or AuthText has "strong authentication"
| summarize InteractiveEvents=count(),
            SuccessfulInteractive=countif(ResultType == 0),
            FailedInteractive=countif(ResultType != 0),
            DurationSamples=countif(ResultType == 0 and DurationMs > 0),
            DurationTotalMs=sumif(DurationMs, ResultType == 0 and DurationMs > 0),
            CaNotAppliedSuccess=countif(ResultType == 0 and ConditionalAccessStatus =~ "notApplied"),
            NoMfaEvidenceSuccess=countif(ResultType == 0 and HasMfaEvidence == false)
  by UserId
"@

    $registrationSource = @"
AuditLogs
| where TimeGenerated >= ago($window)
| where ActivityDisplayName has "security info"
    or ActivityDisplayName has "authentication method"
    or ActivityDisplayName has "FIDO"
    or ActivityDisplayName has "passkey"
| mv-expand TargetResource=TargetResources
| extend UserId=tostring(TargetResource.id)
| where isnotempty(UserId)
__PARTITION_FILTER__
| summarize Events=count(), Successful=countif(Result =~ "success")
  by UserId, Week=startofweek(TimeGenerated), ActivityDisplayName, Result
"@

    $riskSource = @"
AADRiskyUsers
| where TimeGenerated >= ago($window)
| extend UserId=tostring(Id)
| where isnotempty(UserId)
__PARTITION_FILTER__
| summarize Events=count(), FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated)
  by UserId, RiskLevel, RiskState, RiskDetail
"@

    $nonInteractiveSource = @"
AADNonInteractiveUserSignInLogs
| where TimeGenerated >= ago($window)
| where tostring(ResultType) !in ("0", "Success", "success") and isnotempty(UserId)
__PARTITION_FILTER__
| summarize Events=count(), FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated)
  by UserId, ResultType, ResultDescription, AppId, AppDisplayName
"@

    $definitions = foreach ($item in @(
        @{ Name='userAuthenticationMethodUsage'; Source=(Get-PraAuthenticationMethodUsageQuery -Days $Days -ByUser) },
        @{ Name='userAppUsage'; Source=$appSource },
        @{ Name='userFailureSummary'; Source=$failureSource },
        @{ Name='userSignInExperience'; Source=$experienceSource },
        @{ Name='userRegistrationEvents'; Source=$registrationSource },
        @{ Name='userRiskSummary'; Source=$riskSource },
        @{ Name='userNonInteractiveFailures'; Source=$nonInteractiveSource }
    )) {
        $unpartitioned = $item.Source.Replace('__PARTITION_FILTER__', '')
        [pscustomobject]@{
            Name = $item.Name
            CountQuery = "$unpartitioned`n| count"
            QueryTemplate = $item.Source.Replace('__PARTITION_FILTER__', $partition)
        }
    }
    return @($definitions)
}

Export-ModuleMember -Function Get-PraQueries, Get-PraUserDetailQueryDefinitions

