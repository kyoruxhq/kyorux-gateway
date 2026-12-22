# Migrating from Kong Gateway OSS 3.x to Kyorux

Kyorux runs your Kong Gateway OSS 3.x configuration. It is built on the Kong
Gateway OSS 3.9.4 codebase and carries the two nginx fixes from [Kong Gateway OSS 3.9.5](https://github.com/Kong/kong/releases/tag/3.9.5).
Kong 3.9.5 kept the 3.9.4 database migrations. We rehearsed migration and
rollback from Kong OSS 3.8.0, 3.9.4 and 3.9.5 using
Kyorux 1.0 release candidates. The 3.9.5 rehearsal covered PostgreSQL and
DB-less mode on amd64.
Rehearse the swap with your routes, plugins, configuration and rollback
procedure before moving production traffic.

- [1. Before you start](#1-before-you-start)
- [2. What is different](#2-what-is-different)
- [3. Swap the image](#3-swap-the-image)
- [4. Protect the Admin API](#4-protect-the-admin-api)
- [5. Encrypt credentials at rest (optional)](#5-encrypt-credentials-at-rest-optional)
- [6. Hardening changes in plugin defaults](#6-hardening-changes-in-plugin-defaults)
- [7. Rolling back to Kong](#7-rolling-back-to-kong)
- [8. Checklist](#8-checklist)

The first release candidate covers Kong OSS 3.8 and 3.9 on amd64 and native
arm64, with PostgreSQL and decK sync or DB-less mode and declarative files.
Rehearse backup restoration, reapply any credential revocations made after
the backup, and verify that the keys needed for encrypted credentials are
available before cutover.

## 1. Before you start

**Supported sources.** Kong Gateway OSS 3.x, with PostgreSQL or DB-less.
Kong Enterprise is not supported as a source: its database contains
entities (workspaces, RBAC, Enterprise plugins) that Kyorux does not know.

**Versions.** Kyorux is based on Kong 3.9.4 and ships no database migrations
of its own:

| You run | Database step |
|---|---|
| Kong OSS 3.9.4 or 3.9.5 | None. The upstream tags use the same database migrations. Rehearse against your source image. |
| Kong 3.9.0 to 3.9.3 | None in practice (same migrations); run `kong migrations up` and `finish` with the Kyorux image to be sure. |
| Kong 3.8.x | Kong's own 3.8 to 3.9 upgrade, run with the Kyorux image: one migration (`024_380_to_390`). Direct, no intermediate Kong 3.9 step. **Tested**, see [Upgrading from Kong 3.8](#upgrading-from-kong-38-with-no-downtime). |
| Kong 3.0 to 3.7 | The normal Kong upgrade: `kong migrations up`, roll the nodes, then `kong migrations finish` (run with the Kyorux image). Follow Kong's upgrade notes for your source version. |
| Kong 2.x | Upgrade to Kong 3.x first, following Kong's 2.x to 3.x guide. |

**Inventory.** Before the swap, check that you do not use:

- **Wasm filters** (`wasm = on`, `filter_chains`). Kyorux builds ship without
  WasmX and refuse to start with `wasm = on`.
- **Kong Manager** (`admin_gui_listen`). Not shipped. Use the Admin API,
  decK, KIC or [KyUI](https://kyorux.com/docs/kyui/).

```bash
# DB mode: entities a Kyorux node cannot serve
curl -s http://<admin>/filter-chains | jq '.data | length'   # must be 0
grep -E '^\s*(wasm|admin_gui_listen)\s*=' /etc/kong/kong.conf
env | grep -E '^KONG_(WASM|ADMIN_GUI_LISTEN)='
```

**Backup.** Take a database dump (`pg_dump`) or keep your declarative file,
as for any Kong upgrade. If you come from a version older than 3.9, this
backup is your way back: see [section 7](#7-rolling-back-to-kong).

## 2. What is different

The complete list, including what affects custom plugins and serverless
functions, is in [compatibility.md](../compatibility.md). This section covers
what an operator needs for the swap.

### Changed defaults

Kyorux changes these defaults. Each one can be set back to Kong's value.

| Setting | Kong 3.9.4 | Kyorux | To keep Kong's behavior |
|---|---|---|---|
| `anonymous_reports` | `on` | `off` | `KONG_ANONYMOUS_REPORTS=on` |
| `admin_gui_listen` | `0.0.0.0:8002, 0.0.0.0:8445 ssl` | `off` | Not applicable (Kong Manager is not shipped) |
| Proxy access log format | Full request line, query string included | Method and path, no query string | `KONG_KYORUX_ACCESS_LOG_QUERY=on` |
| Admin API access log format | nginx `combined` (raw path) | Route pattern (`/consumers/:consumers/key-auth`) | `KONG_ADMIN_ACCESS_LOG="logs/admin_access.log combined"` |
| Proxy request body size (`nginx_http_client_max_body_size`) | `0` (unlimited) | `100m`: larger bodies get HTTP 413 | `KONG_NGINX_HTTP_CLIENT_MAX_BODY_SIZE=0` |

The body size limit is not a plugin default: `KONG_KYORUX_PLUGIN_DEFAULTS=kong`
does not change it. If clients upload files or send large payloads through the
gateway, set the limit explicitly before swapping the image.

### Response headers

Kyorux uses the Kong OSS 3.9.4 and 3.9.5 defaults: server tokens, latency
tokens and `X-Kong-Request-Id` for the client, and `X-Kong-Request-Id` for
the upstream service. Keep any explicit `headers` or `headers_upstream`
settings from your deployment. To retain the response behavior of an
earlier Kyorux build, set `KONG_HEADERS=x-kong-request-id` for the ID alone
or `KONG_HEADERS=off` to suppress the built-in response tokens.

### Upstream keepalive

`upstream_keepalive_pool_size` keeps its name and default (512), so your
setting is accepted unchanged, but its role changes: Kyorux keeps idle
upstream connections in **one cache per worker shared by all pools**, and
that is the only limit enforced (no per-pool limit). The cache size is
`kyorux_upstream_keepalive_max_idle`; with `auto` (the default) it is half of
`nginx_events_worker_connections`, at most 4096 (nginx's default of 512 when
that is not set). With hundreds of busy backends, raise it (for example to
8192) when the error log shows "upstream keepalive cache full", after checking
memory, file descriptors and what the upstreams can hold. `upstream_keepalive_pool_size = 0` still
turns upstream keepalive off; other values no longer size anything. If the error log shows "upstream keepalive cache full", raise it. Custom
nginx templates: see [compatibility.md](../compatibility.md).

### Removed

- **Wasm (WasmX)**: not built. `wasm = on` fails at startup with a clear
  message.
- **Kong Manager**: not shipped.

### Added (all off by default)

- **Admin API authentication and audit log** (`kyorux_admin_auth`): see
  [section 4](#4-protect-the-admin-api).
- **Credential encryption at rest** for key-auth
  (`kyorux_credential_encryption`): see [section 5](#5-encrypt-credentials-at-rest-optional).
- **A warning on every start** when an Admin API address is not loopback and
  authentication is off (`kyorux_admin_exposure = warn`). It does not change
  behavior; it tells you the Admin API is open.
- **PostgreSQL client certificates** (`pg_ssl_cert`, `pg_ssl_cert_key` and
  their `pg_ro_*` versions), for databases that require mutual TLS. Kong
  documents these settings for Kong Enterprise only; Kong OSS ignores them.

With `pg_ssl = on` and a host name in `pg_host`, Kyorux also sends that name
as TLS SNI, which SNI-routing proxies and managed PostgreSQL services need.
`psql` and every libpq client do the same by default since PostgreSQL 14.

### Security fixes you get with the swap

OpenSSL 3.5.10 from the 3.5 LTS series (Kong 3.9.4 ships 3.2, out of
support), nginx CVE patches that Kong only fixed on `master`, newer
libexpat and PCRE2, and security fixes backported from Kong `master`.
See [CHANGELOG-KYORUX.md](../../CHANGELOG-KYORUX.md).

### Known issue inherited from Kong

Very large syncs (tens of thousands of entities at once) can overflow Kong's
worker events queue and leave a node serving the previous configuration until
it restarts (Kong/kong#14997). Kyorux detects gaps in those events and resyncs
the node. After a bulk import, verify that each node serves the new configuration.

### The container image

| | Kong official image | Kyorux image |
|---|---|---|
| Base | Ubuntu | Wolfi (minimal, glibc) |
| User | `kong` (uid 1000) | `kong` (uid 1000) |
| Shell and tools | bash, apt, curl | bash, `apk` (Wolfi packages); no apt, curl or compilers |
| Paths | `/usr/local/kong`, `/etc/kong`, `/usr/local/openresty` | Same |
| Entrypoint | `docker-entrypoint.sh` | Kong's entrypoint, same environment variables |

If you extend the official image with `apt-get install`, switch to
`apk add` (Wolfi package names) or move it to a separate build stage. Health
checks that call `curl` inside the container must use `kong health` instead.

## 3. Swap the image

The swap alone changes nothing in your configuration apart from the defaults
in [section 2](#changed-defaults). Do it as a rolling update.

### Docker / Docker Compose

```yaml
services:
  kong:
    image: ghcr.io/kyoruxhq/kyorux-gateway:<version>   # was kong:3.9.x
    environment:
      KONG_DATABASE: postgres
      # ...your existing KONG_* variables, unchanged...
```

### Kubernetes (Helm chart + KIC)

Use the official `kong/ingress` chart and override the image. The chart
needs `effectiveSemver` because Kyorux tags are not plain semver:

```yaml
gateway:
  image:
    repository: ghcr.io/kyoruxhq/kyorux-gateway
    tag: <version>
    effectiveSemver: 3.9.4
```

The full procedure, including KIC, is in [kubernetes.md](kubernetes.md)
(values file: `kyorux/k8s/values-dropin.yaml`).

### VMs and AMIs

Kyorux is distributed as a container image. An AWS Marketplace AMI is planned.

### Upgrading from Kong 3.8 with no downtime

Kong's blue-green upgrade, with the Kyorux image as the new version. Kyorux
adds no migrations of its own, so this is exactly Kong's 3.8 to 3.9 path:

1. **Back up** the database (`pg_dump`). Keep it until the migration is
   accepted: it is the supported way back to 3.8.
2. **Run the new migrations with Kyorux** while the Kong 3.8 nodes keep
   serving:
   ```bash
   docker run --rm -e KONG_DATABASE=postgres -e KONG_PG_HOST=... <kyorux image> kong migrations up
   ```
   Only `024_380_to_390` runs. Kong 3.8 nodes keep working on the database.
3. **Start Kyorux nodes** next to the 3.8 nodes and move traffic to them.
   Both versions serve the same configuration side by side.
4. **Stop the Kong 3.8 nodes**, then complete the upgrade:
   ```bash
   docker run --rm ... <kyorux image> kong migrations finish
   ```
5. **Verify** as below; `deck gateway diff` must show no changes.

Do not turn on credential encryption ([section 5](#5-encrypt-credentials-at-rest-optional))
until the migration is accepted.

What we tested (Kong 3.8.0 and 3.9.4 official images, PostgreSQL 16): key-auth,
JWT, ACL and rate limiting, consumers with credentials, upstreams and targets,
certificates selected by SNI. Proxy behavior was the same on 3.8, on both
versions side by side and on Kyorux after `finish`; the decK dump of the
configuration was identical before and after. Plugins created on Kong keep
their stored settings, so Kyorux's different defaults (section 6) do not
change them.

### DB-less and hybrid mode

DB-less nodes load the same declarative file (tested with Kong 3.8 and 3.9
exports from `kong config db_export`). Updates sent with `POST /config` apply
at once but are not persisted: after a restart the node loads the file on
disk again, as in Kong. Write every update to the declarative file too, or
make your delivery pipeline send it again after a restart. To roll back,
start the previous image with the previous file. In hybrid mode, upgrade the
control plane first, then the data planes, as in any Kong upgrade.

### Verify

```bash
kong version                                  # 3.9.4
curl -s http://<admin>/ | jq .version         # 3.9.4
curl -si http://<proxy>/<route> | head        # no Server: kong/... header
deck gateway diff --kong-addr http://<admin>  # no changes expected
```

## 4. Protect the Admin API

In Kong OSS anyone who reaches the Admin API controls the gateway. Kyorux adds
token authentication. Turn it on **after** the swap, in this order, so no
client is locked out:

1. **Create one token per client** (KIC, decK, Terraform, CI, people):

   ```bash
   kong kyorux admin-token --name deck --role rw
   ```

   It prints the plaintext token (give it to the client) and a
   `<name>:<role>:<sha256>` line for Kyorux. Roles: `ro` (GET/HEAD) or `rw`.

2. **Load the hashes into Kyorux** with `kyorux_admin_auth_tokens` (comma
   separated) or `kyorux_admin_auth_tokens_file` (one per line). Optionally,
   inject one plaintext `rw` token from a secrets manager with
   `KONG_KYORUX_ADMIN_AUTH_TOKEN` (32+ characters; Kyorux keeps only its hash).

3. **Configure the clients** while authentication is still off (the header
   is ignored until then):

   | Client | How to send the token |
   |---|---|
   | decK | `deck gateway sync --headers "Kong-Admin-Token:<token>"` |
   | KIC | `CONTROLLER_KONG_ADMIN_TOKEN` (see [kubernetes.md](kubernetes.md)) |
   | curl, scripts | `-H "Kong-Admin-Token: <token>"` or `Authorization: Bearer <token>` |
   | Terraform provider | Its custom-headers setting, with `Kong-Admin-Token` |

4. **Turn it on**: `KONG_KYORUX_ADMIN_AUTH=on`, rolling restart. `ro` tokens
   see secrets (keys, passwords, certificate keys, secret plugin settings) as
   `<redacted>` and cannot export `/config`: give tools that back up or
   export configuration (decK dump) an `rw` token. Requests without a valid
   token get `401`; `ro` tokens get `403` on writes.

5. **Optional, strict mode**: `KONG_KYORUX_ADMIN_EXPOSURE=error` makes Kong
   refuse to start if authentication is ever turned off while the Admin API
   listens on a non-loopback address.

Browser clients that call the Admin API directly (CORS) need
`admin_gui_url` set to their origin, e.g. `KONG_ADMIN_GUI_URL=https://admin.example.com`;
other origins get no CORS headers.

Writes and denied requests go to a JSON audit log
(`kyorux_admin_audit_log`; use `/dev/stdout` in containers). See
[shipping the Admin API audit log](admin-audit-log.md) and
[Admin API authentication](https://kyorux.com/docs/security/admin-api-auth/).

> **Planned:** a future minor release will turn authentication on by default
> and announce it as a breaking change. Doing steps 1 to 4 now makes that
> upgrade a no-op.

## 5. Encrypt credentials at rest (optional)

Kong stores key-auth keys in plaintext in the database: a database dump or a
read-only SQL injection exposes every API key. Kyorux can store them
encrypted.

| Setting | Values |
|---|---|
| `kyorux_credential_encryption` | `off` (default) / `on` |
| `kyorux_credential_encryption_key` | Master key: 32 random bytes, base64 (`openssl rand -base64 32`). Inject it from a secrets manager. It never touches the database. |
| `kyorux_credential_encryption_mode` | `encrypt` (default): reversible with the master key; the Admin API still returns the original key, so **decK keeps working**. `hash`: not reversible; keys can never be shown again and decK sees every key as changed. |
| `kyorux_credential_encryption_legacy_lookup` | `on` (default): keys stored before encryption was turned on keep working. |

To enable it on an existing installation:

1. Generate the master key and store it in your secrets manager. **If the key
   is lost, encrypted keys cannot be recovered**: back it up like a database
   encryption key.
2. Set `KONG_KYORUX_CREDENTIAL_ENCRYPTION=on` and
   `KONG_KYORUX_CREDENTIAL_ENCRYPTION_KEY` on **every** node, then do a rolling
   restart. New and updated keys are stored encrypted; existing keys keep
   working through the legacy lookup.
3. Existing keys stay in plaintext until they are written again (rotated, or
   deleted and re-created). A command to encrypt them in place is planned.

**Turn it on only after the migration from Kong is accepted.** Once it is on,
going back to Kong has a cost for every key created or updated since then
(see [section 7](#7-rolling-back-to-kong)).

With encryption on, key-auth credentials can no longer be addressed by their
key in the Admin API (`/consumers/<c>/key-auth/<key>`): use the credential
`id`. Check scripts that address keys this way.

Use the same master key on every node. Pass it as a vault reference, e.g.
`KONG_KYORUX_CREDENTIAL_ENCRYPTION_KEY={vault://env/kyorux-master-key}` with the
key in `KYORUX_MASTER_KEY`: Kong then keeps only the reference in the prefix
(`.kong_env`), while a literal value is written there in clear. Performance: no measurable cost in
benchmarks on AWS Graviton4 with warm caches, and about 5 % with a cold
cache of 20,000 keys.

See [credential encryption at rest](https://kyorux.com/docs/security/credential-encryption/)
for the available modes and key management information.

## 6. Hardening changes in plugin defaults

Kyorux changes some defaults that are unsafe in Kong. One setting restores all
of Kong's plugin defaults at once:

```bash
KONG_KYORUX_PLUGIN_DEFAULTS=kong   # select Kong-compatible plugin defaults
```

Use it to migrate first and harden later, plugin by plugin.

| Change | Kong 3.9.4 | Kyorux | Who is affected | To keep Kong's behavior |
|---|---|---|---|---|
| `jwt` verifies the expiry (`exp`) | `claims_to_verify` empty: expired tokens are accepted forever | `claims_to_verify = ["exp"]` | Clients sending expired tokens or tokens without `exp` get 401 | `claims_to_verify: []` on the plugin, or `KONG_KYORUX_PLUGIN_DEFAULTS=kong` |
| Credentials in the query string (`key-auth` `key_in_query`, `jwt` `uri_param_names`) | Accepted (`?apikey=`, `?jwt=`) | Ignored: send them in a header | Clients that put the key or token in the URL get 401 | `key_in_query: true` / `uri_param_names: [jwt]` on the plugin, or `KONG_KYORUX_PLUGIN_DEFAULTS=kong` |
| Credentials forwarded to the upstream (`hide_credentials` in `key-auth`, `basic-auth`, `hmac-auth`, `oauth2`, `ldap-auth`) | Forwarded | Removed; the upstream gets `X-Consumer-Username`, `X-Consumer-ID`, `X-Credential-Identifier` | Upstreams that read the key or `Authorization` header themselves | `hide_credentials: false` on the plugin, or `KONG_KYORUX_PLUGIN_DEFAULTS=kong` |
| `hmac-auth` algorithms | `hmac-sha1` allowed | `hmac-sha256`, `hmac-sha384`, `hmac-sha512` | Clients signing with SHA-1 get 401 | `algorithms` including `hmac-sha1`, or `KONG_KYORUX_PLUGIN_DEFAULTS=kong` |
| `hmac-auth` must sign the date and the target (new `require_signed_date`, `require_signed_target`) | Client chooses what to sign | `date` or `x-date`, and `@request-target` or `request-line`, must be signed | Clients signing only the date, or only the path | `require_signed_date: false` / `require_signed_target: false`, or `KONG_KYORUX_PLUGIN_DEFAULTS=kong` |
| `proxy-cache` authorization policy (`respect_authorization`) | Caching with `cache_control: false` requires no Cache-Control directive | `respect_authorization: true` requires `public`, positive `s-maxage` or `must-revalidate` for requests carrying Authorization or Proxy-Authorization, even with `cache_control: false` | Authenticated routes whose responses omit these directives | `respect_authorization: false` on the plugin, or `KONG_KYORUX_PLUGIN_DEFAULTS=kong`, with `cache_control: false` |
| `proxy-cache` cookie-setting responses (`cache_set_cookie`) | Cacheable responses include their Set-Cookie headers | `cache_set_cookie: false` skips cookie-setting responses | Routes with cacheable responses that set cookies | `cache_set_cookie: true` on the plugin, or `KONG_KYORUX_PLUGIN_DEFAULTS=kong`, enables caching the body and other headers |

In both modes, `proxy-cache` isolates responses by verified identity, including
credentials without a Consumer, OAuth2 end users, and authenticated groups and
scopes. Authorization requests without a verified credential, and credentials
without stable identifiers, skip the cache. Cookie-setting responses can be
cached explicitly when their contents are suitable for reuse. Every cached
response omits Set-Cookie, including in Kong compatibility mode. Anonymous
public responses continue to use the cache.

The new cache key format applies to existing plugins as well. After upgrading,
requests populate fresh entries. Previous entries cannot be reused by upgraded
nodes, and saved cache keys must be refreshed. Upgrade all proxying nodes to
apply the new behavior throughout a deployment. Remove the two new plugin
options from configuration files before rolling back to Kong OSS.

When defaults apply, as for any Kong upgrade: plugins that already exist in
the database keep their stored values; new plugins get the new defaults; a
declarative file (DB-less, decK) that omits a setting gets the new default on
the next load or sync, so review `deck gateway diff` before syncing.

## 7. Rolling back to Kong

**Back to Kong OSS 3.9.4 or 3.9.5.** Switch back to the original Kong image
on the same database if it remains compatible with Kong, or restore the
backup if you enabled features such as credential encryption. In DB-less
mode, restore the original image and declarative configuration.

**Back to an older Kong (for example 3.8).** The supported way is to
**restore the backup taken before the upgrade** into Kong 3.8. Anything
written after that backup (new consumers, keys, routes) is lost and must be
applied again. In our test Kong 3.8 also started on the migrated database,
because `024_380_to_390` only adds what 3.9 needs, but Kong does not
guarantee downgrades on a migrated database: do not rely on it.

**If credential encryption was turned on:**

| Key-auth keys | On Kong after rolling back |
|---|---|
| Created or last updated **before** encryption was turned on (still in plaintext) | Work |
| Created or updated **while** encryption was on (stored encrypted, `$kyorux-...`) | **Do not work**: Kong cannot read them, so those consumers get 401 |

Before going back, either restore a backup taken before encryption was
turned on, or list the affected keys and re-create them in plaintext (on Kong,
or on Kyorux with `kyorux_credential_encryption = off`) and hand the new keys
to their clients. With `hash` mode the original keys cannot be recovered at
all: they must be re-issued.

Kong ignores Kyorux-only settings (`kyorux_*`), so the same `kong.conf` and
environment work. Remember that Kong has no Admin API authentication: once
back on Kong, the Admin API is open to anyone who can reach it.

If PostgreSQL requires a client certificate (`pg_ssl_cert`), Kong OSS cannot
connect to it: allow password authentication for Kong's user in
`pg_hba.conf` before switching back.

## 8. Checklist

- [ ] Source is Kong OSS 3.x. For PostgreSQL, follow the database step for your source version.
- [ ] Database backup taken before the upgrade, kept until the migration is accepted
- [ ] No Wasm filters, no Kong Manager dependency
- [ ] Any explicit response header settings carried over
- [ ] Request bodies over 100 MB (uploads) handled, or `KONG_NGINX_HTTP_CLIENT_MAX_BODY_SIZE` set (`0` = unlimited, as in Kong)
- [ ] Image swapped with a rolling update; `deck gateway diff` shows no changes
- [ ] Admin API tokens created and configured in every client
- [ ] `kyorux_admin_auth = on`; optional `kyorux_admin_exposure = error`
- [ ] Optional, after the migration is accepted: credential encryption on, master key backed up
- [ ] Plugin hardening changes reviewed (section 6), or `KONG_KYORUX_PLUGIN_DEFAULTS=kong`
