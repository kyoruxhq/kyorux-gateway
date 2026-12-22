# Recovery rehearsal report - DRAFT / NOT RELEASE EVIDENCE

Replace the status only after execution. A report does not itself constitute
approval. CI checks the other maintainer's final-head PR review by default.

## Identity and provenance

- Candidate Kyorux version / source SHA / candidate build run:
- OCI index digest / amd64 digest / arm64 digest:
- Debian package name, version, architecture and SHA-256 / build inputs:
- Source Kong exact patch, image and per-platform digest:
- Recovery image (same pinned source) / configuration SHA-256:
- Harness SHA / decK version and digest / PostgreSQL and helper images:
- Operator / UTC start and finish / reviewer / review PR:
- Host OS, CPU, Docker context/version / container architecture:
- Execution native or emulated (ARM64 must be native):
- Mode / actual configuration delivery / isolated resource names:

## Commands and evidence

Record exact commands, sanitized environment/configuration, every exit status,
report/log paths and SHA-256, retained raw artifacts, access policy and retention.
Explain fixture provisioning, backup creation and restore, migrations, traffic
switch and cleanup. Attach console logs including setup failures, not just totals.

## Results per source x mode x architecture

| Scenario | Command/log reference | Expected behavior | Observed result | pass/fail/pending |
| --- | --- | --- | --- | --- |
| Baseline configuration and startup | | | | pending |
| Services/routes, consumers, plugins, upstream/target, TLS/SNI | | | | pending |
| Proxy and valid/invalid credentials | | | | pending |
| PostgreSQL: migrations up, blue-green, finish | | | | pending |
| PostgreSQL: decK sync, subsequent update and export comparison | | | | pending |
| PostgreSQL: pre-upgrade backup restored into a clean DB | | | | pending |
| PostgreSQL: post-backup write and revocation reconciliation | | | | pending |
| PostgreSQL: encrypted-key recovery / recreated keys | | | | pending |
| DB-less: original and later persisted declarative file | | | | pending |
| DB-less: restart retains update | | | | pending |
| DB-less: previous image/configuration recovery | | | | pending |
| Reconciled changes and denied revoked credentials | | | | pending |

Remove mode-inapplicable rows with a reason, not a synthetic pass. Summarize
passed/failed assertions, incomplete setup and every missing required scenario.

## Data and restrictions

- Backup identity, checksum, UTC consistency point and restore verification:
- Changes after backup (creates, updates, deletions, rotations, revocations):
- Recovered data, known loss, approved reconciliation and denial checks:
- Encryption key availability, pre-encryption backup or recreation procedure:
- Migration phases and support boundary (no general migrated-DB downgrade):
- Downtime / observed signals / deployment-specific objectives if agreed in #51:
- Limitations, evidence gaps and owners:
- Cleanup resource list, authorization and observed outcome:

## Review decision

Link the exact manifest, evidence PR final SHA and GitHub review or
[recorded waiver](../guides/release.md#one-off-review-waiver). Explain why these
reports prove each required scenario against the recorded artifacts.
List blockers explicitly. A pending scenario prevents publication.
