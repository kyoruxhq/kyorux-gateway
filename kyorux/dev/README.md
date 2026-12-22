# Local development and tests

Everything runs in Docker; on macOS (Apple Silicon) it works under colima or
Docker Desktop. Mounts must live under `$HOME` (colima does not share `/tmp`).

## 1. Builder image and Bazel cache

```bash
docker build -f kyorux/dev/Dockerfile.builder -t kyorux-builder:bookworm .
docker volume create kyorux-bazel-cache
```

The builder and CI install Bazelisk with pinned SHA-256 checksums for the
amd64 and arm64 assets. When selecting a different `BAZELISK_VERSION` build
argument, also supply `BAZELISK_SHA256` for the target architecture.

## 2. Local image

```bash
kyorux/dev/build-image.sh kyorux:local
```

### Package identity and explicit candidate construction

Package construction uses `build-deb.sh` to refresh Bazel bindings and verify
`dpkg-deb -f <package> Version` against the committed source version. A mismatch
fails before using the package for an image. Ordinary images identify themselves
as `<source-version>-dev+<short SHA>`, including main/PR/scheduled builds.

For an explicitly requested candidate, use `KYORUX_CANDIDATE=true` with
`build-image.sh`, or manual image-workflow dispatch with `candidate=true`.
This selects a fresh Bazel tree with repository/disk/remote cache reuse disabled,
does not mount the warm Bazel volume, and disables runtime-image layer reuse.
The actual package check remains mandatory. See [release preparation](../../docs/guides/release.md).
This prepares an artifact for future review; it does not approve or publish a
release. Package naming/version proposals are still awaiting agreement in #120.

### Image smoke and end-to-end checks

Run these commands from the repository root using the local image built
above. Each script starts its own disposable containers. Run the commands
one at a time.

| Check | Owner | What it covers | Prerequisites |
| --- | --- | --- | --- |
| [Smoke](../test/smoke.sh) | Gateway image maintainers | DB-less startup, a proxy response, Admin API loopback isolation, plugin loading and the live OpenAPI path contract | Bash, Docker, a local Kyorux image, curl and Python helper images, and access to PyPI for PyYAML |
| [Go plugin E2E](../test/go-plugin-e2e.sh) | Gateway maintainers responsible for pluginserver | Build and load a Go plugin, check the Admin API root and decK ping, and proxy traffic through the plugin | Bash, Docker, a local Kyorux image, Go, decK and curl helper images, and access to the Go module proxy for an uncached build |
| [decK E2E](../test/deck-e2e.sh) | Gateway maintainers responsible for Admin API auth and credential encryption | PostgreSQL-backed sync and diff with a read-write token, key-auth and storage checks, read-only dump redaction, and HTTP 403 for a read-only sync that would create a service. Encrypt mode also requires an empty diff after sync | Bash, Docker, `sha256sum`, a local Kyorux image, and PostgreSQL, decK and curl helper images |

```bash
kyorux/test/smoke.sh kyorux:local
kyorux/test/go-plugin-e2e.sh kyorux:local
kyorux/test/deck-e2e.sh kyorux:local encrypt
kyorux/test/deck-e2e.sh kyorux:local hash
```

Docker pulls helper images as needed. Run from a Docker-shared directory
under your home on Apple Silicon with Colima or Docker Desktop, and from
the Linux filesystem on Linux/WSL2. The Go plugin is built for the gateway
image's architecture, including when running the release's amd64 image on
an arm64 host with Docker emulation. Both E2E scripts accept `DECK_IMAGE`
to select another decK image for compatibility testing. The Go check also
accepts `GO_IMAGE`.

[image.yml](../../.github/workflows/image.yml) runs smoke first and the two
E2E checks next, using the image built in that job. This applies to eligible
PRs on either runner, eligible pushes to `main`, and each release tag
`v*`. Scheduled and manual image builds use the same checks. The checks
are kept on PRs because the fixtures are small and catch regressions in
supported client workflows before merge. Main and release builds rerun
them against their own built image before GHCR login. The image job retains
the Go and decK logs in the `image-e2e-logs` artifact.

## 3. Kong's test suite (Kong-CI-like services)

```bash
kyorux/dev/services.sh up
mkdir -p ~/kyorux-logs
printf '%s\n' spec/01-unit/32-kyorux spec/02-integration/04-admin_api/30-kyorux_admin_auth_spec.lua > ~/kyorux-logs/specs.txt
docker run --rm --network kyorux-test \
  --sysctl net.ipv6.conf.all.disable_ipv6=0 --sysctl net.ipv6.conf.lo.disable_ipv6=0 \
  -v "$PWD":/src -v kyorux-bazel-cache:/bazel -v ~/kyorux-logs:/logs \
  -v "$PWD/kyorux/dev/run-specs.sh":/run-specs.sh:ro \
  kyorux-builder:bookworm bash /run-specs.sh mytag specs.txt        # add a 3rd arg (e.g. 3) for repeated rounds
cat ~/kyorux-logs/mytag.tap | grep -E '^(not )?ok'
kyorux/dev/services.sh down
```

Compare a branch against its base by running the same spec list on both
checkouts and diffing the `not ok` lines: many Kong specs fail in any local
environment (public LDAP, `go`, timing), so only **new** failures matter.
Never run two suites at the same time (shared services and ports, CPU noise).

### Specs that use mock fixtures

Mock fixtures run inside the Busted suites that own the assertions. Use
the same services and `run-specs.sh` command as in section 3, with the
spec path as the target.

| Example | Owning suite and trigger |
| --- | --- |
| Fake cosocket in [PostgreSQL TLS unit tests](../../spec/01-unit/32-kyorux/03-pg_tls_spec.lua) | Unit specs in `ci-specs.txt` |
| Local upstream in [Kyorux plugin defaults](../../spec/02-integration/05-proxy/91-kyorux_plugin_defaults_spec.lua) | Selected integration spec in `ci-specs.txt` and full integration on release tags |
| HTTP mock for [key-auth access](../../spec/03-plugins/09-key-auth/02-access_spec.lua) | Selected plugin group in `ci-specs.txt` |
| [HTTP mock helper tests](../../spec/02-integration/01-helpers/03-http_mock_spec.lua) | Full integration on release tags and available as a focused local run |

The full integration suites take about two hours and start services for a
wider range of cases, including environment-sensitive upstream fixtures.
They run on release tags and by hand (`specs` workflow, `full_integration`);
use a focused local path when working on individual fixtures. Regular PR coverage comes from the selected suite and the image
checks above.

## Lint

Run `make lint` from the checkout with Git, Bash, Make and Luacheck 1.2.0
on your path. On macOS (including Apple Silicon):

```bash
brew install luacheck
make lint
```

On Ubuntu 24.04, including WSL2, use the same Luacheck release as CI:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends build-essential git lua5.4 liblua5.4-dev luarocks
luarocks --lua-version=5.4 --local install luacheck 1.2.0-1
export PATH="$HOME/.luarocks/bin:$PATH"
make lint
```

Lint checks tracked and unignored Lua sources in the working tree and
rejects focused specs (`#only`, `#o` and `--- ONLY`). It prints `HEAD` and the
Luacheck version. The command needs no Docker, Bazel or WASM build.
[The lint workflow](../../.github/workflows/lint.yml) runs it on PRs and pushes to `main` that touch Lua sources, focused-test
inputs, lint configuration or tooling, in a disposable Ubuntu container. It follows the
`KYORUX_SELF_HOSTED` setting to select the runner. Add its `Lint` check to
the required status checks when main branch protection is configured.

## CI input filters

PR checks use the native workflow path filters. Specs and image checks run
by default, with explicit exclusions for known unrelated inputs. New directories
and unclassified helpers activate both checks. Lint selects Lua and focus-check
inputs across the checkout. A change to ordinary Markdown
documentation skips lint, gateway specs and image builds. Other checks may
still apply to documentation used as input, such as OpenAPI provenance.

| Changed input | Checks |
| --- | --- |
| Gateway Lua code | Lint, current spec selection and image checks |
| Specs or their fixtures | Lint/focus checks and current spec selection |
| Shared build inputs, dependencies or Makefile | Specs and image checks; Makefile also triggers lint |
| Spec services, runner, TAP policy or suite list | Current spec selection |
| Image Dockerfile, build script, smoke or E2E fixtures/action | Image checks |
| Published API YAML, overlay or live endpoint checker | API spec checks and image smoke |
| Lint tooling or configuration | Lint |
| Another workflow, Helm values or benchmark shell script | Their owning validation; gateway specs/image are skipped |

Release tags, scheduled image rebuilds, manual runs and reusable workflow
calls keep their existing coverage. Path filtering selects workflows; the
specs that an eligible workflow runs are unchanged. CI tiers are discussed
separately in #163.

Review exclusions when moving helpers or adding dependencies to an excluded
subsystem. Add an exclusion only after checking that the input is unrelated.
The lightweight `CI path filters` workflow tests the dependency matrix on
workflow/filter-test changes. It covers ordinary docs, mixed changes,
shared inputs, unknown directories, the image E2E action and OpenAPI smoke inputs.

GitHub limits path-filter diffs to 300 files. For large PRs, inspect the
reported checks and dispatch the affected workflows explicitly against the
PR branch if a required validation was skipped. See
[GitHub's path-filter rules](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#git-diff-comparisons).

## 4. Specs in CI

`.github/workflows/specs.yml` runs the specs listed in `kyorux/dev/ci-specs.txt`
on eligible pull requests, on manual specs runs and when called by the tag
image workflow, with this same harness and `SPLIT=1`
(one busted process per listed path, reports in `/logs/<tag>-NN.tap`; unit
specs patch globals such as the DNS resolver and break later specs in the same
process). `kyorux/dev/check-specs.py` compares the reports with
`kyorux/dev/known-failures.txt`: the job fails on a new failure, on a listed
failure that starts passing, or on an incomplete report. Lines starting with
`? ` are tolerated (environment-dependent, e.g. real DNS).

Reproduce the CI run locally:

```bash
cp kyorux/dev/ci-specs.txt ~/kyorux-logs/ci-specs.txt
docker run --rm --network kyorux-test -e SPLIT=1 \
  --sysctl net.ipv6.conf.all.disable_ipv6=0 --sysctl net.ipv6.conf.lo.disable_ipv6=0 \
  -v "$PWD":/src -v kyorux-bazel-cache:/bazel -v ~/kyorux-logs:/logs \
  -v "$PWD/kyorux/dev/run-specs.sh":/run-specs.sh:ro \
  kyorux-builder:bookworm bash /run-specs.sh ci ci-specs.txt
python3 kyorux/dev/check-specs.py kyorux/dev/known-failures.txt ~/kyorux-logs/ci-*.tap
```

### Reviewing known failures

When CI changes or a release tag is prepared, compare the TAP reports and
the observed expected, tolerated and unexpected counts for that commit.
Fix the test, its fixture, its environment or the product when the cause is
known. A failure in supported gateway behavior blocks release until fixed.

Any PR adding an exception (including an optional DNS case) must explain the
cause, how to reproduce it and the impact, and link an owner or tracking
issue in the comment above the entries in `known-failures.txt`. Include the
affected TAP descriptions and run URL in the PR for the other maintainer to
review before merge. Remove each exception in the PR that makes it pass.

### Live PostgreSQL TLS

PR and manual specs runs also exercise PostgreSQL 16 through a TCP proxy that
routes PostgreSQL TLS connections by SNI. PostgreSQL verifies the client
certificates. The spec covers the nginx cosocket, the read-only connection's
own settings, and LuaSocket during real nginx initialization. It also runs
`kong migrations bootstrap`, which uses the nginx cosocket in resty-cli.

Run the focused suite from the checkout on macOS (Apple Silicon) or Linux/WSL2
after preparing the builder and Bazel cache in section 1. The fixture creates
fresh certificates and an isolated database inside Docker. Run one suite at
a time.

```bash
(
  set -eu
  export KYORUX_TEST_NET=kyorux-pg-tls-test KYORUX_SVC_PREFIX=pg-tls-
  logs=$(mktemp -d "$HOME/kyorux-pg-tls-logs.XXXXXX")
  echo "Reports: $logs"
  trap 'kyorux/dev/pg-tls-services.sh down; kyorux/dev/services.sh down' EXIT
  kyorux/dev/services.sh up
  kyorux/dev/pg-tls-services.sh up
  docker run --rm --network "$KYORUX_TEST_NET" \
    --sysctl net.ipv6.conf.all.disable_ipv6=0 --sysctl net.ipv6.conf.lo.disable_ipv6=0 \
    -v "$PWD":/src -v kyorux-bazel-cache:/bazel -v "$logs":/logs \
    -v "${KYORUX_SVC_PREFIX}kyorux-pg-tls-certs":/pg-tls:ro \
    -v "$PWD/kyorux/dev/run-specs.sh":/run-specs.sh:ro \
    kyorux-builder:bookworm bash /run-specs.sh pg-tls \
      spec/02-integration/03-db/10-kyorux_pg_tls_spec.lua
  python3 kyorux/dev/check-specs.py /dev/null "$logs/pg-tls.tap"
)
```

Actions stores the focused TAP report and fixture logs in `specs-reports`.
The release run includes these cases in the `integration-NN.tap` reports. The same strict
TAP check applies to both runs.

### kyorux-oidc with Keycloak

`spec/03-plugins/46-kyorux-oidc` is in the CI selection. Its unit and
mock-provider specs run on every eligible PR. `05-keycloak_spec.lua` needs a
real Keycloak and skips itself unless `KYORUX_TEST_KEYCLOAK_URL` is set:
release tags start Keycloak (`services.sh up --with-oidc`) for the CI
selection, and `run-specs.sh` forwards it to `http://localhost:18080` inside
the builder and sets the variable. Keycloak 26 is pinned by digest and the
realm comes from `spec/fixtures/kyorux-oidc/realm.json`. Keycloak needs about
1 GB of memory and 30-60 s to start.

On demand, on an AWS Spot CI runner, for any branch:

```bash
gh workflow run specs.yml --ref <branch> -f with_oidc=true \
  -f spec_path=spec/03-plugins/46-kyorux-oidc
```

With `spec_path` (one or more space-separated paths), the run executes only those paths, skips the PostgreSQL TLS
step and requires every test to pass (the known-failures list covers the full
selection). Without it, the full CI selection runs.

Run it locally, one suite at a time:

```bash
(
  set -eu
  logs=$(mktemp -d "$HOME/kyorux-oidc-logs.XXXXXX")
  trap 'kyorux/dev/services.sh down' EXIT
  kyorux/dev/services.sh up --with-oidc
  docker run --rm --network "${KYORUX_TEST_NET:-kyorux-test}" \
    --sysctl net.ipv6.conf.all.disable_ipv6=0 --sysctl net.ipv6.conf.lo.disable_ipv6=0 \
    -v "$PWD":/src -v kyorux-bazel-cache:/bazel -v "$logs":/logs \
    -v "$PWD/kyorux/dev/run-specs.sh":/run-specs.sh:ro \
    kyorux-builder:bookworm bash /run-specs.sh oidc spec/03-plugins/46-kyorux-oidc
  grep -E '^(not )?ok' "$logs/oidc.tap"
)
```

## Release checklist for a private gateway image

For a `v*` tag, [image.yml](../../.github/workflows/image.yml) orchestrates
the checks below on the tagged commit. The checklist describes automatic
checks. The local commands are for reproducing results.

| Required before the GHCR push | Evidence in the tag run |
| --- | --- |
| Run [lint](#lint) | The lint job passes and logs the tagged SHA and Luacheck version |
| Select the reviewed immutable candidate | Existing private OCI index and amd64/arm64 digests match reviewed recovery evidence |
| Run the [CI selection](ci-specs.txt) (unit tests, Kyorux integration cases and selected auth plugins) | `specs-reports/ci-*.tap` matches [known-failures.txt](known-failures.txt) using [check-specs.py](check-specs.py) |
| Run the `integration` (PostgreSQL) and `dbless` suites over `spec/02-integration`, as in [.ci/test_suites.json](../../.ci/test_suites.json), with fresh services, including PostgreSQL TLS | The integration step logs the checked-out SHA. Every `specs-reports/integration-NN.tap` and `dbless-NN.tap` report is complete and passes (a non-zero Busted exit counts as a failure), minus the files in [integration-exclusions.txt](integration-exclusions.txt) |
| Test the exact candidate platform images | The release job passes [smoke.sh](../test/smoke.sh) and the Trivy check configured in the image workflow before registry login |
| Run the image E2E checks | The Go plugin check and both decK modes pass before registry login. See `image-e2e-logs` |

A failed, skipped or cancelled lint or specs job blocks the tag image job.
The release specs job has a six-hour timeout shared by setup and both suites.
Record the Actions run URL and tagged SHA when reviewing a release. After
publication the promotion step verifies the unchanged OCI index digest, which
the SBOM step uses. Release tags do not rebuild the image. Main/weekly builds
remain private development artifacts.

The first recovery rehearsal is a mandatory release blocker. The release job
requires [complete evidence](../../docs/guides/recovery-rehearsal.md)
for the exact candidate SHA and index/platform digests. Missing, failed, pending
or mismatched evidence blocks promotion. The other maintainer must approve the
final evidence PR head by default. See the
[one-off review waiver procedure](../../docs/guides/release.md#one-off-review-waiver).
See [the report template](../../docs/templates/recovery-rehearsal-report.md).

Eligible PRs run lint, the CI selection, the focused
PostgreSQL TLS spec and the image checks in section 2. Release tags also
run the full integration suites. Run them by hand before tagging: the
`specs` workflow with `full_integration` checked, or the local command
below. Track additional contract checks in #121
and AMI distribution in #51.

### Reproduce the release checks locally

See [the local release checks guide](release-checks.md) for Docker health
checks, the isolated runner, and how to compare its reports with GitHub.
The guide covers lint, the spec suites, and the smoke, E2E and Trivy
checks against a loaded image.

## Gotchas

- A spec run killed while luarocks installs leaves
  `bazel-bin/build/kong-dev/lockfile.lfs`; delete it before the next run.
- Never switch branches in a checkout while specs run from it (it is mounted
  as `/src`); use a `git worktree` for other work.
- Bazel caches `.requirements` and the OpenResty patch list in repository
  rules: after changing them, `bazel sync --only=kong_bindings --only=<repo>`
  and `bazel clean` (`run-specs.sh` resyncs `kong_bindings`).
- Bazel outputs are shared between checkouts mounted at the same path (`/src`):
  `build-image.sh` always runs `bazel clean` so it never packages a stale `.deb`.
- Apple Silicon VMs: Bazel's JVM needs `--host_jvm_args=-XX:UseSVE=0`; Wolfi's
  `apk` needs `OPENSSL_armcap=0` at build time. The scripts add the JVM flag
  only on aarch64 (x86 JVMs refuse to start with it).
- Low-RAM hosts (e.g. WSL2 with 8 GB): `BAZEL_JOBS=4 kyorux/dev/build-image.sh`.
- WSL2: clone into the Linux filesystem (`~/code`), not `/mnt/c` or `/mnt/e`:
  Bazel on NTFS is very slow and cannot set permissions.
- The default PostgreSQL service uses trust auth
  (`conf_loader_spec` unsets the password). The separate TLS fixture requires
  client certificates on TCP connections.
- Test builds compile nginx `--with-debug`: at `log_level=debug` it logs every
  request header. Release builds do not.
