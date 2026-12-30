<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/png/kyorux-logo-dark-1024.png">
    <img src="docs/brand/png/kyorux-logo-light-1024.png" alt="Kyorux API Gateway" width="620">
  </picture>
</p>

<p align="center">
  <strong>The API gateway that already speaks your Kong config.</strong>
</p>

<p align="center">
  <a href="https://kyorux.com/docs/kong-gateway-oss-alternative/#the-same-configuration-on-kong-and-kyorux">
    <img src="https://kyorux.com/media/kyorux-vs-kong.gif" width="800"
      alt="The same kong.yml on Kong OSS 3.9.5 and Kyorux: an API key in the URL gets 200 on Kong and 401 on Kyorux, a key in a header gets 200 on both, and only Kyorux keeps the key out of the backend request.">
  </a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/based%20on-Kong%20OSS%203.9.4-3f7d4e" alt="Based on Kong OSS 3.9.4">
  <img src="https://img.shields.io/badge/OpenSSL-3.5.10%20LTS-ff6b35" alt="OpenSSL 3.5.10 LTS">
  <img src="https://img.shields.io/badge/image-Wolfi%20%C2%B7%20non--root%20%C2%B7%20SBOM-0f867f" alt="Wolfi image, non-root, SBOM">
  <img src="https://img.shields.io/badge/license-Apache%202.0-e63946" alt="Apache 2.0">
</p>

<p align="center">
  <a href="https://kyorux.com/">Website</a> ·
  <a href="https://kyorux.com/docs/">Docs</a> ·
  <a href="#why-kyorux">Why Kyorux</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#differences-from-kong-oss-395">Differences</a> ·
  <a href="#credential-encryption-at-rest">Encryption</a> ·
  <a href="#performance">Performance</a> ·
  <a href="#building-from-source">Building</a> ·
  <a href="#contributing-to-kyorux">Contributing</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="#license">License</a>
</p>

---

## Which Kyorux do I need?

Both read your Kong Gateway OSS 3.x configuration and share one image name.
**The tag selects the engine.**

| | Kyorux 1.0 | Kyorux 2.0 beta |
| --- | --- | --- |
| Use it for | **Production** | Staging and tests |
| Engine | Lua on nginx, like Kong OSS | Rust on Pingora |
| Image | `ghcr.io/kyoruxhq/kyorux-gateway:1.0.4` | `ghcr.io/kyoruxhq/kyorux-gateway:2.0.0-beta.6` |
| Source | This repository | [kyoruxhq/kyorux](https://github.com/kyoruxhq/kyorux) |
| Your Lua plugins | Yes | Through a Lua sidecar, or ported |
| Custom nginx template | Yes | No |
| Memory with one worker | About 210 MiB | 30 to 46 MiB |

Not sure? Start with 1.0. See the [version guide](https://kyorux.com/docs/getting-started/#choose-a-version) and the comparison with Kong OSS.

## Why Kyorux

Kyorux is an API gateway that runs your Kong Gateway OSS 3.x configuration. It
keeps the Admin API, database schema and `decK` workflows you use today, and
adds updated dependencies and safer defaults.

- **Built-in OpenID Connect.** The `kyorux-oidc` plugin validates JWT access
  tokens for APIs and supports browser sign-in with Authorization Code and PKCE.
  A single-account PingOne smoke test verified browser sign-in, Redis session
  reuse and direct token refresh.
  See the [verified provider integrations](https://kyorux.com/docs/guides/oidc/#verified-provider-integrations)
  for the flows tested with each provider.
- **KyUI admin console.** [KyUI](https://github.com/kyoruxhq/kyorux-ui) runs as a
  separate deployment. See the [KyUI documentation](https://kyorux.com/docs/kyui/).
- **Security maintenance.** Security patches and backports from Kong `master`,
  daily CVE monitoring and a patching target of 72 h for critical CVEs.
- **Safer defaults.** Anonymous usage reporting and the Admin GUI listener are
  disabled by default. API key encryption is opt-in.
- **Supply chain you can verify.** Built from source in CI, minimal non-root
  Wolfi image, Trivy scan and SBOM on every published image.

Validate your routes and custom plugins in staging before migrating.

The name Kyorux comes from *kyōryū* (恐竜), Japanese for "dinosaur".

## Quick start

See [Getting started](https://kyorux.com/docs/getting-started/) for the full
guide. For an existing Kong OSS deployment, follow the
[migration and rollback guide](docs/guides/migrate-from-kong.md). For
questions or support, [contact us](https://kyorux.com/contact/).

DB-less, with a declarative configuration file:

```bash
cat > kong.yml <<'EOF'
_format_version: "3.0"
services:
  - name: httpbin
    url: https://httpbin.org
    routes:
      - name: httpbin
        paths: ["/httpbin"]
EOF

docker run -d --name kyorux \
  -e KONG_DATABASE=off \
  -e KONG_DECLARATIVE_CONFIG=/kong/kong.yml \
  -v "$PWD/kong.yml:/kong/kong.yml:ro" \
  -p 8000:8000 \
  ghcr.io/kyoruxhq/kyorux-gateway:1.0.4

curl -i http://localhost:8000/httpbin/get
```

With PostgreSQL, the usual Kong workflow applies (`kong migrations bootstrap`,
then `kong start`), and the Admin API can be managed with `decK` as usual.

On Kubernetes, install the Kyorux Helm chart or swap the gateway image in
Kong's official Helm chart: see
[docs/guides/kubernetes.md](docs/guides/kubernetes.md).

### Image provenance

Every image is built from source in CI, scanned with Trivy and shipped with an
SPDX SBOM. Release images are signed with keyless cosign from the public
repository and recorded in a public transparency log. Verify one with:

```bash
cosign verify ghcr.io/kyoruxhq/kyorux-gateway:1.0.4 \
  --certificate-identity 'https://github.com/kyoruxhq/kyorux-gateway/.github/workflows/sign-release.yml@refs/heads/main' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

## Differences from Kong OSS 3.9.5

| | Kong OSS 3.9.5 | Kyorux (3.9.4 base) |
|---|---|---|
| OpenID Connect | [Official plugin is Enterprise only](https://developer.konghq.com/plugins/openid-connect/) | **Built-in `kyorux-oidc`** for API token validation and browser sign-in with PKCE |
| Admin console | Kong Manager OSS | **KyUI**, deployed separately, with multiple gateway connections, roles, MFA, audit logs and traffic metrics |
| OpenSSL | 3.2.3 (unsupported branch) | **3.5.10 (3.5 LTS)** |
| OpenResty / nginx | 1.25.3.2 / 1.25.3 with [two nginx security fixes in 3.9.5](https://github.com/Kong/kong/releases/tag/3.9.5) | 1.31.8.1 / 1.31.8 with both fixes and additional nginx patches |
| Fixes from Kong `master` | None | **34 backported** (7 security) |
| libexpat / PCRE2 | 2.6.4 / 10.44 | 2.11.0 / 10.49 |
| API keys in the database | Plaintext | **Optionally encrypted** (AES-256-SIV) |
| Admin API authentication | None | **Tokens with roles + audit log** (opt-in) |
| Read-only Admin API tokens | Not available | **Secrets redacted** (credentials, keys, secret settings) |
| TLS to PostgreSQL | No SNI; client certificates only in Kong Enterprise | **SNI + client certificates** (mutual TLS) |
| Plugin defaults (`jwt` expiry, keys in URLs, `hide_credentials`, `hmac-auth`) | Permissive | **Hardened**; one setting restores Kong's |
| Request body size | Unlimited | **100 MB** (configurable) |
| Worker events lost on large syncs | Stale routes and credentials until restart | **Detected and resynced** on every node |
| Telemetry (`anonymous_reports`) | On | **Off** |
| Admin GUI listener | On | **Off** |
| Built-in server, latency and request ID headers | On | On (same defaults) |
| Container image | Ubuntu | **Wolfi, non-root, SBOM** |
| Wasm (WasmX) | Experimental, Wasmtime 26 (critical CVE) | Not included |

The defaults that differ can be set back in `kong.conf` or with environment
variables (for example `KONG_NGINX_HTTP_CLIENT_MAX_BODY_SIZE=0`). Every change
is listed in [CHANGELOG-KYORUX.md](CHANGELOG-KYORUX.md).

## Credential encryption at rest

Off by default. When enabled, `key-auth` keys are no longer stored in plaintext:

```bash
KONG_KYORUX_CREDENTIAL_ENCRYPTION=on
KONG_KYORUX_CREDENTIAL_ENCRYPTION_KEY=$(openssl rand -base64 32)   # keep it in a secrets manager
```

| Mode | Stored as | Key readable via Admin API | `decK` compatible |
|---|---|---|---|
| `encrypt` (default) | Deterministic AES-256-SIV | Yes | **Yes** |
| `hash` | HMAC-SHA256 blind index | No | No |

Existing plaintext keys keep working while `kyorux_credential_encryption_legacy_lookup`
is `on`. Losing the master key invalidates every protected key, so back it up.
Support for other credential plugins and AWS KMS is on the roadmap.

## Admin API authentication

For a new installation, generate a token before starting the gateway:

```bash
kong kyorux admin-token --name platform-admin --role rw
```

Store the generated token in your secrets manager for the Admin API client.
Save the separate `name:role:sha256` config line in a file mounted read-only
at `/run/secrets/kyorux-admin-tokens` and readable by the gateway process.
Set these environment variables on the gateway:

```bash
export KONG_ADMIN_LISTEN=127.0.0.1:8001
export KONG_KYORUX_ADMIN_AUTH=on
export KONG_KYORUX_ADMIN_EXPOSURE=error
export KONG_KYORUX_ADMIN_AUTH_TOKENS_FILE=/run/secrets/kyorux-admin-tokens
```

This example serves the Admin API on loopback. The exposure setting refuses
startup if the listener is later configured outside loopback with authentication
disabled. For an existing Kong deployment, use the
[migration procedure](docs/guides/migrate-from-kong.md#4-protect-the-admin-api)
to configure clients before enabling authentication.

Clients send `Kong-Admin-Token: <token>` (KIC `CONTROLLER_KONG_ADMIN_TOKEN`,
decK `--headers`) or `Authorization: Bearer <token>`. Every change is written to
a JSON audit log. See [shipping the audit log](docs/guides/admin-audit-log.md)
and the [Admin API reference](https://kyorux.com/api/) for endpoint details.

## Performance

Measured on AWS Graviton4 (`m8g`, see the method below), Kyorux performs like
Kong OSS 3.9 in these scenarios, within run-to-run noise. The results apply to
the tested builds and scenarios:

| Scenario | Kong OSS 3.9 | Kyorux | Kyorux + encryption |
|---|---|---|---|
| Proxy, no plugins | 42,159 ± 1,227 | 43,811 ± 1,530 | 43,124 ± 728 |
| `key-auth`, 200 keys | 29,108 ± 1,895 | 29,257 ± 984 | 29,669 ± 1,241 |
| `key-auth`, 20,000 keys, cold cache² | 24,548 ± 807 | 24,756 ± 1,059 | 23,462 ± 503 |
| Production-like plugin chain³ | 3,903 ± 49 | 4,038 ± 40 | 3,914 ± 74 |

² The gateway is restarted before each pass, so the 60 s average includes
filling the credential cache from PostgreSQL; the cache fills within the first
second, so the figure is close to the warm one.

³ `key-auth`, `acl`, `cors`, `correlation-id`, request/response transformers,
`file-log`, `http-log` and Redis-backed rate limiting.

Credential encryption costs about 5 % with the cold 20,000-key cache (23,462
vs 24,756) and nothing measurable in the other scenarios.

**Method.** AWS EC2 `m8g.xlarge` (gateway host) and `m8g.2xlarge` (load
generator), AWS Graviton4 (arm64), eu-west-1, same availability zone, Ubuntu
24.04 with Docker from the distribution, measured on 2026-11-29. The gateway
host runs one gateway at a time pinned to one dedicated core with one nginx
worker; PostgreSQL 16 and Redis 7 share another core. The load host runs
`wrk` (4 threads, 64 connections, 60 s per pass, three rounds in rotating
order after a 15 s warm-up) and an nginx mock upstream on separate cores.
Contenders: Kong OSS 3.9 (the official image of the latest 3.9 release at the
time, pinned by digest) and Kyorux built natively on arm64 from the same source tree, all with
`headers = off` and the same settings. A pass counts only if every response is
2xx and the gateway core is above 90 % busy; no pass was invalid. A 1 MB POST
scenario was dropped: at about 450 requests per second it hits the network
allowance of the instance, so it measures the instance, not the gateway.

Results depend on the machine. Rehearse your own workload on your target
hardware before drawing conclusions.

## Not supported

- **Wasm / proxy-wasm filters (WasmX).** Kyorux is built without WasmX; with
  `wasm = on` it refuses to start with an explicit message.
- **Kong Manager.** The gateway image omits Kong Manager. KyUI is the separately deployed Kyorux admin console.

## Building from source

Kyorux is built with Bazel in a Debian 12 container, as in CI:

```bash
bazel build --config release //build:kong
bazel build --config release :kong_deb
mkdir -p ctx
cp -L bazel-bin/pkg/kyorux-oss.*.deb ctx/kyorux-oss.deb
python3 kyorux/dev/release-version.py --check-deb ctx/kyorux-oss.deb
cp build/dockerfiles/entrypoint.sh ctx/kong-entrypoint.sh
docker build -f kyorux/docker/Dockerfile \
  --build-arg VERSION="$(python3 kyorux/dev/release-version.py --image-version)" \
  --build-arg REVISION="$(git rev-parse HEAD)" -t kyorux:local ctx
make kyorux-smoke IMAGE=kyorux:local
```

> **Note:** Bazel keeps build outputs per workspace path. If you build several
> checkouts mounted at the same path (for example `/src` in a container), run
> `bazel clean` first or you may package the previous checkout's `.deb`.

On Apple Silicon (M4) under a VM, add `--build-arg OPENSSL_armcap=0` to the
`docker build`; it only affects the build-time package manager, not the runtime.

Wasm and Kong Manager are disabled by default in `BUILD.bazel`, so no extra flags
are needed. See [build/README.md](build/README.md) and [DEVELOPER.md](DEVELOPER.md)
(Kong documentation).

> **Note:** the build caches `.requirements` and the OpenResty patch list. After
> changing versions or patches, run `bazel sync --only=kong_bindings` (and the
> affected repository) and `bazel clean`.

See the [version compatibility matrix](docs/compatibility.md#release-version-matrix)
for the Kyorux package version and its Kong baseline.

## Contributing to Kyorux

- **Maintain documentation.** Follow the [documentation scope guide](docs/maintenance/documentation.md)
  for customer guides, compatibility notes, design specs and release evidence.
- **Repeat the gateway benchmark.** The [AWS harness](kyorux/perf/aws) and
  [single-machine harness](kyorux/perf) contain the scripts and procedures.
- **Report a bug or propose a change.** Use this repository's issue
  tracker for Kyorux features and bugs. For a bug, include the Kyorux version or
  image digest, steps to reproduce it, and the expected and actual behavior.
  Remove secrets and identifying data from examples and logs.
- **Route upstream issues to Kong.** For a bug that reproduces on unmodified
  Kong Gateway, use the [Kong issue tracker](https://github.com/Kong/kong/issues)
  with a reproduction based on Kong alone. Track any Kyorux backport here
  and follow [the upstream workflow](#following-kong-upstream).
- **Report suspected vulnerabilities privately.** Follow the
  [security policy](SECURITY.md#reporting-a-vulnerability), including for
  vulnerabilities in inherited code.
- **Submit a pull request.** Follow the [branch](CONTRIBUTING.md#git-branches)
  and [commit](CONTRIBUTING.md#commit-message-format) conventions. Use the
  [PR template](.github/pull_request_template.md) to record the reason for the
  change, compatibility and plugin impact, and what you verified. For code
  changes, run `make lint` and the relevant checks from the
  [local development guide](kyorux/dev/README.md). Check that the applicable CI
  jobs pass before merge.

## Following Kong upstream

Upstream fixes are brought in from Kong's repository with
`git cherry-pick -x` (the original commit is recorded in each message):

```bash
git remote add upstream https://github.com/Kong/kong.git
git fetch upstream release/3.9.x master
git cherry-pick -x <commit>
```

## Roadmap

- Admin API RBAC per entity, SSO
- Encryption for the remaining credential plugins, AWS KMS integration
- arm64 images
- Backstage / internal developer platform plugin
- AWS Marketplace listing

## Security

See [SECURITY.md](SECURITY.md) for supported versions, the patching policy and
how to report a vulnerability privately.

## License

Kyorux is a derivative work of **Kong Gateway**, © Kong Inc., licensed under
[Apache 2.0](LICENSE). See [NOTICE](NOTICE) and [CHANGELOG-KYORUX.md](CHANGELOG-KYORUX.md).

Kyorux is not affiliated with, sponsored or endorsed by Kong Inc. "Kong" is a
trademark of Kong Inc. Kong's original README is in
[docs/upstream/README.kong.md](docs/upstream/README.kong.md).
