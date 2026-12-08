# PasskeyRolloutAnalyzer

**A read-only, end-to-end Microsoft Entra passkey rollout evidence toolkit.**

PasskeyRolloutAnalyzer queries current tenant state from Microsoft Graph,
aggregates historical activity in Azure Monitor Log Analytics, calculates
adoption and modernization signals deterministically, and creates a
self-contained offline HTML report plus JSON, CSV and integrity evidence.

It does not change the tenant, upload data, require an AI model or infer survey
and application-code facts from identity logs.

> [!IMPORTANT]
> This is an independent community project, not a Microsoft product or supported
> Microsoft service. It is provided without warranty. Validate permissions,
> licensing, retention, queries, calculations and conclusions before using its
> output for security, operational or executive decisions. Full reports contain
> sensitive tenant data and must remain local.

## Screenshots

The screenshots below use synthetic sample evidence and contain no customer or
production tenant data.

### Executive rollout view

![Executive passkey adoption and readiness dashboard using synthetic data](docs/images/executive-dashboard.png)

### Automatic workforce-group filtering

![Executive dashboard filtered to a synthetic workforce group](docs/images/workforce-group-filter.png)

## Quickstart

Requirements: PowerShell 7, `Microsoft.Graph.Authentication`, `Az.Accounts`, an
Entra read role and Log Analytics workspace read access.

```powershell
pwsh ./scripts/Test-Prerequisites.ps1 -Install

pwsh ./scripts/Invoke-PasskeyRolloutAnalyzer.ps1 `
  -TenantId contoso.onmicrosoft.com `
  -WorkspaceId 00000000-0000-0000-0000-000000000000
```

The analyzer automatically discovers Entra groups and nested user membership.
The offline report includes a **Report population** dropdown that refreshes all
KPIs, charts, applications, failures, risk and MFA/Conditional Access signals
for the selected group. No group IDs or names are required.

The optional cohort map is retained only for custom display names. To rename
specific groups, copy `samples/cohorts.json`, provide the group IDs and preferred
names, and pass the file with `-CohortMapPath`.

### Authentication behavior

A full interactive run needs two access-token audiences:

1. Microsoft Graph for current passkey methods and identity policy.
2. Azure Log Analytics for scalable historical telemetry.

The tool reuses matching cached contexts, preselects the same account and skips
subscription enumeration. On a machine with no cached contexts, the first full
interactive run can still require one Graph sign-in and one Azure sign-in. Later
runs reuse them. Certificate or client-secret mode authenticates both services
non-interactively.

The command opens:

```text
output/<timestamp>/visual/index.html
```

Use the full current-method scan when the 36-hour registration-report lag is
unacceptable:

```powershell
pwsh ./scripts/Invoke-PasskeyRolloutAnalyzer.ps1 `
  -WorkspaceId <workspace-id> `
  -FullPasskeyScan
```

Current-state-only run without Log Analytics:

```powershell
pwsh ./scripts/Invoke-PasskeyRolloutAnalyzer.ps1 -SkipLogAnalytics
```

### Long-running passkey inventory

CLI progress bars show current/total and percentage for passkey users,
Log Analytics datasets and partitions, workforce-group resolution, and JSON,
CSV, HTML and integrity-manifest exports. Graph page exports show received
items and the service-provided total when available. Endpoints that omit a
total display `current / unknown` instead of an invented percentage until the
last page arrives. A single server-side query shows `0 / 1` while waiting and
`1 / 1 (100%)` when its response arrives; it cannot report server-side row
progress. Progress bars are cleared on success or error.

The current-method inventory makes one per-user request in sequential Graph
batches of up to 20. It is not a single bulk export. Progress shows processed,
successful and failed users, retries, elapsed time and an estimated remaining
time; `run.log` receives progress updates about every 15 seconds between requests.
A slow in-flight request can delay those updates. Retry warnings record
throttling/service errors and the wait, honoring Graph's `Retry-After` header.
Failed requests are not evidence that a user has no passkey.

Avoid `-FullPasskeyScan` unless you need to bypass registration-report lag:
the default queries only users reported as having FIDO2/passkeys, whereas a full
scan queries every enabled user. Evidence is saved only after collection
completes; an interrupted run cannot currently resume. Updating the script does
not change a process already running.

## Try it without tenant access

```powershell
pwsh ./samples/Test-Offline.ps1
```

## What it produces

| Capability | Output |
| --- | --- |
| Current passkey holders | Per-user Graph FIDO2/passkey method inventory |
| Active-user adoption | 1+, 1-9 and 10+ successful sign-in cohorts |
| Population adoption | Optional group-backed workforce cohorts |
| Automatic group filtering | Complete precomputed analysis for every discovered Entra group |
| Executive trajectory | Active/all adoption, registered versus remaining, interval velocity and 90% target gap |
| Interactive chart range | Slider plus 30/60/90/180-day presets, constrained to collected evidence |
| Sign-in experience | Median/P95 Entra processing duration, failed events, CA notApplied and no-MFA-evidence signals |
| Configured authentication methods | Population-scoped pie chart of user-method registrations, with counts, shares and source coverage |
| Actual sign-in methods | Successful interactive sign-in events by last successful authentication step, with 30/60/90-day selection |
| Application lens | Per-app passkey share, SMS volume and passkey holders still receiving SMS |
| Passwordless readiness | Failure codes 50055, 50173, 50199 and 53003 |
| Risk controls | Current risk-related Conditional Access and password-change controls |
| Registration evidence | Weekly retained audit events, clearly separated from current state |
| Trend | Current-state adoption across retained analyzer snapshots |
| Report | Offline responsive HTML, JSON and CSV |
| Integrity | SHA-256 manifest |
| Safe sharing | Aggregate, name-free JSON bundle |

## Output layout

```text
output/<timestamp>/
  raw/evidence.json
  analysis/analysis.json
  report/summary.json
  report/applications.json
  report/*.csv
  visual/index.html
  safe/
  manifest.json
  run.log
```

All output is sensitive and Git-ignored.

The adoption-detail tables include workforce-group and activity-population
searches, matching the application search. Click any table column heading to
toggle ascending/descending sorting (also available by keyboard). Search keeps
the selected sort order. The authentication-method pie uses registration-report
evidence, which can lag by up to 36 hours; users can have multiple methods, so
slices represent registrations rather than mutually exclusive user populations.
The executive page stays focused on management metrics; workforce comparisons
are in **Adoption detail**. Layouts and chart labels adapt to the desktop browser
width, and table columns wrap within their available space.
The desktop report uses the available monitor width rather than a fixed-width
centered column. Changing **Report population** rebuilds all scoped views,
including both authentication-method pies; each pie names its population.
Applications default to **Only applications with recorded SMS activity**.
Clear that checkbox to see all measured applications, including those with no
recorded SMS; zero SMS counts are not evidence that an application uses SMS.

The actual-sign-in pie requires a new Log Analytics collection with this version.
Older evidence snapshots do not contain this breakdown. Its 30/60/90-day buttons
use collected event counts, never estimates from configured methods; periods
longer than the requested collection window are disabled.

Use the chart checkboxes to show or hide individual methods, line series,
registration intervals and workforce groups. **Select all** and **Clear all**
reset each chart independently. Pie totals and percentages use only the selected
methods, with the original total still shown. Selections survive reporting-period
changes and browser resizing; they do not change KPIs, tables or exported evidence.

## Optional workforce group aliases

```json
{
  "cohorts": [
    { "name": "Core workforce", "groupId": "<group-object-id>" },
    { "name": "Periodic workforce", "groupId": "<group-object-id>" },
    { "name": "Incoming users", "groupId": "<group-object-id>" }
  ]
}
```

## Unattended Graph authentication

```powershell
pwsh ./scripts/Invoke-PasskeyRolloutAnalyzer.ps1 `
  -TenantId <tenant-id> `
  -ClientId <application-id> `
  -CertificateThumbprint <thumbprint> `
  -WorkspaceId <workspace-id> `
  -NoOpen
```

The same service principal and certificate authenticate both Microsoft Graph
and Azure Monitor. It needs the documented Graph application permissions and
Log Analytics workspace read access.

## Safe aggregate export

```powershell
pwsh ./scripts/Export-PraSafeBundle.ps1 `
  -SnapshotPath ./output/<timestamp>
```

Share neither `raw/evidence.json` nor the local HTML report.

## Documentation

- [Methodology](docs/METHODOLOGY.md)
- [Permissions and licensing](docs/PERMISSIONS.md)
- [Security and privacy](docs/SECURITY.md)
- [Disclaimer](DISCLAIMER.md)

## Validation

```powershell
pwsh -c "Invoke-Pester ./tests -Output Detailed"
pwsh ./samples/Test-Offline.ps1
pwsh ./samples/Test-LargeTenant.ps1
```

The large-tenant validation generates 120,000 synthetic users and verifies that
the analysis and report datasets remain aggregate and bounded. The group-scale
test also builds 100 complete workforce-group analyses.

## Official Microsoft references

- https://learn.microsoft.com/graph/api/fido2authenticationmethod-list?view=graph-rest-1.0
- https://learn.microsoft.com/graph/api/authenticationmethodsroot-list-userregistrationdetails?view=graph-rest-1.0
- https://learn.microsoft.com/azure/azure-monitor/reference/tables/signinlogs
- https://learn.microsoft.com/azure/azure-monitor/reference/tables/auditlogs
- https://learn.microsoft.com/entra/identity/monitoring-health/concept-sign-in-log-activity-details
- https://learn.microsoft.com/entra/identity/monitoring-health/reference-reports-data-retention

MIT licensed. Community project, not a Microsoft product.

