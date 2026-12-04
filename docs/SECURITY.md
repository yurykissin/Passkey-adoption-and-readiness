# Security and privacy

- The toolkit is read-only. It does not contain Graph write scopes or tenant
  mutation commands.
- `raw/evidence.json` can contain UPNs, object IDs, policy names, application
  names, authentication posture and security telemetry. Never share it.
- `visual/index.html` contains the analyzed tenant data and is also local-only.
- `manifest.json` records SHA-256 hashes for corruption detection.
- `Export-PraSafeBundle.ps1` removes tenant and user identifiers, application
  names and policy names. Its aggregates are still confidential.
- `output/` is excluded from Git.
- Prefer certificate authentication for unattended operation. Do not store
  client secrets in scripts, configuration files or command history.

