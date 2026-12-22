# Prepare a private Kyorux OSS release

Use this procedure with an issue-linked PR. Kyorux OSS is distributed under
Apache-2.0, with Kong provenance in LICENSE, NOTICE and the upstream changelog.
The first public release uses version `1.0.0` and the package name `kyorux-oss`.
A candidate becomes a release only after its required evidence is reviewed.

## Version and artifact identity

`KYORUX_VERSION` in `.requirements` is the source of the Kyorux version.
Use `MAJOR.MINOR.PATCH` for stable releases and
`MAJOR.MINOR.PATCH-rc.N` for release candidates. Alpha and beta suffixes
use the same numbered form. Increment the patch for compatible fixes, the
minor version for compatible additions, and the major version for breaking
changes. Record compatibility in the
[release version matrix](../compatibility.md#release-version-matrix).

| Item | Example |
| --- | --- |
| Product | Kyorux OSS API Gateway |
| Source version | `1.0.2` |
| Git tag | `v1.0.2` |
| Native package | `kyorux-oss` |
| Bazel Debian output | `bazel-bin/pkg/kyorux-oss.amd64.deb` |
| CI download artifact | `kyorux-oss-deb-amd64`, containing `kyorux-oss.deb` |
| Private image | `ghcr.io/kyoruxhq/kyorux-gateway:1.0.2` |

nFPM encodes prereleases according to the package manager's version rules.
For example, `1.0.0-rc.1` becomes `1.0.0~rc.1` in Debian metadata so
the stable `1.0.0` sorts after the candidate.
The build must pass `release-version.py --check-deb <package>` before image
assembly. It compares the actual Debian Version against the committed source
version (`-` converted to `~`), even on development builds. A successful Bazel
exit or an OCI label alone cannot establish package identity.

Normal non-tag images use `<source-version>-dev+<12-character SHA>` in
`org.opencontainers.image.version`. A matching tag or an explicit manual
candidate-preparation build uses the source version without the development
suffix. OCI version labels permit `+`; registry tags remain generated separately.
The package retains its source-derived Debian version, so ordinary development
packages are not themselves proof of release acceptance.
Commands, service names, installation paths, Lua modules and protocol headers
retain their compatible Kong names. The inherited `kong version` reports the
Kong baseline; use package metadata and OCI labels to identify Kyorux builds.
Keep Helm's `image.effectiveSemver: 3.9.4` for every Kyorux tag.

## Prepare the candidate PR

1. Set `KYORUX_VERSION` in `.requirements` and update the version matrix.
   Set `version` and `appVersion` in `charts/kyorux/Chart.yaml` and the
   default `ingress.gateway.image.tag` in `charts/kyorux/values.yaml` to the
   same version. The Helm CI checks enforce this contract.
2. Prepare release notes from `CHANGELOG-KYORUX.md`. On the release PR,
   move the applicable entries into a dated version section and retain an
   `Unreleased` section for subsequent work. Preserve upstream changelogs.
3. Record migration requirements, supported source versions, configuration
   differences, credential-encryption requirements and recovery constraints.
4. Run the checks below and record their SHA, architecture, artifact identity,
   logs and results in the PR. Wait for the required CI checks before merge.

## Validate without publication

Check that the planned `v1.0.2` tag matches the source version.

```bash
python3 kyorux/dev/release-version.py --check
python3 kyorux/dev/release-version.py --check --tag v1.0.2
bash charts/kyorux/ci/check.sh
python3 -B -m unittest discover -s charts/kyorux/ci
make lint
```

A mismatched tag fails. The image workflow validates release identity before
publication, including the promotion job introduced by #173. Build locally with the
[documented builder](../../kyorux/dev/README.md#1-builder-image-and-bazel-cache):

```bash
# Ordinary local builds use a development OCI version, including the source SHA.
BAZEL_JOBS=4 kyorux/dev/build-image.sh kyorux:development-check
# Explicit candidate preparation uses isolated caches; this does not publish.
KYORUX_CANDIDATE=true BAZEL_JOBS=4 kyorux/dev/build-image.sh kyorux:release-check
docker image inspect kyorux:release-check --format '{{json .Config.Labels}}'
kyorux/dev/release-checks.sh specs
kyorux/dev/release-checks.sh image kyorux:release-check
```

Run suites sequentially. The spec runner snapshots committed HEAD. Record the
SHA and ensure the locally built image comes from that checkout.
For native package verification inside the builder, run:

```bash
dpkg-deb --field bazel-bin/pkg/kyorux-oss.amd64.deb Package Version Architecture
```

Use `arm64` in that filename for a native ARM64 build. The expected package
is `kyorux-oss`. The current CI package build is amd64; the release contract
also needs a separately prepared native ARM64 artifact. Preserve each checksum
when recording evidence. For the complete required matrix and report
comparison, follow the [release checklist](../../kyorux/dev/README.md#release-checklist-for-a-private-gateway-image)
and [local checks guide](../../kyorux/dev/release-checks.md).

## Build the private native candidate index

Dispatch the native candidate workflow with the full SHA of the committed
release identity. The workflow ref selects the build procedure, while
`candidate_sha` selects the exact source both builders use.

```bash
gh workflow run arm64-trial.yml --ref <workflow-ref> -f candidate_sha=<source-sha>
```

The two jobs check the Debian version and the runtime image's platform,
version, revision and isolated cache label. Each tested platform image is
pushed under a run-specific private candidate tag after smoke, Go plugin,
decK and Trivy checks. The index job combines the exact platform digests.
Record the index and platform digests from the `candidate-evidence` artifact
and the Debian package SHA-256 from each native build log for the recovery
rehearsal. The workflow creates only candidate tags.

## Publication review

Before the first release, execute and review recovery evidence for the exact
candidate. The mandatory evidence gate and immutable promotion workflow
(`kyorux/release/`) block a release tag until that evidence is merged and
the review gate passes. Versioning alone does not establish release readiness
or authorize a release tag.

The combined release procedure is:

1. Prepare candidate images explicitly: use manual `image.yml` dispatch with
   `candidate=true` on the frozen source commit/ref, or set
   `KYORUX_CANDIDATE=true` for the documented native local builder. This bypasses
   Actions download-cache restore, uses a fresh Bazel output tree without
   repository/disk/remote cache reuse, and disables Docker layer reuse for the
   candidate runtime image. Both tag builds and candidate preparation enforce
   that construction mode. Retain the committed version/revision, actual package
   version assertion, package checksums, image digest and construction logs.
   The `io.kyorux.build-cache=isolated` label records this policy; it is not an
   approval or substitute for the reviewed build/rehearsal evidence.
   Main, scheduled and manual image workflows publish development artifacts;
   verify the actual digests rather than treating a mutable development tag as
   a frozen candidate. Prepare both architecture images and their OCI index.
2. Execute the agreed recovery matrix against that exact SHA and index/platform
   digests. Use #173's `docs/guides/recovery-rehearsal.md` procedure and
   `docs/templates/recovery-rehearsal-report.md` template. These files become
   available when #173 is integrated. Commit checksum-bound reports and logs in
   an evidence PR. By default, the other maintainer must approve its final head
   before merge. Use a [one-off waiver](#one-off-review-waiver) only when that
   maintainer is unavailable.
   The candidate SHA remains the original source commit, not the evidence commit.
3. After the evidence PR is merged and the review requirement is met, an
   authorized maintainer may push the matching
   annotated `v<version>` tag. The tag invokes publication, so do not push it as
   a validation experiment. The promotion job must run
   `python3 kyorux/dev/release-version.py --check` on that tagged source tree.
4. Require lint, selected specs plus full integration, matching reviewed recovery
   evidence, and smoke, Go/decK E2E and Trivy on the exact platform images. The
   release job copies the reviewed OCI index bytes to the full version tag
   without rebuilding. A new image digest requires matching new evidence.
5. Retain the tag run URL, candidate SHA, package checksums, OCI index/platform
   digests, SBOM and reviewed recovery reports/logs in the private release record
   before Actions retention expires. Verify the published digest equals the
   reviewed index. Keep package visibility private and public signing disabled.

When resolving `image.yml` between #161 and #173, preserve `kyorux-oss` package
and artifact names in every build path, the committed Kyorux version in image
metadata, and the version equality check in the release promotion job. Tags
must not fall back to the old rebuild-and-push path. #173 publishes only the full
version tag, without `latest` or partial-version aliases.

Prepare and rehearse the private candidate with the committed `1.0.2`
metadata. The release owner must verify evidence for the exact commit and
artifacts selected for publication under `v1.0.2`.

### Public image signing

After publishing the reviewed image to the public package, run
`sign-release.yml` in the public gateway repository from `main` with the full
version (for example `1.0.2`) and the published index digest. The workflow
checks the version tag against the supplied digest before signing.
Verify a public release image with the exact signing workflow identity.

```bash
cosign verify ghcr.io/kyoruxhq/kyorux-gateway:1.0.2 \
  --certificate-identity 'https://github.com/kyoruxhq/kyorux-gateway/.github/workflows/sign-release.yml@refs/heads/main' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

### One-off review waiver

Use a waiver for a single release only when the second maintainer is unavailable.
Before merging the evidence PR, record `review_waiver` in the candidate manifest
with the merging repository admin's exact GitHub login (`approved_by`), a
non-empty `reason` explaining the exception, and a `date` in `YYYY-MM-DD` form.
That admin must merge the evidence PR into `main`. The gate verifies their
current GitHub repository permission at validation and again before promotion.
Requested changes from a maintainer still block the release, and all evidence,
digest, SHA and release checks still apply.

The promotion job warns in its log and job summary. The waiver remains in the
merged manifest, and the `release-check-logs` artifact includes its date, reason
and approver in `release-review-waiver.json`, linked to the tag, candidate and
evidence PR. Keep that file with the private release record before Actions
retention expires.

## Publish the Helm chart

After the reviewed release image is publicly pullable, export the reviewed
source to the public gateway repository. The public release tag matching
`KYORUX_VERSION` triggers `publish-chart.yml`. The workflow also supports
manual dispatch on that same tag, provided the tagged source includes the
workflow.

```bash
gh workflow run publish-chart.yml -R kyoruxhq/kyorux-gateway --ref v1.0.2
```

The job validates the locked dependencies and confirms that the gateway image
for the chart's `appVersion` is publicly pullable before publishing or signing
the chart. It pushes a new version to `ghcr.io/kyoruxhq/charts/kyorux` and pulls
it back to verify the digest and package bytes before signing the OCI manifest
with keyless cosign. A rerun with matching chart contents uses the published
digest. If the contents differ, prepare a new release version. A failed
registry lookup blocks publication unless the registry confirms that the chart
version is absent.

Publication and signing run only in the public gateway repository. Confirm
that its workflow token has write access to the chart package and that package
visibility is approved for the release. Keep this workflow as the sole writer
for chart release tags. Retain the chart digest from the job summary with the
release evidence. See the [chart guide](../../charts/kyorux/README.md) for
installation and signature verification.

## Inherited release tooling

`scripts/make-release` and `scripts/release-kong.sh` are inherited Kong
release tools and are unsupported for Kyorux releases. This guide uses the
existing Bazel/nFPM build and GitHub image workflow. AWS Marketplace packaging
and distribution are tracked in #51.

## Cache scope and remaining limits

Bazel has several kinds of state. The generated `kong_bindings` repository
contains values loaded from `.requirements`; the existing upstream TODO warns
that some generated values/patch inputs may survive ordinary cleaning. This is
a stale-state risk, not evidence that a package in this PR has already failed.
The development builder refreshes bindings and still verifies the actual `.deb`.
The explicit candidate path avoids a previously used Bazel tree altogether.

A fresh candidate tree may reuse results it just produced within the same build
or retry, but cannot inherit a previous candidate/development action cache.
Home/system Bazel rc files are ignored and external repository/disk/remote
caches are disabled for candidate construction. CI setup images and cached
spec runs are not the release artifact; these changes do not rebuild every
CI helper or disable all caches in all workflows. This is not a claim of fully
hermetic external inputs; #81 remains relevant. Once rehearsed, the immutable
candidate is promoted without any Bazel/Docker rebuild in #173.
