# Kyorux OSS release identity

Tracked in #120 under #117. The first public version is `1.0.0`.

## Goal

Identify the open-source distribution as Kyorux OSS in native packages,
CI artifacts and release instructions. Reuse the existing Bazel/nFPM build,
image checks, changelog and tag workflow.

## Package and compatibility contract

- The native package is named `kyorux-oss` and the product is Kyorux OSS.
- The Debian CI artifact is `kyorux-oss-deb-amd64`.
- The runtime image remains in the existing private Kyorux image repository.
  Its OCI title identifies Kyorux OSS.
- The upstream Kong version remains available as the compatibility baseline.
  Kyorux release metadata must distinguish its own revision from that baseline.
- Commands, Lua modules, PDK identifiers, configuration keys, filesystem paths,
  service names and protocol headers retain their compatible identifiers.
- The package declares conflicts for Kong packages whose installed files
  overlap. Package replacement must retain configuration and follow the
  documented backup and migration procedure.
- A future commercial edition requires its own reviewed packaging and
  compatibility design.

## Release preparation

Kyorux uses its own three-number version, independent of Kong.
`KYORUX_VERSION` in `.requirements` is the source for package and image
metadata. Git tags use `v<version>`. The first public version is `1.0.0`
with tag `v1.0.0`. Build the private candidate with the same version metadata. The compatibility matrix
records the corresponding upstream baseline. A tag must match
the version committed in its source tree before publication can proceed.

The guide must provide local validation without a tag push, registry
publication or signing. Release checks include the existing lint, spec and
image matrix, with recovery evidence tracked in #127.

Legacy Kong release scripts will be marked as inherited and unsupported for
Kyorux. Apache licensing, NOTICE and upstream changelog attribution are retained.

## Validation

Check package metadata and output filenames through the existing build entry
points. Verify tag/version agreement, prerelease handling, local image
metadata, and artifact download names. Record the precise build and test
evidence in the issue-linked PR.

## Integration with recovery evidence (#127 / #173)

Candidate construction retains the version/package contract above. Release tags
promote the existing reviewed OCI index instead of rebuilding. Keep the version
checker in the promotion job and retain exact package and image identities in
the recovery evidence. Both version equality and reviewed recovery evidence must
pass before first publication. The release guide describes the combined flow;
#173 owns its evidence validator and promotion implementation.

## Development identity and cache boundaries

Normal branch, PR, schedule and manual builds identify the OCI image as
`<source-version>-dev+<short SHA>`. An exact matching version tag, or an explicit
manual candidate-preparation request, uses the source version. Candidate
preparation is not release approval. It must happen before the reviewed digest
is selected for rehearsal/promotion; promotion never rebuilds that digest.

Package construction must inspect the actual Debian Version and compare it
with the source version converted to Debian prerelease notation (`-` to `~`).
Do this before copying/using the package for image construction. A stale or
mismatched package fails regardless of image labels or Bazel success.

Candidate/tag package builds use a fresh Bazel output tree, ignore home/system
rc files and disable repository, disk and remote cache reuse. The ordinary
development path may keep its download cache, explicitly resynchronizes binding
repositories, and still checks package metadata. A clean build is not a claim
that every external dependency is hermetic; #81 tracks remaining inputs.
Candidate image assembly disables Docker layer reuse. CI setup images and the
specs workflow are separate from the artifact-construction cache policy.
