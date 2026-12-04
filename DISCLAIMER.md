# Disclaimer

PasskeyRolloutAnalyzer is a community toolkit and is not a Microsoft product.
It is not covered by Microsoft product support, service-level agreements or
product warranties.

The toolkit is provided "as is", without warranties or guarantees of accuracy,
fitness, availability or completeness. Use it at your own risk. You are
responsible for validating:

- tenant permissions, licensing and data-retention prerequisites,
- Microsoft Graph and Azure Monitor query results,
- calculations, classifications and interpretation limitations,
- security, privacy, regulatory and organizational requirements,
- conclusions used for security, operational or executive decisions.

The toolkit performs read-only collection from Microsoft Graph and Azure
Monitor Log Analytics, but read access can expose highly sensitive identity and
security information. Read-only behavior does not make the resulting data safe
to distribute.

Tenant output is sensitive. Keep full snapshots local and share only the
aggregate safe bundle produced by `Export-PraSafeBundle.ps1`.

Authentication, Conditional Access, MFA and sign-in telemetry can be delayed,
incomplete or context-dependent. Reported signals are evidence for review, not
proof that a user, application or tenant is secure, compromised, compliant or
noncompliant.

