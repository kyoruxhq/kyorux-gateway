# Upgrade and recovery rehearsal

Migrates a realistic configuration from a Kong OSS image (source) to a Kyorux
image (target) and back, and checks proxy behavior at every step. It is the
evidence behind the "Upgrading from Kong 3.8" and "Rolling back to Kong"
sections of `docs/guides/migrate-from-kong.md`, and the starting point of the
release rehearsal (#127).

```bash
bash kyorux/test/upgrade-rehearsal/rehearsal.sh \
  --source kong:3.8.0@sha256:<digest> \
  --target ghcr.io/<owner>/kyorux-gateway@sha256:<digest> \
  --mode postgres          # or dbless
```

Each run writes a report and disposable fixture files under the git-ignored
`results/` directory. Set `REHEARSAL_RESULTS` to an existing directory to store
raw results elsewhere. The report records host, platform, exact pins, delivery
method, assertions and scenario outcomes. An infrastructure or assertion failure
makes the run fail.

Requires Docker with Compose, `openssl` and `python3`. Both images must be
native. Use the private workflow for the release matrix. For local debugging
only, `REHEARSAL_DEVELOPMENT=1` accepts a locally built target image.

## Fixture

Created on the source through the Admin API: services and routes, key-auth,
JWT (HS256), ACL, rate limiting, consumers with key-auth, JWT and ACL
credentials, an upstream with a target, a verified HTTPS service with a
fixture CA, and a gateway certificate with an SNI. The upstream is a small
echo server, so the checks also see what reaches it.

Every check set asserts: open route, rate-limit header, key-auth without key /
valid / wrong, the key still forwarded upstream (`hide_credentials=false`
stored by Kong is kept), JWT valid / bad signature, ACL allow / deny, upstream
target, verified HTTPS upstream, TLS certificate selected by SNI, plus
step-specific extras.

## Steps

For PostgreSQL, the source fixture is delivered to a clean database via decK.
The harness checks the source during `migrations up`, both images before
`migrations finish`, and the target after finish. It verifies a later decK
sync, including a key revocation, then restores the backup into a clean
database and reconciles the later writes and revocation. A second clean
restore from a pre-encryption backup verifies recovery after creating an
encrypted credential on the target.

For DB-less, the harness exports an original and later YAML file from the
source. It swaps to the target, persists and applies the later file, and
verifies the new route and revoked credential after restart. It restores the
old image and reconciles the later configuration there.

## Formal release evidence

Use [the release rehearsal procedure](../../../docs/guides/recovery-rehearsal.md).
The workflow runs four cases per native architecture on disposable Docker
hosts. Only reports, command logs and image metadata are uploaded. Database
dumps, declarative files and TLS private keys are deliberately excluded.

