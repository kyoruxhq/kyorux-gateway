# Reproduce release checks locally

Use a checkout at the commit to validate. The runner copies the tracked files
from `HEAD` into a temporary directory under your home. The developer
checkout is untouched, and Bazel writes its cache to a Docker volume. Run
one suite at a time.

## Run lint

Install Luacheck using [the development guide](README.md#lint) and run
`make lint` from the release candidate checkout. Record the commit SHA
and Luacheck version from its output. Release tags rerun the same job for
the tagged commit. The image workflow requires both lint and specs to pass
before it can publish the tagged image.

## Check Docker

The host needs Bash, Git, tar, Docker and Python 3 for TAP validation. Docker
needs access to the image registries and test dependency mirrors.

On Apple Silicon with the existing `kyorux` Colima profile, verify the VM
and that the corresponding context can reach the Docker server.

```bash
colima status --profile kyorux
docker --context colima-kyorux version --format '{{.Server.Version}} {{.Server.Os}}/{{.Server.Arch}}'
docker --context colima-kyorux info --format '{{.NCPU}} CPUs, {{.MemTotal}} bytes of memory'
export DOCKER_CONTEXT=colima-kyorux
```

If the profile is stopped, start it with `colima start --profile kyorux`
and repeat the checks. Use the Docker-shared home filesystem and a profile
with at least 10 GiB for the CI selection's large JSON test.

On Linux or WSL2, run `docker version` and `docker info` in the active
context and confirm that both reach the server. In WSL2, keep the checkout
and reports on the Linux filesystem under your home.

## Run the spec suites

Prepare `kyorux-builder:bookworm` as described in
[the development guide](README.md#1-builder-image-and-bazel-cache). The
runner builds the Bazel test environment in that builder and starts the
same disposable Docker services as CI.

```bash
BAZEL_JOBS=4 kyorux/dev/release-checks.sh specs
```

The command runs `ci-specs.txt` with one Busted process per entry, using
`known-failures.txt` and `check-specs.py`. It then restarts the services,
adds the PostgreSQL TLS fixture, and runs the two suites over
`spec/02-integration` (`.ci/test_suites.json`): `integration` with
PostgreSQL and `dbless` with `KONG_TEST_DATABASE=off`, each with its
excluded tags. Each spec file runs in its own Busted process, stopped after
`SPEC_TIMEOUT` seconds (default 1200, set it in the environment to change
it), with the same empty exception list as
a release tag. [integration-specs.py](integration-specs.py) lists the files;
[integration-exclusions.txt](integration-exclusions.txt) names the ones
skipped and why (WasmX is not built, no Go or Python plugin toolchains). An
incomplete TAP report, an unexpected failure, a non-zero Busted exit or a
run with no test at all fails the run. A report where the suite's tags
exclude every test (`1..0`) counts as complete. Full
integration takes about two hours on 4 CPUs. Use `ci` or `integration` to run either suite independently, and
`pg-tls` to reproduce the focused PostgreSQL TLS check from PR CI.

Each run prints its report directory and keeps `sha.txt`, `environment.txt`,
the suite list, the exception policy, TAP files, counts and diagnostic
logs. Cleanup removes the disposable source and spec services on exit and
checks that no containers from the run remain. The reports and named Bazel
cache are retained. The default cache is `kyorux-bazel-cache`. Set
`KYORUX_BAZEL_VOLUME` when you need a separate local cache.

Apple Silicon runs the specs in native arm64 Docker containers. Use a native
amd64 Docker host for architecture parity with a GitHub-hosted spec run.
For a self-hosted run, compare its recorded builder platform with your own.
Use the same exception policy on each architecture and retain the TAP names
and environment details when investigating differences.

## Check a release image locally

Load the image built from the commit under test, then run:

```bash
kyorux/dev/release-checks.sh image kyorux:release-check
```

The runner records the image ID, platform and revision label. It tests
that local image ID with the smoke check, Go plugin E2E, both decK modes,
and the same [Trivy command](../test/scan-image.sh) as the image workflow.
The report directory contains a log for each check.

Build the package and image separately when validating artifact creation.
Use [the native image build](README.md#2-local-image) from a disposable
checkout for a local build, or download a tag's `kyorux-oss-deb-amd64` artifact
to rebuild the amd64 image. For the artifact route, verify the run SHA
matches your checkout first.

```bash
run_id=YOUR_IMAGE_WORKFLOW_RUN_ID
gh run view "$run_id" --json headSha --jq .headSha
git rev-parse HEAD
ctx=$(mktemp -d "$HOME/kyorux-release-deb.XXXXXX")
gh run download "$run_id" --name kyorux-oss-deb-amd64 --dir "$ctx"
python3 kyorux/dev/release-version.py --check-deb "$ctx/kyorux-oss.deb"
cp build/dockerfiles/entrypoint.sh "$ctx/kong-entrypoint.sh"
docker buildx build --platform linux/amd64 --load \
  --build-arg VERSION="$(python3 kyorux/dev/release-version.py --image-version)" \
  -f kyorux/docker/Dockerfile --build-arg REVISION="$(git rev-parse HEAD)" \
  -t kyorux:release-check "$ctx"
```

Testing an amd64 image on Apple Silicon requires Docker emulation and an
amd64 Go plugin binary. Set `DOCKER_DEFAULT_PLATFORM=linux/amd64` for the
image check if the helper containers also need to run under emulation. A
native amd64 machine gives release-platform parity.
The test command itself only builds test dependencies, starts fixtures, and
checks a local image. Package and image builds, registry login, publishing
and signing are separate workflow operations.

## Compare with Actions

Download the `specs-reports` artifact for the same source commit. A PR
checkout can be a merge commit, so compare the SHA recorded in the artifact
with the local SHA before comparing suites.

```bash
local_reports="$HOME/kyorux-release-logs.YOUR_RUN"
ci_reports=$(mktemp -d "$HOME/kyorux-ci-specs.XXXXXX")
gh run download YOUR_SPECS_RUN_ID --name specs-reports --dir "$ci_reports"
diff -u "$ci_reports/sha.txt" "$local_reports/sha.txt"
diff -u "$ci_reports/specs.txt" "$local_reports/specs.txt"
diff -u "$ci_reports/known-failures.txt" "$local_reports/known-failures.txt"
diff -u "$ci_reports/ci-summary.log" "$local_reports/ci-summary.log"
diff -u "$ci_reports/environment.txt" "$local_reports/environment.txt"
```

Use the same `ci-NN.tap` file on each side to inspect differing cases.
For a release run, also compare `integration-summary.log`,
`dbless-summary.log` and the `integration-files.txt` and `dbless-files.txt`
lists. The
GitHub job log records the output of each image check and the published
image digest when a release is pushed.
