# Methodology

## Evidence boundary

The analyzer separates four evidence classes:

1. **Current state** from Microsoft Graph: users, current FIDO2/passkey methods,
   Conditional Access, authentication-method policy and risk state.
2. **Historical activity** from Log Analytics: sign-ins, app-method usage,
   failures, audit events and risk events.
3. **Retained snapshots**: current-state history that cannot be reconstructed
   from expired activity logs.
4. **External evidence**: survey, helpdesk, customer sentiment, app source,
   HAR captures and projections. These are not inferred from Entra telemetry.

## Adoption

- All measured users: enabled users with at least one successful interactive
  sign-in in the selected window.
- Active users: enabled users with at least ten successful interactive sign-ins.
- Occasional users: enabled users with one to nine successful sign-ins.
- Current passkey holder: an enabled user reported with a FIDO2/passkey method
  in `/reports/authenticationMethods/userRegistrationDetails` (default bulk
  mode), or with at least one current method returned by
  `/users/{id}/authentication/fido2Methods` when `-DetailedPasskeyInventory` or
  `-FullPasskeyScan` is used.
- Adoption: current passkey holders in the cohort divided by enabled measured
  users in that cohort.

By default, collection uses the bulk registration report plus `AuditLogs`
passkey registration timestamps, avoiding tens of thousands of per-user Graph
calls. Because the registration report can lag by up to 36 hours and reports
registered method types rather than individual hardware keys, use
`-DetailedPasskeyInventory` (with optional `-BaselineEvidencePath` delta reuse)
for per-key metadata, or `-FullPasskeyScan` to query every enabled user directly.

## Application usage

Log Analytics groups rows by user, application and `CorrelationId`, then marks
the grouped session successful when any row succeeds. Authentication detail text
is searched for passkey/FIDO, SMS/text message and password signals.

Microsoft documents that correlation IDs can group multiple sign-in rows but
their accuracy is not guaranteed. Application results are therefore evidence
signals, not a protocol-level attempt ledger.

## Historical trend

Each run is immutable. The report reads earlier `report/summary.json` files and
adds the current point. This is the authoritative trend for current method
state. Audit registration events are displayed separately and are never labeled
as current holders or net adoption.

The executive chart also reconstructs a within-window curve for current passkey
holders (from retained `AuditLogs` passkey registration events in default bulk
mode, cross-checked against earlier passkey sign-ins so pre-window holders
adding another key remain in the baseline; or from the earliest
`createdDateTime` of each existing `fido2Methods` record in detailed/full mode).
At each interval it shows:

- registered active users and active users remaining,
- active-user adoption,
- all-measured-user adoption,
- new registrations in the interval.

This first-run reconstruction cannot include methods that were deleted or the
historical active-user denominator. Recurring analyzer snapshots preserve those
state changes and become the authoritative trend from the first retained run
forward.

The HTML report can shorten the visible trailing period without recollecting
data. The range slider and presets filter the embedded chart points only; they
never extrapolate beyond the collected evidence window.

## Actual authentication-method usage

The executive pie counts successful interactive `SigninLogs` events with a user
ID in trailing 30-, 60- and 90-day periods. It is separate from configured
registrations and application-session estimates. Each log event contributes to
one slice: its last successful `AuthenticationDetails` step, ordered by step
timestamp and then array position. Thus an event using password followed by SMS
is counted under SMS, not twice. Method labels are preserved from the logs;
previously satisfied claims remain identifiable instead of being assigned to a
method that the event did not record. Missing or exclusively unsuccessful step
details contribute to **Not recorded**, not to password or MFA.

KQL computes the three periods directly, retaining only counts per method (and
per user for group filtering), not raw authentication steps. Group analyses sum
those per-user counts. Each count is a log event, not a deduplicated end-to-end
authentication attempt. Periods end at query time and are bounded by the
requested collection window; a 45-day collection enables only the 30-day view.
Workspace retention or ingestion gaps can still reduce coverage. Empty/missing
datasets are reported as unavailable evidence. An older snapshot without this
dataset must be recollected; current configured methods cannot reconstruct it.

## Sign-in experience and control signals

The analyzer aggregates interactive `SigninLogs` into four management signals:

- median and 95th-percentile `DurationMs` for successful events,
- failed interactive event rate and affected users,
- successful events where `ConditionalAccessStatus` is `notApplied`,
- successful events with no MFA evidence in `AuthenticationRequirement`,
  `AuthenticationDetails` or `AuthenticationMethodsUsed`.

`DurationMs` is an Entra sign-in event duration, not a complete measurement of
what a user experienced from starting an application until it became usable.

Microsoft defines Conditional Access `notApplied` as no policy having both the
user and application in scope for that event. A user counted here can still be
covered by Conditional Access for other applications or sign-ins.

The no-MFA-evidence metric is intentionally conservative. Microsoft warns that
authentication requirements can be satisfied by an existing token claim and
that authentication details can initially be incomplete. The report therefore
labels this as missing recorded evidence rather than "MFA bypass" or "user
without MFA."

## Large tenants

The collection and analysis path is designed for tenants above 100,000 users:

- Default bulk collection uses paged `/users` and `userRegistrationDetails`
  endpoints without per-user `/fido2Methods` calls.
- Optional per-user passkey reads (`-DetailedPasskeyInventory`,
  `-FullPasskeyScan`) use concurrent Graph JSON `$batch` waves (20 requests per
  batch, adaptive backoff, optional `lastUpdatedDateTime` delta reuse).
- Log Analytics datasets run concurrently with a cached bearer token; user-level
  datasets probe up to 300,000 rows in a single pass and partition automatically
  only when larger.
- Sign-in session processing and per-application aggregation happen in KQL.
- The application dataset returns one aggregate row per application, not one row
  per user and application.
- The HTML embeds aggregate application data and bounded chart series rather
  than raw sign-in rows.
- User activity remains one compact row per measured user so the active-user
  denominator can be joined deterministically by object ID.
- Graph group delta retrieves group metadata and membership relationships in one
  paged synchronization. Nested groups are resolved locally to user membership.
- User-level Log Analytics aggregates are counted first and automatically split
  into partitions of at most 300,000 estimated rows.
- PowerShell indexes telemetry once by user ID, then computes group aggregates
  from membership edges without rescanning every telemetry row for every group.
- Only aggregate group analyses are embedded in the HTML. Raw user-level detail
  remains in the sensitive local evidence snapshot and is never rendered.

Run `pwsh ./samples/Test-LargeTenant.ps1` to exercise the analysis engine with a
synthetic 120,000-user tenant and 100 workforce groups.

## Workforce group filtering

The default live collection discovers all Entra groups with user members. The
report stores a complete aggregate analysis for each group and switches datasets
locally through the **Report population** dropdown. The HTML performs no tenant
calls and requires no local web server.

Application, failure, registration, risk, noninteractive failure and sign-in
experience data are first aggregated by user in Log Analytics. PowerShell joins
those rows to group membership and discards user-level detail before report
rendering. Organization-wide duration uses median and 95th percentile. A group
uses the weighted average of available duration samples because percentiles
cannot be merged exactly from bounded per-user aggregates.

## Data quality

The report always carries its limitations. Empty or unavailable data is shown as
missing evidence rather than converted into a successful or zero-risk result.

Official field and interpretation references:

- https://learn.microsoft.com/azure/azure-monitor/reference/tables/signinlogs
- https://learn.microsoft.com/entra/identity/authentication/howto-mfa-reporting
- https://learn.microsoft.com/entra/identity/monitoring-health/reports-faq

