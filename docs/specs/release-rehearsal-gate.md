# Reviewed recovery evidence and immutable promotion

Issue #127, epic #117. No candidate has been approved.

## Contract

Before a version tag can publish, lint and the full release specs must pass for
its SHA. A separate release job reads a candidate manifest from main at
`docs/release-evidence/<candidate SHA>.json`. The manifest identifies a merged
PR containing reports and redacted logs, all pinned by SHA-256. By default,
GitHub must record an APPROVED review by the other named maintainer on that
PR's final head commit. A [one-off waiver](../guides/release.md#one-off-review-waiver)
can satisfy the approval requirement when that maintainer is unavailable.
The waiver must be in the merged manifest and identify the current repository
admin who merged the evidence PR. Maintainer changes requested, missing files,
hash mismatches, pending scenarios and a different candidate still fail closed.
Main's manifest must match both the final PR head and the merge commit.

Coverage is Kong 3.8 and 3.9 x PostgreSQL and DB-less x amd64 and arm64.
ARM64 must be native. PostgreSQL delivery is decK gateway sync; DB-less uses
a persistent declarative file. KIC and hybrid are outside this contract.

The manifest pins the existing private OCI index and both platform manifests.
Publication copies the index bytes to the version tag through the registry API,
then verifies the digest. There is no release rebuild. Each child image must
report the candidate revision and expected architecture, and passes the existing
smoke, E2E and scan checks before promotion. Any new index requires new evidence.
The index may also carry Buildx attestation entries (platform `unknown/unknown`,
annotation `vnd.docker.reference.type=attestation-manifest`); each must refer to
one of the two reviewed platform images, and any other entry blocks promotion.
The candidate is staged by the normal private development build process; ARM64
and multi-platform candidate assembly remain prerequisites, not assumed features.

## Trust and external configuration

On 2026-11-23 the organization API reports Free. The repository is private;
the only environment has no required reviewers. Private environment reviewers
are unavailable on Free/Team. Use real PR reviews through the API instead of an
unprotected environment name. API failure blocks publication. Repository admins
and users able to replace workflows remain trusted. Restrict tag creation,
workflow changes and package writes; keep all packages private and public signing
off. The gate is mandatory within the supplied publication workflow; it cannot
constrain arbitrary administrator pushes or future Marketplace workflows.

## Dependencies and validation

This branch incorporates #120 / PR #161's `kyorux-oss` package/artifact naming
and committed Kyorux version. Merge #161 first. The promotion job retains its
version/tag equality check and verifies both platform image version labels as
well as their source revision. #51 owns AMI-specific evidence and operational
criteria. Linked rehearsal automation extends PR #166; its current Admin API
fixture, diagnostic downgrade and ephemeral POST /config do not satisfy the
formal delivery/recovery contract. Unit tests exercise the live-gate logic with
API and registry boundaries mocked; no release or registry deletion is tested.


Candidate preparation explicitly selects isolated Bazel/cache policy before
rehearsal. The promotion job verifies the `io.kyorux.build-cache=isolated` marker
on both child images, along with their source revision and version. This marker
records build policy, not maintainer approval: reviewed construction logs,
actual package-version assertions, package checksums and recovery evidence are
still required. Normal development image labels include `-dev+<short SHA>` and
cannot satisfy the candidate version/isolated-build checks. Package naming and
version proposals remain provisional under #120/#161; these safeguards do not
approve those choices. Promotion performs no Bazel/Docker build or cache reuse.
