# Release recovery rehearsal

The first rehearsal is mandatory before the first release. A template or a
passing development run does not approve a release. The candidate must exist
before formal validation: use the exact SHA and immutable artifacts that will
be promoted. See [the gate design](../specs/release-rehearsal-gate.md).

## Current evidence and scope

[The harness](../../kyorux/test/upgrade-rehearsal/README.md) runs the
rehearsal. Preliminary amd64 native results reported PostgreSQL
115/115 and DB-less 55/55 for each of Kong 3.8.0 and 3.9.4. That target was a
main development image, not a formal candidate. These are useful preparation
evidence. They do not satisfy the candidate gate. The candidate workflow now runs both
modes on native amd64 and ARM64, using the candidate digest and pinned Kong
OSS 3.8.0 and 3.9.4 platform digests.

The required matrix has eight rows:

| Source (exact patch + digest) | Mode / delivery | Execution architecture |
| --- | --- | --- |
| Kong OSS 3.8 | PostgreSQL / decK gateway sync | amd64, arm64 |
| Kong OSS 3.9 | PostgreSQL / decK gateway sync | amd64, arm64 |
| Kong OSS 3.8 | DB-less / persisted declarative file | amd64, arm64 |
| Kong OSS 3.9 | DB-less / persisted declarative file | amd64, arm64 |

Record native or emulated execution; ARM64 must run natively. KIC and hybrid
are outside the first candidate. GitOps can deliver to PostgreSQL with decK;
record the actual mechanism. No local ARM64 development build automatically
qualifies as the candidate. Verify its source revision, build inputs, labels,
package checksum and registry platform digest before selecting it.

## Prepare and execute

1. Assign an operator and, by default, the other maintainer as reviewer.
   Inventory the exact candidate SHA, OCI index and both child digests, native
   hosts, source patches and per-platform digests, matching recovery images,
   PostgreSQL version, decK/helper images and checksums, harness SHA,
   environment and commands.
   Keep a private copy of all images needed for recovery. Freeze these inputs.
2. Dispatch the private workflow with the full source SHA and OCI index digest.
   It verifies the index bytes and platform labels and runs four cases
   sequentially on each native architecture.

   ```bash
   gh workflow run recovery-rehearsal.yml --ref <workflow-ref> \
     -f candidate_sha=<source-sha> -f index_digest=sha256:<index-digest>
   ```

3. Review both `recovery-evidence-*` artifacts. The harness delivers
   PostgreSQL fixtures through pinned decK sync, exercises mixed-version
   operation, restores into fresh databases, and checks revocation and
   encrypted-key recovery. The DB-less tests persist both the update and the
   reconciled recovery configuration, and check both after restart. Each case
   uses its own disposable Compose project.
4. Record results with the [report template](../templates/recovery-rehearsal-report.md).
   Include exact inputs, commands, backup and configuration checksums,
   recovered/lost data, revocations and migration restrictions. Deployment
   thresholds remain tracked in #51.

## Submit concrete evidence for review

Commit redacted reports and console logs to a private evidence PR. Preserve raw
sensitive artifacts in controlled storage and record their access/retention
policy; never commit tokens, dumps, real keys or certificate private keys.
The candidate manifest at `docs/release-evidence/<candidate SHA>.json` must use
[the schema instructions](../release-evidence/README.md). Include exact commands,
assertion counts, restrictions and hashes. The gate reads each bound file in
full (raw content, up to GitHub's 100 MB file limit) and checks its size and
SHA-256; split only files above that limit and bind every part.
Keep evidence for the lifetime of the supported version, independently of short
Actions artifact retention. Reports must link any separately retained raw data.

Open the PR that adds or updates the manifest first to obtain its number, then
set `review_pr` in the manifest.
By default, the other maintainer reviews the final reports/logs
against the frozen artifacts and submits an actual APPROVED GitHub PR review.
If that maintainer is unavailable, follow the
[one-off review waiver procedure](release.md#one-off-review-waiver) before merge.
Merge the PR to main and point the release tag at the original candidate SHA.
The gate checks final-head approval or the recorded waiver, merged file
equality, the manifest change in that PR, checksums, complete passing coverage
and exact image digests at publication.
Any candidate, artifact, evidence or relevant scenario change requires another
review decision and matching evidence. Pending rows block; never fill them with
assumed passes. No initial evidence manifest is supplied by this implementation.

## Publication and external prerequisites

Tag runs retain lint and full release specs for the candidate. The release job
verifies image revision labels and index children, reruns smoke/E2E/scan on each
exact platform image on its native architecture, and copies the reviewed index
bytes to the full version tag without rebuilding. It refuses to replace an existing tag
pointing elsewhere. It does not publish `latest` or partial-version aliases.
A failure after a registry PUT may leave the version tag present: inspect its
digest and the failure before retrying. Do not automatically delete it.

The organization was Free and private on 2026-11-23. GitHub's
[private-environment required reviewers](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/review-deployments)
need Enterprise. The gate reads PR reviews with `pull-requests: read`,
evidence with `contents: read`, and repository metadata for a waiver.
Promotion needs package write access for this repository. Keep the reviewer
allowlist current through reviewed code.
Restrict release tag creation and workflow/package write access. Free private
repository protection limitations mean administrators remain trusted; document
any plan upgrade and configure required checks when available. Do not change
privacy or enable `KYORUX_PUBLIC_SIGNING` to obtain a protection feature.

PR #161 established version and package identity in the [release runbook](release.md).
The release job runs its version regression tests and
`kyorux/dev/release-version.py --check`, then verifies each platform image's
version label against that committed version.
#51 must gate actual AMI/package checksums and Marketplace publishing separately;
container evidence alone does not approve an AMI or its OS image. No Marketplace publication job exists
in this change, and no real registry withdrawal drill has been performed.

