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
| extend IsPasskey=tostring(AuthenticationDetails) has_any ("Passkey", "FIDO")
| summarize SuccessfulSignIns=count(),
            FirstSuccessfulSignIn=min(TimeGenerated),
            LastSuccessfulSignIn=max(TimeGenerated),
            FirstPasskeySignIn=minif(TimeGenerated, IsPasskey)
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
            ProbeQuery = "$unpartitioned`n| take 300001"
            CountQuery = "$unpartitioned`n| count"
            QueryTemplate = $item.Source.Replace('__PARTITION_FILTER__', $partition)
        }
    }
    return @($definitions)
}

function Get-PraPasskeyRegistrationQueryDefinition {
    param([int]$Days = 180)
    $window = "${Days}d"
    $partition = '| where hash(UserId, __PARTITIONS__) == __PARTITION__'
    $source = @"
AuditLogs
| where TimeGenerated >= ago($window)
| where Result =~ "success"
| where ActivityDisplayName in~ ("User registered security info", "Admin registered security info")
    or ((ActivityDisplayName has "passkey" or ActivityDisplayName has "FIDO")
        and ActivityDisplayName has_any ("register", "create", "add")
        and not(ActivityDisplayName has_any ("option", "start", "cancel", "delete", "remove")))
| extend DetailText=strcat(ActivityDisplayName, " ", ResultDescription, " ", ResultReason, " ", tostring(AdditionalDetails), " ", tostring(TargetResources))
| where DetailText has_any ("passkey", "fido")
| mv-expand TargetResource=TargetResources
| extend UserId=tostring(TargetResource.id)
| where isnotempty(UserId)
__PARTITION_FILTER__
| summarize FirstPasskeyRegistration=min(TimeGenerated),
            LastPasskeyRegistration=max(TimeGenerated)
  by UserId
"@
    $unpartitioned = $source.Replace('__PARTITION_FILTER__', '')
    return [pscustomobject]@{
        Name = 'userPasskeyRegistrations'
        ProbeQuery = "$unpartitioned`n| take 300001"
        CountQuery = "$unpartitioned`n| count"
        QueryTemplate = $source.Replace('__PARTITION_FILTER__', $partition)
    }
}

function Get-PraCombinedLogAnalyticsBundle {
    param([int]$Days = 180)
    $window = "${Days}d"
    $methodDays = [math]::Min($Days, 90)
    $datasetNames = @(
        'authenticationMethodUsage',
        'userActivity',
        'appUsage',
        'failureSummary',
        'signInExperience',
        'blockedUsers',
        'registrationEvents',
        'riskSummary',
        'nonInteractiveFailures',
        'userPasskeyRegistrations',
        'userAuthenticationMethodUsage',
        'userAppUsage',
        'userFailureSummary',
        'userSignInExperience',
        'userRegistrationEvents',
        'userRiskSummary',
        'userNonInteractiveFailures'
    )
    $query = @"
let _methodByUser = materialize(
    SigninLogs
    | where TimeGenerated >= ago(${methodDays}d)
    | where ResultType == 0 and IsInteractive == true and isnotempty(UserId)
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
      by UserId, AuthenticationMethod
);
let _appByUser = materialize(
    SigninLogs
    | where TimeGenerated >= ago($window)
    | where isnotempty(UserId) and isnotempty(AppId)
    | extend AuthText=tostring(AuthenticationDetails)
    | summarize HasSuccess=countif(ResultType == 0) > 0,
                AuthRows=make_set(AuthText, 32)
      by UserId, AppId, AppDisplayName, CorrelationId
    | where HasSuccess
    | extend AuthText=strcat_array(AuthRows, " ")
    | summarize Sessions=count(),
                PasskeySessions=countif(AuthText has "Passkey" or AuthText has "FIDO"),
                SmsSessions=countif(AuthText has "SMS" or AuthText has "text message"),
                PasswordSessions=countif(AuthText has "Password")
      by UserId, AppId, AppDisplayName
);
let _failByUser = materialize(
    SigninLogs
    | where TimeGenerated >= ago($window)
    | where ResultType != 0
    | summarize Events=count(), FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated)
      by UserId, ResultType, ResultDescription, AppId, AppDisplayName
);
let _interactive = SigninLogs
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
        or AuthText has "strong authentication";
let _riskByUser = materialize(
    AADRiskyUsers
    | where TimeGenerated >= ago($window)
    | summarize Events=count(), FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated)
      by Id, RiskLevel, RiskState, RiskDetail
);
let _niByUser = materialize(
    AADNonInteractiveUserSignInLogs
    | where TimeGenerated >= ago($window)
    | where tostring(ResultType) !in ("0", "Success", "success")
    | summarize Events=count(), FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated)
      by UserId, ResultType, ResultDescription, AppId, AppDisplayName
);
_methodByUser
| summarize SignIns30=sum(SignIns30), SignIns60=sum(SignIns60), SignIns90=sum(SignIns90)
  by AuthenticationMethod;
SigninLogs
| where TimeGenerated >= ago($window)
| where ResultType == 0 and isnotempty(UserId)
| extend IsPasskey=tostring(AuthenticationDetails) has_any ("Passkey", "FIDO")
| summarize SuccessfulSignIns=count(),
            FirstSuccessfulSignIn=min(TimeGenerated),
            LastSuccessfulSignIn=max(TimeGenerated),
            FirstPasskeySignIn=minif(TimeGenerated, IsPasskey)
  by UserId;
_appByUser
| summarize Sessions=sum(Sessions),
            PasskeySessions=sum(PasskeySessions),
            SmsSessions=sum(SmsSessions),
            PasswordSessions=sum(PasswordSessions),
            Users=count(),
            PasskeyUsers=countif(PasskeySessions > 0),
            SmsUsers=countif(SmsSessions > 0)
  by AppId, AppDisplayName;
_failByUser
| summarize Events=sum(Events), Users=dcount(UserId),
            FirstSeen=min(FirstSeen), LastSeen=max(LastSeen)
  by ResultType, ResultDescription, AppId, AppDisplayName;
_interactive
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
            NoMfaEvidenceUsers=dcountif(UserId, ResultType == 0 and HasMfaEvidence == false);
_failByUser
| where ResultType in (50055, 50173, 50199, 53003)
| summarize Events=sum(Events), FirstSeen=min(FirstSeen), LastSeen=max(LastSeen),
            Apps=make_set(AppDisplayName, 20)
  by UserId, ResultType;
AuditLogs
| where TimeGenerated >= ago($window)
| where ActivityDisplayName has "security info"
    or ActivityDisplayName has "authentication method"
    or ActivityDisplayName has "FIDO"
    or ActivityDisplayName has "passkey"
| summarize Events=count(), Successful=countif(Result =~ "success")
  by Week=startofweek(TimeGenerated), ActivityDisplayName, Result
| order by Week asc;
_riskByUser
| summarize Events=sum(Events), Users=dcount(Id),
            FirstSeen=min(FirstSeen), LastSeen=max(LastSeen)
  by RiskLevel, RiskState, RiskDetail;
_niByUser
| summarize Events=sum(Events), Users=dcount(UserId),
            FirstSeen=min(FirstSeen), LastSeen=max(LastSeen)
  by ResultType, ResultDescription, AppId, AppDisplayName;
AuditLogs
| where TimeGenerated >= ago($window)
| where Result =~ "success"
| where ActivityDisplayName in~ ("User registered security info", "Admin registered security info")
    or ((ActivityDisplayName has "passkey" or ActivityDisplayName has "FIDO")
        and ActivityDisplayName has_any ("register", "create", "add")
        and not(ActivityDisplayName has_any ("option", "start", "cancel", "delete", "remove")))
| extend DetailText=strcat(ActivityDisplayName, " ", ResultDescription, " ", ResultReason, " ", tostring(AdditionalDetails), " ", tostring(TargetResources))
| where DetailText has_any ("passkey", "fido")
| mv-expand TargetResource=TargetResources
| extend UserId=tostring(TargetResource.id)
| where isnotempty(UserId)
| summarize FirstPasskeyRegistration=min(TimeGenerated),
            LastPasskeyRegistration=max(TimeGenerated)
  by UserId
| take 300001;
_methodByUser
| take 300001;
_appByUser
| take 300001;
_failByUser
| where isnotempty(UserId)
| take 300001;
_interactive
| summarize InteractiveEvents=count(),
            SuccessfulInteractive=countif(ResultType == 0),
            FailedInteractive=countif(ResultType != 0),
            DurationSamples=countif(ResultType == 0 and DurationMs > 0),
            DurationTotalMs=sumif(DurationMs, ResultType == 0 and DurationMs > 0),
            CaNotAppliedSuccess=countif(ResultType == 0 and ConditionalAccessStatus =~ "notApplied"),
            NoMfaEvidenceSuccess=countif(ResultType == 0 and HasMfaEvidence == false)
  by UserId
| take 300001;
AuditLogs
| where TimeGenerated >= ago($window)
| where ActivityDisplayName has "security info"
    or ActivityDisplayName has "authentication method"
    or ActivityDisplayName has "FIDO"
    or ActivityDisplayName has "passkey"
| mv-expand TargetResource=TargetResources
| extend UserId=tostring(TargetResource.id)
| where isnotempty(UserId)
| summarize Events=count(), Successful=countif(Result =~ "success")
  by UserId, Week=startofweek(TimeGenerated), ActivityDisplayName, Result
| take 300001;
_riskByUser
| extend UserId=tostring(Id)
| where isnotempty(UserId)
| project UserId, RiskLevel, RiskState, RiskDetail, Events, FirstSeen, LastSeen
| take 300001;
_niByUser
| where isnotempty(UserId)
| take 300001
"@
    return [pscustomobject]@{
        DatasetNames = $datasetNames
        Query = $query
    }
}

Export-ModuleMember -Function Get-PraQueries, Get-PraPasskeyRegistrationQueryDefinition, `
    Get-PraUserDetailQueryDefinitions, Get-PraCombinedLogAnalyticsBundle

