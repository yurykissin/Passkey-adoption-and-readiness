# Permissions and licensing

PasskeyRolloutAnalyzer only requests read permissions.

| Dataset | Microsoft Graph permission |
| --- | --- |
| Users | `User.Read.All` |
| Cohort group membership | `GroupMember.Read.All`; hidden membership also needs `Member.Read.Hidden` |
| Current passkey methods (`-DetailedPasskeyInventory` / `-FullPasskeyScan` only) | `UserAuthMethod-Passkey.Read.All` |
| Registration details and sign-in reports | `AuditLog.Read.All` |
| Conditional Access | `Policy.Read.All` |
| Registration campaign and passkey configuration | `Policy.Read.AuthenticationMethod` |
| Risky users | `IdentityRiskyUser.Read.All` |

Interactive delegated access also requires a supported Entra role for the
requested report or policy data. Global Reader is the broad read-only option.
Use an app registration with application permissions and certificate
authentication for unattended collection.

Azure Monitor queries require read access to the target Log Analytics workspace,
such as Log Analytics Reader. The operator authenticates through `Az.Accounts`.
Interactive runs use a separate Graph token and Log Analytics token because they
have different audiences. Matching cached contexts are reused. Certificate
mode uses the same service principal for both and does not prompt.

Authentication-method activity and sign-in-log integration require Microsoft
Entra ID P1 or P2. Identity Protection and risk-based Conditional Access data
require P2.

Native Entra activity retention is 7 days on Free and 30 days on P1/P2. Longer
history must already be exported and retained in Log Analytics. Retention
changes are not retroactive.

