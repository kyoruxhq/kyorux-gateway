# KyUI access and audit

Identify whether the failure happened at the identity provider, in the KyUI
sign-in callback or after sign-in when calling a gateway connection.

- A provider-side password failure usually stays with the provider. The
  provider's audit record is required to investigate that step.
- The KyUI sign-in callback redirects to the browser on both success and
  failure. Use the KyUI audit event and reason with the HTTP request ID to
  determine the outcome.
- In connection-scoped mode, verify the effective role on the affected
  connection. Gateway roles and console administration are separate
  permissions. Check whether the audit describes a missing grant or an
  insufficient role.
- Correlate session.created, session.logout, session.expired and
  session.revoked by opaque session ID when those events are available in
  the deployed version. Confirm the lifecycle reason before explaining why
  a session ended.

Ask the operator for the deployed KyUI version and redacted event metadata.
The pilot has no direct KyUI audit or identity-provider connector. Live
verification depends on evidence supplied by the operator.

Related architecture in docs/specs/admin-console.md.
